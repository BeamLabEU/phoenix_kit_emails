defmodule PhoenixKit.Modules.Emails.BounceStatusStatsTest do
  @moduledoc """
  The SES and Brevo paths leave a bounced log at "hard_bounced" or
  "soft_bounced", never a bare "bounced", and a complaint at "complaint". The
  statistics counted only "bounced" (every bounce rate read 0%, so the high
  bounce rate alert never fired), and the compression step's "keep the
  problem mail" filter named a "complained" status that does not exist.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails.Archiver
  alias PhoenixKit.Modules.Emails.Log

  # Long and repetitive enough that the archiver compresses it (it skips
  # bodies of 100 characters or less).
  @body String.duplicate("hello world ", 50)

  defp log_with_status(status, campaign_id, sent_at \\ DateTime.utc_now()) do
    {:ok, log} =
      Log.create_log(%{
        message_id: "stats-#{System.unique_integer([:positive])}",
        to: "someone@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: status,
        campaign_id: campaign_id,
        body_full: @body,
        sent_at: sent_at
      })

    log
  end

  test "hard and soft bounces count as bounced in the period and campaign statistics" do
    campaign = "bounce-stats-#{System.unique_integer([:positive])}"
    log_with_status("hard_bounced", campaign)
    log_with_status("soft_bounced", campaign)
    log_with_status("delivered", campaign)

    now = DateTime.utc_now()

    stats = Log.get_stats_for_period(DateTime.add(now, -3600), DateTime.add(now, 3600))
    assert stats.bounced >= 2

    assert %{bounced: 2, total_sent: 3} = Log.get_campaign_stats(campaign)

    # Per provider too: two of the three logs sent through it bounced.
    assert %{"aws_ses" => %{bounce_rate: rate}} = Log.get_provider_performance(:last_7_days)
    assert rate > 0
  end

  test "a hard-bounced or soft-bounced mail is critical: the sampler keeps its full body" do
    attrs = fn status -> %{status: status, subject: "Hello", body_full: @body} end

    # A rate of 0 samples every ordinary mail down to its essentials.
    for status <- ~w(hard_bounced soft_bounced complaint) do
      assert Archiver.apply_sampling_rate(attrs.(status), force_rate: 0) == attrs.(status)
    end

    refute Map.has_key?(
             Archiver.apply_sampling_rate(attrs.("delivered"), force_rate: 0),
             :body_full
           )
  end

  test "compression with preserve_errors keeps hard-bounced and complaint mail" do
    old = DateTime.add(DateTime.utc_now(), -90 * 86_400)
    hard = log_with_status("hard_bounced", nil, old)
    complaint = log_with_status("complaint", nil, old)
    delivered = log_with_status("delivered", nil, old)

    Archiver.compress_old_bodies(30, preserve_errors: true)

    # The control: an ordinary old mail is compressed by the same run.
    assert String.starts_with?(Log.get_log(delivered.uuid).body_full, "H4sI")
    assert Log.get_log(hard.uuid).body_full == @body
    assert Log.get_log(complaint.uuid).body_full == @body
  end

  test "removing old stored bodies keeps those of failed, bounced and complaint mail" do
    # Log.compress_old_bodies/1 (the settings page's "Remove Old Bodies Now")
    # clears body_full for good; it used to clear the bodies an operator opens
    # to find out what went wrong as well.
    old = DateTime.add(DateTime.utc_now(), -90 * 86_400)

    kept =
      for status <- ~w(failed rejected hard_bounced soft_bounced complaint),
          do: log_with_status(status, nil, old)

    delivered = log_with_status("delivered", nil, old)
    recent = log_with_status("delivered", nil)

    assert {1, _} = Log.compress_old_bodies(30)

    assert Log.get_log(delivered.uuid).body_full == nil
    assert Log.get_log(recent.uuid).body_full == @body
    for log <- kept, do: assert(Log.get_log(log.uuid).body_full == @body, log.status)
  end
end
