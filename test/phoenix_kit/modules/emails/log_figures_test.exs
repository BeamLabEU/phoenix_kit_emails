defmodule PhoenixKit.Modules.Emails.LogFiguresTest do
  @moduledoc """
  The queue page's "failed in the last 24 hours" passed a filter key the query
  ignored (so it listed failures of any age), and several figures counted by
  the wrong statuses: the daily "bounced" series was everything not delivered,
  a template's "delivered" left out opened and clicked mail, and the status
  card knew only four of the statuses.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Status
  alias PhoenixKitEmails.Test.Repo

  import Ecto.Query, only: [from: 2]

  setup do
    {:ok, _} = Emails.enable_system()
    :ok
  end

  defp log_with(attrs) do
    {:ok, log} =
      Log.create_log(
        Map.merge(
          %{
            message_id: "age-#{System.unique_integer([:positive, :monotonic])}",
            to: "someone@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent"
          },
          attrs
        )
      )

    log
  end

  # A log inserted `days` ago (the changeset stamps `inserted_at` itself).
  defp aged(log, days) do
    at = DateTime.utc_now() |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)
    Repo.update_all(from(l in Log, where: l.uuid == ^log.uuid), set: [inserted_at: at])
    log
  end

  describe "the :failed_since filter" do
    test "lists and counts failures since the time given, by failed_at" do
      now = DateTime.utc_now()
      recent = log_with(%{status: "failed", failed_at: DateTime.add(now, -3600)})
      _old = log_with(%{status: "failed", failed_at: DateTime.add(now, -30 * 86_400)})
      # No failed_at: its row's age decides.
      _older = %{status: "failed"} |> log_with() |> aged(30)
      _sent = log_with(%{sent_at: now})

      filters = %{status: "failed", failed_since: DateTime.add(now, -86_400)}

      assert [%{uuid: uuid}] = Emails.list_logs(filters)
      assert uuid == recent.uuid
      assert Emails.count_logs(filters) == 1
    end
  end

  describe "figures" do
    test "the daily bounced series counts bounces, not everything undelivered" do
      now = DateTime.utc_now()
      for _ <- 1..3, do: log_with(%{status: "sent", sent_at: now})
      log_with(%{status: "failed", sent_at: now})
      log_with(%{status: "delivered", sent_at: now})
      log_with(%{status: "hard_bounced", sent_at: now})
      log_with(%{status: "soft_bounced", sent_at: now})

      trends = Log.get_daily_delivery_trends(:last_24_hours)

      assert Enum.sum(trends.total_sent) == 7
      assert Enum.sum(trends.delivered) == 1
      assert Enum.sum(trends.bounced) == 2
    end

    test "a template's delivered count includes opened and clicked mail" do
      now = DateTime.utc_now()
      template = "tpl-#{System.unique_integer([:positive])}"

      for status <- ~w(delivered opened clicked sent hard_bounced) do
        log_with(%{status: status, sent_at: now, template_name: template})
      end

      assert %{^template => %{sent: 5, delivered: 3}} = Emails.get_template_stats(:last_24_hours)
    end

    test "the status card counts every sent and every failed status of the day" do
      for status <- ~w(sent delivered opened clicked), do: log_with(%{status: status})
      for status <- ~w(failed rejected hard_bounced soft_bounced), do: log_with(%{status: status})
      log_with(%{status: "queued"})
      log_with(%{status: "complaint"})

      assert %{logged: 10, sent: 4, failed: 4, queued: 1} = Status.summary().today
    end
  end
end
