defmodule PhoenixKit.Modules.Emails.SQSRegionsTest do
  @moduledoc """
  The poller and the "sync now" lookups reach SQS in every SES region, not only
  in those ExAws's endpoint table has. `ap-southeast-5` is one it lacks (ExAws
  raises "sqs not supported in region ap-southeast-5"); `eu-central-1` is one it
  knows. Every ExAws request is recorded and answered locally: no AWS call.
  """

  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Email.SendProfiles
  alias PhoenixKit.Integrations
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.SQSPollingJob
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.AwsHttpRecorder
  alias PhoenixKitEmails.Test.Repo

  @access_key "AKIAFAKEFAKEFAKEFAKE"
  @secret "fake-secret-must-not-leak-0123456789"
  @target "target-message-id"

  @core_has_request Code.ensure_loaded?(PhoenixKit.AWS.Request) and
                      function_exported?(PhoenixKit.AWS.Request, :config, 2)
  @moduletag skip: if(@core_has_request, do: false, else: "core has no PhoenixKit.AWS.Request")

  setup do
    Emails.invalidate_aws_credentials_cache()
    {:ok, _} = Emails.enable_system()
    on_exit(fn -> Emails.invalidate_aws_credentials_cache() end)
    :ok
  end

  # One `aws_ses` account whose queue lives in `queue_region` (default: `region`,
  # the one its connection names).
  defp account_in(region, queue_region \\ nil) do
    {:ok, %{uuid: uuid}} =
      Integrations.add_connection("aws_ses", "SES #{System.unique_integer([:positive])}")

    {:ok, _} =
      Integrations.save_setup(uuid, %{
        "access_key" => @access_key,
        "secret_key" => @secret,
        "aws_region" => region
      })

    {:ok, _} =
      SendProfiles.create_send_profile(%{
        name: "SES profile #{System.unique_integer([:positive])}",
        integration_uuid: uuid,
        provider_kind: "aws_ses",
        from_email: "sender@example.com",
        enabled: true
      })

    queue_url = "https://sqs.#{queue_region || region}.amazonaws.com/123456789012/queue"
    {:ok, _} = Emails.set_aws_tracking(uuid, %{"queue_url" => queue_url, "dlq_url" => queue_url})
    {:ok, _} = Settings.update_setting("emails_aws_integration_uuid", uuid)
    Emails.invalidate_aws_credentials_cache()

    uuid
  end

  # An SNS notification wrapping an SES event for `@target`.
  defp event_message do
    ses_event = JSON.encode!(%{"eventType" => "Delivery", "mail" => %{"messageId" => @target}})

    %{
      "MessageId" => "sqs-1",
      "ReceiptHandle" => "receipt-1",
      "Body" => JSON.encode!(%{"Type" => "Notification", "Message" => ses_event})
    }
  end

  defp answer({_method, _url, headers, _body}) do
    case List.keyfind(headers, "x-amz-target", 0) do
      {_, "AmazonSQS.ReceiveMessage"} -> {200, JSON.encode!(%{"Messages" => [event_message()]})}
      _ -> {200, "{}"}
    end
  end

  # `{host, operation, signing region}` of every request made so far.
  defp requests(acc \\ []) do
    receive do
      {:aws_http, :post, url, headers, _body} ->
        {_, target} = List.keyfind(headers, "x-amz-target", 0)

        {_, authorization} =
          Enum.find(headers, fn {name, _} -> String.downcase(name) == "authorization" end)

        [_, signed_for] = Regex.run(~r{Credential=[^/]+/\d+/([^/]+)/sqs/}, authorization)
        requests([{URI.parse(url).host, target, signed_for} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a queue URL with a malformed region is logged and skipped; the cycle goes on" do
    bad = account_in("eu-central-1", "foo")
    good = account_in("eu-central-1")
    AwsHttpRecorder.install()

    accounts =
      Enum.filter(SQSPollingJob.pollable_accounts(), &(&1.integration_uuid in [bad, good]))

    assert length(accounts) == 2

    log =
      capture_log(fn ->
        assert :ok = SQSPollingJob.run_cycle(accounts, Emails.get_sqs_config())
      end)

    # Only the good account's queue was reached; the bad one never left the node.
    assert [{"sqs.eu-central-1.amazonaws.com", "AmazonSQS.ReceiveMessage", "eu-central-1"}] =
             requests()

    assert log =~ "SQS Polling Job: ExAws request failed"
    refute log =~ @secret
    refute log =~ @access_key
  end

  test "the legacy account (no keys in the config) polls a region only the app names" do
    # The environment-credentials deployment: `resolve_aws_config/2` answers `[]`,
    # and ExAws is left to find the keys and the region.
    previous = Application.get_all_env(:ex_aws)
    Application.put_env(:ex_aws, :region, "ap-southeast-5")
    Application.put_env(:ex_aws, :access_key_id, @access_key)
    Application.put_env(:ex_aws, :secret_access_key, @secret)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:ex_aws),
          do: Application.delete_env(:ex_aws, key)

      for {key, value} <- previous, do: Application.put_env(:ex_aws, key, value)
    end)

    account = %{
      integration_uuid: nil,
      queue_url: "https://sqs.ap-southeast-5.amazonaws.com/123456789012/queue"
    }

    config = Emails.get_sqs_config()
    assert {:ok, []} = SQSPollingJob.resolve_aws_config(account, config)
    AwsHttpRecorder.install()

    capture_log(fn -> assert :ok = SQSPollingJob.run_cycle([account], config) end)

    assert [{"sqs.ap-southeast-5.amazonaws.com", "AmazonSQS.ReceiveMessage", "ap-southeast-5"}] =
             requests()
  end

  test "a malformed region named only by the app does not end the polling chain" do
    start_supervised!({Oban, repo: Repo, testing: :manual, queues: [], plugins: false})
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sqs_polling(true)

    # A legacy account: a connection with no keys, so `resolve_aws_config/2` answers
    # `[]` and the region is left to `config :ex_aws`, which here is malformed.
    {:ok, %{uuid: uuid}} =
      Integrations.add_connection("aws_ses", "SES #{System.unique_integer([:positive])}")

    {:ok, _} =
      SendProfiles.create_send_profile(%{
        name: "SES profile #{System.unique_integer([:positive])}",
        integration_uuid: uuid,
        provider_kind: "aws_ses",
        from_email: "sender@example.com",
        enabled: true
      })

    queue_url = "https://sqs.eu-central-1.amazonaws.com/123456789012/queue"
    {:ok, _} = Emails.set_aws_tracking(uuid, %{"queue_url" => queue_url})
    {:ok, _} = Emails.set_sqs_queue_url(queue_url)

    previous = Application.get_all_env(:ex_aws)
    Application.put_env(:ex_aws, :region, "bogus")
    Application.put_env(:ex_aws, :access_key_id, @access_key)
    Application.put_env(:ex_aws, :secret_access_key, @secret)

    on_exit(fn ->
      for {key, _value} <- Application.get_all_env(:ex_aws),
          do: Application.delete_env(:ex_aws, key)

      for {key, value} <- previous, do: Application.put_env(:ex_aws, key, value)
    end)

    AwsHttpRecorder.install()

    log = capture_log(fn -> assert :ok = SQSPollingJob.perform(%Oban.Job{args: %{}}) end)

    assert log =~ "SQS Polling Job: ExAws request failed"
    assert requests() == []
    refute log =~ @secret
    refute log =~ @access_key

    worker = SQSPollingJob.worker_name()

    assert [_next] =
             Repo.all(from(j in Oban.Job, where: j.worker == ^worker and j.state == "scheduled"))
  end

  describe "the lookups for an account whose queue URL names a malformed region" do
    test "find nothing, send nothing and log no key" do
      bad = account_in("eu-central-1", "foo")
      AwsHttpRecorder.install(&answer/1)

      log =
        capture_log(fn ->
          assert [] = Emails.fetch_sqs_events_for_message(@target, integration_uuid: bad)
          assert [] = Emails.fetch_dlq_events_for_message(@target, integration_uuid: bad)
        end)

      assert requests() == []
      assert log =~ "SQS poll error"
      assert log =~ "DLQ poll error"
      refute log =~ @secret
      refute log =~ @access_key
    end
  end

  for region <- ~w(ap-southeast-5 eu-central-1) do
    describe "an account whose queue is in #{region}" do
      test "the polling cycle receives and deletes through the regional endpoint" do
        region = unquote(region)
        uuid = account_in(region)
        # The event is for a message the system sent, so the cycle processes it and
        # then deletes it from the queue.
        {:ok, _log} =
          Log.create_log(%{
            message_id: @target,
            to: "recipient@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent"
          })

        AwsHttpRecorder.install(&answer/1)

        assert [account] =
                 Enum.filter(SQSPollingJob.pollable_accounts(), &(&1.integration_uuid == uuid))

        log =
          capture_log(fn ->
            assert :ok = SQSPollingJob.run_cycle([account], Emails.get_sqs_config())
          end)

        assert [
                 {host, "AmazonSQS.ReceiveMessage", ^region},
                 {host, "AmazonSQS.DeleteMessage", ^region}
               ] = requests()

        assert host == "sqs.#{region}.amazonaws.com"
        refute log =~ @secret
        refute log =~ @access_key
      end

      test "the lookup of one message reads and deletes through the regional endpoint" do
        region = unquote(region)
        uuid = account_in(region)
        AwsHttpRecorder.install(&answer/1)

        log =
          capture_log(fn ->
            assert [%{"mail" => %{"messageId" => @target}}] =
                     Emails.fetch_sqs_events_for_message(@target, integration_uuid: uuid)
          end)

        assert [
                 {host, "AmazonSQS.ReceiveMessage", ^region},
                 {host, "AmazonSQS.DeleteMessage", ^region}
               ] =
                 requests()

        assert host == "sqs.#{region}.amazonaws.com"
        refute log =~ @secret
      end

      test "the lookup in the dead-letter queue reads through the regional endpoint" do
        region = unquote(region)
        uuid = account_in(region)
        AwsHttpRecorder.install(&answer/1)

        capture_log(fn ->
          assert [%{"mail" => %{"messageId" => @target}}] =
                   Emails.fetch_dlq_events_for_message(@target, integration_uuid: uuid)
        end)

        assert [{host, "AmazonSQS.ReceiveMessage", ^region}] = requests()
        assert host == "sqs.#{region}.amazonaws.com"
      end
    end
  end
end
