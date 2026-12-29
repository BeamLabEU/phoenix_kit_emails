defmodule PhoenixKit.Modules.Emails.ManualSyncTest do
  @moduledoc """
  The details page's "sync status": `Emails.sync_email_status/1` looks for the
  message's notices on the queue, processes them and deletes them. It used to
  delete every match while searching, then keep one notice per event type and
  ignore failures, so a second open or click and any notice that failed to
  process were gone from the queue without having been recorded.

  Every ExAws request is recorded and answered locally.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Email.SendProfiles
  alias PhoenixKit.Integrations
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Web.Details, as: DetailsLive
  alias PhoenixKit.Modules.Emails.Web.Emails, as: EmailsLive
  alias PhoenixKitEmails.Test.AwsHttpRecorder
  alias PhoenixKitEmails.Test.Repo

  @known "known-message-id"

  @core_has_request Code.ensure_loaded?(PhoenixKit.AWS.Request) and
                      function_exported?(PhoenixKit.AWS.Request, :config, 2)
  @moduletag skip: if(@core_has_request, do: false, else: "core has no PhoenixKit.AWS.Request")

  setup do
    Emails.invalidate_aws_credentials_cache()
    {:ok, _} = Emails.enable_system()
    Emails.set_ses_events(true)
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
    # The sync refuses to start without the selected connection's credentials.
    {:ok, _} = PhoenixKit.Settings.update_setting("emails_aws_integration_uuid", uuid)
    Emails.invalidate_aws_credentials_cache()

    {:ok, log} =
      Log.create_log(%{
        message_id: @known,
        to: "recipient@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: "delivered",
        integration_uuid: uuid
      })

    %{log: log}
  end

  defp message(handle, ses_event) do
    sns = %{"Type" => "Notification", "Message" => JSON.encode!(ses_event)}
    %{"MessageId" => "id-" <> handle, "ReceiptHandle" => handle, "Body" => JSON.encode!(sns)}
  end

  defp open_at(timestamp) do
    %{
      "eventType" => "Open",
      "mail" => %{"messageId" => @known},
      "open" => %{"timestamp" => timestamp, "ipAddress" => "192.0.2.1"}
    }
  end

  defp deleted_handles(acc \\ []) do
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

  test "every notice is processed, and only the processed ones leave the queue", %{log: log} do
    messages = [
      message("open-1", open_at("2026-07-12T12:00:00.000Z")),
      message("open-2", open_at("2026-07-12T15:00:00.000Z")),
      # Processing answers an error for this one: it must stay on the queue.
      message("fails", %{"eventType" => "Something", "mail" => %{"messageId" => @known}}),
      # Another message's notice is not this search's to touch.
      message("other", %{"eventType" => "Delivery", "mail" => %{"messageId" => "someone-elses"}})
    ]

    AwsHttpRecorder.install(fn {_method, _url, headers, _body} ->
      case List.keyfind(headers, "x-amz-target", 0) do
        {_, "AmazonSQS.ReceiveMessage"} -> {200, JSON.encode!(%{"Messages" => messages})}
        _ -> {200, "{}"}
      end
    end)

    capture_log(fn ->
      assert {:ok, result} = Emails.sync_email_status(@known)
      assert %{events_processed: 2, events_failed: 1, total_events_found: 3} = result
    end)

    assert deleted_handles() == ["open-1", "open-2"]

    opens =
      log.uuid
      |> Event.for_email_log()
      |> Enum.filter(&(&1.event_type == "open"))
      |> Enum.map(& &1.occurred_at)
      |> Enum.sort(DateTime)

    assert opens == [~U[2026-07-12 12:00:00Z], ~U[2026-07-12 15:00:00Z]]
  end

  test "a log on an account is synced when the globally selected connection has no keys" do
    # The sync used to refuse ("AWS credentials not configured") unless the
    # global selection had keys, though it searches the log's own account.
    # Here the selection points at a second connection that has none.
    {:ok, %{uuid: keyless}} =
      Integrations.add_connection("aws_ses", "Keyless #{System.unique_integer([:positive])}")

    {:ok, _} = PhoenixKit.Settings.update_setting("emails_aws_integration_uuid", keyless)
    Emails.invalidate_aws_credentials_cache()
    refute Emails.aws_configured?()

    messages = [message("open-1", open_at("2026-07-12T12:00:00.000Z"))]

    AwsHttpRecorder.install(fn {_method, _url, headers, _body} ->
      case List.keyfind(headers, "x-amz-target", 0) do
        {_, "AmazonSQS.ReceiveMessage"} -> {200, JSON.encode!(%{"Messages" => messages})}
        _ -> {200, "{}"}
      end
    end)

    capture_log(fn ->
      assert {:ok, %{events_processed: 1}} = Emails.sync_email_status(@known)
    end)
  end

  test "an error on the emails page after a sync is logged by its name only", %{log: log} do
    messages = [message("open-1", open_at("2026-07-12T12:00:00.000Z"))]

    AwsHttpRecorder.install(fn {_method, _url, headers, _body} ->
      case List.keyfind(headers, "x-amz-target", 0) do
        {_, "AmazonSQS.ReceiveMessage"} -> {200, JSON.encode!(%{"Messages" => messages})}
        _ -> {200, "{}"}
      end
    end)

    # No `:logs` assign, so refreshing the row raises a KeyError, whose text
    # prints every assign the page holds.
    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}, held: "zz9 recipient and body"},
      private: %{live_temp: %{}}
    }

    lines =
      capture_log([metadata: :all], fn ->
        assert {:noreply, socket} =
                 EmailsLive.handle_event("sync_log", %{"uuid" => log.uuid}, socket)

        assert socket.assigns.flash["error"] == "Failed to update email status"
      end)

    assert lines =~ "Exception while syncing email status"
    assert lines =~ "KeyError"
    refute lines =~ "zz9"
  end

  # Fails inside the lookup the sync starts with, and nowhere else: the
  # settings reads before it go through the same repo.
  defp fail_the_lookup(fun) do
    depth = :erlang.system_flag(:backtrace_depth, 60)

    on_exit(fn ->
      :erlang.system_flag(:backtrace_depth, depth)
      Repo.run_on(nil, nil)
    end)

    Repo.run_on(:all, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
      if Enum.any?(stack, &match?({Log, :get_log_by_message_id, _, _}, &1)), do: fun.()
    end)
  end

  test "a sync that raised answers an atom, and logs the error's name only" do
    for {fail, name} <- [
          {fn -> raise ArgumentError, "api_key: zz9SECRET for ann@example.com" end,
           "ArgumentError"},
          # The values are not in the message but in the call that had no clause.
          {fn -> List.first(Process.get(:unset, %{to: "ann@example.com", key: "zz9SECRET"})) end,
           "FunctionClauseError"}
        ] do
      fail_the_lookup(fail)

      lines =
        capture_log([metadata: :all], fn ->
          assert Emails.sync_email_status(@known) == {:error, :sync_failed}
        end)

      assert lines =~ "Error during email status sync"
      assert lines =~ name
      refute lines =~ "zz9SECRET"
      refute lines =~ "ann@"
    end
  end

  # A setting that cannot be read answers "off", so the lookup the sync starts
  # with can be refused after the sync was not.
  test "a sync whose lookup finds the system off says so" do
    depth = :erlang.system_flag(:backtrace_depth, 60)

    on_exit(fn ->
      :erlang.system_flag(:backtrace_depth, depth)
      Repo.run_on(nil, nil)
    end)

    Repo.run_on(:all, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({Emails, :get_log_by_message_id, _, _}, &1)),
        do: raise("settings are away")
    end)

    # An id of neither known shape, and one of the package's own.
    for id <- [@known, "pk_0123456789abcdef"] do
      capture_log(fn ->
        assert Emails.sync_email_status(id) == {:error, :email_system_disabled}, id
      end)
    end
  end

  test "the email's page says a failed sync in words of its own", %{log: log} do
    fail_the_lookup(fn -> raise ArgumentError, "api_key: zz9SECRET" end)

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}, email_log: %{log | aws_message_id: nil}},
      private: %{live_temp: %{}}
    }

    capture_log(fn ->
      assert {:noreply, socket} = DetailsLive.handle_event("sync_status", %{}, socket)

      assert socket.assigns.flash["error"] ==
               "An internal error occurred. Details are in the server log."
    end)
  end

  test "refuses while SES event processing is off, so no notice is processed or deleted" do
    Emails.set_ses_events(false)

    # The webhook refuses notices while the switch is off; a manual sync must
    # not process — and delete — queue messages either.
    assert {:error, :ses_events_disabled} = Emails.sync_email_status(@known)
  end

  test "answers atoms for the configuration refusals, not English sentences" do
    Emails.disable_system()
    assert {:error, :email_system_disabled} = Emails.sync_email_status(@known)
  end
end
