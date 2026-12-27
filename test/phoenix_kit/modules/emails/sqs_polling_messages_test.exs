defmodule PhoenixKit.Modules.Emails.SQSPollingMessagesTest do
  @moduledoc """
  What one polling cycle does with each message it receives, through the real
  receive → process → delete path (every ExAws request is recorded and answered
  locally): which messages are deleted from the queue, which are left for
  another delivery, and that one message failing does not end the cycle.
  """

  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Email.SendProfiles
  alias PhoenixKit.Integrations
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.SQSPollingJob
  alias PhoenixKitEmails.Test.AwsHttpRecorder

  @known "known-message-id"

  @core_has_request Code.ensure_loaded?(PhoenixKit.AWS.Request) and
                      function_exported?(PhoenixKit.AWS.Request, :config, 2)
  @moduletag skip: if(@core_has_request, do: false, else: "core has no PhoenixKit.AWS.Request")

  setup do
    Emails.invalidate_aws_credentials_cache()
    {:ok, _} = Emails.enable_system()
    on_exit(fn -> Emails.invalidate_aws_credentials_cache() end)

    {:ok, %{uuid: uuid}} =
      Integrations.add_connection("aws_ses", "SES #{System.unique_integer([:positive])}")

    {:ok, _} =
      Integrations.save_setup(uuid, %{
        "access_key" => "AKIATEST",
        "secret_key" => "secret",
        "aws_region" => "eu-central-1"
      })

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
    Emails.invalidate_aws_credentials_cache()

    {:ok, _log} =
      Log.create_log(%{
        message_id: @known,
        to: "recipient@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: "sent"
      })

    [account] = Enum.filter(SQSPollingJob.pollable_accounts(), &(&1.integration_uuid == uuid))
    %{account: account}
  end

  # An SQS message named `handle` whose body is the SNS envelope `sns`.
  defp message(handle, sns) do
    %{"MessageId" => "id-" <> handle, "ReceiptHandle" => handle, "Body" => JSON.encode!(sns)}
  end

  defp notification(ses_event) do
    %{"Type" => "Notification", "Message" => ses_event}
  end

  defp delivery(message_id) do
    JSON.encode!(%{"eventType" => "Delivery", "mail" => %{"messageId" => message_id}})
  end

  # Runs one cycle that receives `messages`; returns the receipt handles the
  # cycle deleted from the queue.
  defp deleted_in_cycle(account, messages) do
    AwsHttpRecorder.install(fn {_method, _url, headers, _body} ->
      case List.keyfind(headers, "x-amz-target", 0) do
        {_, "AmazonSQS.ReceiveMessage"} -> {200, JSON.encode!(%{"Messages" => messages})}
        _ -> {200, "{}"}
      end
    end)

    capture_log(fn ->
      assert :ok = SQSPollingJob.run_cycle([account], Emails.get_sqs_config())
    end)

    deleted_handles([])
  end

  defp deleted_handles(acc) do
    receive do
      {:aws_http, :post, _url, headers, body} ->
        case List.keyfind(headers, "x-amz-target", 0) do
          {_, "AmazonSQS.DeleteMessage"} ->
            deleted_handles([JSON.decode!(body)["ReceiptHandle"] | acc])

          _ ->
            deleted_handles(acc)
        end
    after
      0 -> Enum.sort(acc)
    end
  end

  test "SNS's own notices and unknown event types are deleted; an early event is kept", %{
    account: account
  } do
    messages = [
      message("subscription", %{
        "Type" => "SubscriptionConfirmation",
        "TopicArn" => "arn:aws:sns:eu-central-1:123456789012:topic",
        "SubscribeURL" => "https://sns.eu-central-1.amazonaws.com/?Action=ConfirmSubscription"
      }),
      message("unsubscribe", %{"Type" => "UnsubscribeConfirmation"}),
      message(
        "validation",
        notification("Successfully validated SNS topic for Amazon SES event publishing.")
      ),
      message(
        "unknown-type",
        notification(
          JSON.encode!(%{"eventType" => "Something", "mail" => %{"messageId" => @known}})
        )
      ),
      # The log of this one is not written yet: it must come round again.
      message("early", notification(delivery("not-logged-yet"))),
      message("processed", notification(delivery(@known)))
    ]

    assert deleted_in_cycle(account, messages) ==
             ~w(processed subscription unknown-type unsubscribe validation)
  end

  test "a deleted SubscriptionConfirmation is logged with how to recover", %{account: account} do
    messages = [
      message("subscription", %{
        "Type" => "SubscriptionConfirmation",
        "TopicArn" => "arn:aws:sns:eu-central-1:123456789012:topic",
        "SubscribeURL" => "https://sns.eu-central-1.amazonaws.com/?Action=ConfirmSubscription"
      })
    ]

    log =
      capture_log(fn -> assert deleted_in_cycle(account, messages) == ["subscription"] end)

    assert log =~ "recreate the subscription from the AWS account that owns the queue"
    assert log =~ "confirm the pending subscription in the SNS console"
  end

  test "a message whose processing raises does not end the cycle", %{account: account} do
    messages = [
      # `Message` is a string in every real notification.
      message("raises", notification(42)),
      message("processed", notification(delivery(@known)))
    ]

    # The cycle runs each message in a task linked to its caller: without the
    # rescue the raise takes this test process down with it.
    assert deleted_in_cycle(account, messages) == ["processed"]
  end
end
