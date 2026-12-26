defmodule PhoenixKit.Modules.Emails.SESSetupPathTest do
  @moduledoc """
  The path the AWS email guide describes — an Amazon SES connection chosen as
  core's Default Integration, no SendProfile at all — and the poller details
  found while following it:

  - core's default send connection counts as an active SES account, or such a
    site polls nothing and never collects a bounce;
  - the legacy single queue signs for the region its URL names;
  - SNS's own notices and unknown event types are deleted instead of cycling
    into the dead-letter queue, while an event whose log is not found yet is
    kept (the SES message id is stored after the send returns).
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Email.SendProfiles
  alias PhoenixKit.Integrations
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.AwsIntegrations
  alias PhoenixKit.Modules.Emails.SQSPollingJob
  alias PhoenixKit.Modules.Emails.Status
  alias PhoenixKit.Settings

  setup do
    Emails.invalidate_aws_credentials_cache()
    on_exit(fn -> Emails.invalidate_aws_credentials_cache() end)
    :ok
  end

  defp connection(provider, opts \\ []) do
    {:ok, %{uuid: uuid}} =
      Integrations.add_connection(provider, "c #{System.unique_integer([:positive])}", nil, opts)

    if Keyword.get(opts, :credentials, true) do
      {:ok, _} = Integrations.save_setup(uuid, credentials(provider), nil, opts)
    end

    uuid
  end

  defp credentials("aws_ses"),
    do: %{"access_key" => "AKIATEST", "secret_key" => "secret", "aws_region" => "eu-north-1"}

  defp credentials("smtp"),
    do: %{"host" => "smtp.example.com", "port" => "587", "username" => "u", "password" => "p"}

  describe "core's default send connection" do
    test "an Amazon SES one is an active account, polled once its queue is set" do
      uuid = connection("aws_ses")
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", uuid)

      assert AwsIntegrations.active_integration_uuids() == [uuid]

      queue_url = "https://sqs.eu-north-1.amazonaws.com/123456789012/site-events"
      {:ok, _} = Emails.set_aws_tracking(uuid, %{"queue_url" => queue_url})

      assert [%{integration_uuid: ^uuid, queue_url: ^queue_url}] =
               SQSPollingJob.configured_accounts()

      # ...and the poller's gate lets it run with no SendProfile and no
      # legacy keys.
      {:ok, _} = Emails.enable_system()
      # Legacy keys (in settings or the environment) would open the gate by
      # themselves; this test is about the connection alone.
      refute Emails.aws_configured?()
      assert SQSPollingJob.pollable_ignoring_toggle?()
    end

    test "one without working credentials is not (core does not send through it)" do
      uuid = connection("aws_ses", credentials: false)
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", uuid)

      assert AwsIntegrations.active_integration_uuids() == []
    end

    test "another provider is not" do
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", connection("smtp"))
      assert AwsIntegrations.active_integration_uuids() == []
    end

    test "a personal connection is not" do
      # The owner is recorded in the connection row, so any uuid will do.
      uuid = connection("aws_ses", owner: {:user, Ecto.UUID.generate()})
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", uuid)

      assert AwsIntegrations.active_integration_uuids() == []
    end

    test "a personal one is neither the send attribution nor the status card's transport" do
      # Core does not send the site's mail through it, so the log must not be
      # attributed to it, nor the card name it.
      uuid = connection("aws_ses", owner: {:user, Ecto.UUID.generate()})
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", uuid)

      assert Emails.default_send_attribution() == nil
      assert %{transport: %{kind: :static}} = Status.summary()
    end
  end

  describe "the legacy global queue and core's default send connection" do
    @legacy_queue "https://sqs.eu-north-1.amazonaws.com/123456789012/legacy"

    defp ses_profile(uuid) do
      {:ok, _} =
        SendProfiles.create_send_profile(%{
          name: "SES profile #{System.unique_integer([:positive])}",
          integration_uuid: uuid,
          provider_kind: "aws_ses",
          from_email: "sender@example.com",
          enabled: true
        })

      uuid
    end

    test "a default with no SendProfile does not take the global queue over" do
      # The upgrade of a site polling its global queue with the global keys:
      # it must go on signing with those, not with the default connection's.
      {:ok, _} = Emails.set_sqs_queue_url(@legacy_queue)
      uuid = connection("aws_ses")
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", uuid)

      assert AwsIntegrations.active_integration_uuids() == [uuid]

      assert [%{integration_uuid: nil, queue_url: @legacy_queue}] =
               SQSPollingJob.configured_accounts()
    end

    test "the only SendProfile's account keeps the global queue beside another default" do
      {:ok, _} = Emails.set_sqs_queue_url(@legacy_queue)
      profile_account = ses_profile(connection("aws_ses"))
      default = connection("aws_ses")
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", default)

      assert Enum.sort(AwsIntegrations.active_integration_uuids()) ==
               Enum.sort([profile_account, default])

      assert [%{integration_uuid: ^profile_account, queue_url: @legacy_queue}] =
               SQSPollingJob.configured_accounts()
    end

    test "the default is polled beside it once it has a queue of its own" do
      {:ok, _} = Emails.set_sqs_queue_url(@legacy_queue)
      profile_account = ses_profile(connection("aws_ses"))
      default = connection("aws_ses")
      {:ok, _} = Settings.update_setting("default_email_integration_uuid", default)
      own = "https://sqs.eu-north-1.amazonaws.com/123456789012/default-events"
      {:ok, _} = Emails.set_aws_tracking(default, %{"queue_url" => own})

      accounts = SQSPollingJob.configured_accounts()

      assert %{queue_url: @legacy_queue} =
               Enum.find(accounts, &(&1.integration_uuid == profile_account))

      assert %{queue_url: ^own, inherits_legacy?: false} =
               Enum.find(accounts, &(&1.integration_uuid == default))
    end
  end

  test "the legacy queue signs for the region in its URL, not the global setting" do
    account = %{
      integration_uuid: nil,
      queue_url: "https://sqs.eu-north-1.amazonaws.com/123456789012/queue"
    }

    config = %{
      aws_access_key_id: "AKIATEST",
      aws_secret_access_key: "secret",
      aws_region: "eu-central-1"
    }

    assert {:ok, aws_config} = SQSPollingJob.resolve_aws_config(account, config)
    assert aws_config[:region] == "eu-north-1"
  end

  test "a China-partition queue URL names its region" do
    assert SQSPollingJob.region_from_queue_url(
             "https://sqs.cn-north-1.amazonaws.com.cn/123456789012/queue"
           ) == "cn-north-1"
  end

  test "which failures are dropped and which are kept for another try" do
    assert SQSPollingJob.never_processable?(:subscription_confirmation)
    assert SQSPollingJob.never_processable?(:unsubscribe_confirmation)
    assert SQSPollingJob.never_processable?({:unknown_event_type, "Something"})
    # SES's own "Successfully validated SNS topic" notice.
    assert SQSPollingJob.never_processable?(:sns_validation_message)
    refute SQSPollingJob.never_processable?(:email_log_not_found)
    refute SQSPollingJob.never_processable?(:system_disabled)
  end

  test "the manual status sync accepts a China-partition queue URL" do
    assert Emails.valid_queue_url?("https://sqs.cn-north-1.amazonaws.com.cn/123456789012/queue")
    assert Emails.valid_queue_url?("https://sqs.eu-north-1.amazonaws.com/123456789012/queue")
    refute Emails.valid_queue_url?("https://sqs.eu-north-1.amazonaws.com.evil.test/1/queue")
  end
end
