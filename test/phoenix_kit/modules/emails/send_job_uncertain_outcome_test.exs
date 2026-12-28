defmodule PhoenixKit.Modules.Emails.SendJobUncertainOutcomeTest do
  @moduledoc """
  A send core reports as `{:delivery_exception, _}` may already have reached
  the relay (its SMTP deadline expired, or the adapter raised mid-send). The
  job must not retry it, which would risk a duplicate, and the log row must
  not read "failed" or stay "queued".
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.ApplicationIntegration
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.SendJob
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.Repo
  alias Swoosh.Email

  defmodule StalledRelay do
    @moduledoc false
    # Answers the way core's mailer does when its send deadline expires.
    use Swoosh.Adapter

    @impl true
    def deliver(_email, _config), do: {:error, {:delivery_exception, :timeout}}
  end

  setup do
    previous = Application.get_env(:phoenix_kit, PhoenixKit.Mailer)
    previous_provider = Application.get_env(:phoenix_kit, :email_provider)
    Application.put_env(:phoenix_kit, PhoenixKit.Mailer, adapter: StalledRelay)
    ApplicationIntegration.register()
    Settings.update_boolean_setting_with_module("email_enabled", true, "email_system")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:phoenix_kit, PhoenixKit.Mailer, previous),
        else: Application.delete_env(:phoenix_kit, PhoenixKit.Mailer)

      if previous_provider,
        do: Application.put_env(:phoenix_kit, :email_provider, previous_provider),
        else: Application.delete_env(:phoenix_kit, :email_provider)
    end)

    :ok
  end

  defp log_with(attrs) do
    {:ok, log} =
      %{
        message_id: "uncertain-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "smtp",
        status: "queued"
      }
      |> Map.merge(attrs)
      |> Log.create_log()

    log
  end

  defp job_for(log) do
    email =
      Email.new()
      |> Email.to("ann@example.com")
      |> Email.from("noreply@example.com")
      |> Email.subject("Hi")
      |> Email.text_body("text")
      |> Email.header("X-PhoenixKit-Log-Id", log.uuid)

    %Oban.Job{attempt: 1, max_attempts: 5, args: %{"email" => Queue.serialize(email)}}
  end

  test "is cancelled instead of retried, and the row reads outcome unknown" do
    log = log_with(%{})

    capture_log(fn ->
      assert SendJob.perform(job_for(log)) == {:cancel, "{:delivery_exception, :timeout}"}
    end)

    row = Repo.get!(Log, log.uuid)
    assert row.status == "delayed"
    assert row.delayed_at
    assert row.failed_at == nil
    assert row.error_message =~ "may have been sent"
    # The after-send hook wrote this attempt up as a failure; that is cleared.
    assert Event.for_email_log_by_type(log.uuid, "failed") == []
  end

  test "a row a delivery notice already moved on is left alone" do
    log = log_with(%{status: "delivered"})

    assert {:ok, %Log{status: "delivered"}} =
             Interceptor.update_after_uncertain_send(log, "Outcome unknown")

    assert Repo.get!(Log, log.uuid).status == "delivered"
  end

  describe "the inline path (Provider.handle_after_send/2)" do
    alias PhoenixKit.Modules.Emails.Provider

    test "an uncertain outcome reads delayed, not failed" do
      log = log_with(%{})

      email =
        Email.new()
        |> Email.to("ann@example.com")
        |> Email.from("noreply@example.com")
        |> Email.header("X-PhoenixKit-Log-Id", log.uuid)

      capture_log(fn ->
        assert {:ok, %Log{}} =
                 Provider.handle_after_send(email, {:error, {:delivery_exception, :timeout}})
      end)

      row = Repo.get!(Log, log.uuid)
      assert row.status == "delayed"
      assert row.delayed_at
      assert row.failed_at == nil
      assert row.error_message =~ "may have been sent"
    end

    test "a row a notice already moved on is left alone" do
      log = log_with(%{status: "delivered"})

      email =
        Email.new()
        |> Email.to("ann@example.com")
        |> Email.from("noreply@example.com")
        |> Email.header("X-PhoenixKit-Log-Id", log.uuid)

      capture_log(fn ->
        assert {:ok, %Log{status: "delivered"}} =
                 Provider.handle_after_send(email, {:error, {:delivery_exception, :timeout}})
      end)

      assert Repo.get!(Log, log.uuid).status == "delivered"
    end

    test "an ordinary error still reads failed" do
      log = log_with(%{})

      email =
        Email.new()
        |> Email.to("ann@example.com")
        |> Email.from("noreply@example.com")
        |> Email.header("X-PhoenixKit-Log-Id", log.uuid)

      capture_log(fn ->
        assert {:ok, %Log{}} =
                 Provider.handle_after_send(email, {:error, {:relay_refused, :mailbox_full}})
      end)

      assert Repo.get!(Log, log.uuid).status == "failed"
    end
  end
end
