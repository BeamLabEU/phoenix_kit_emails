defmodule PhoenixKit.Modules.Emails.SendErrorRedactionTest do
  @moduledoc """
  A failed send leaves its reason in three places: the server log, the email's
  log row (with its `failed` event) and the job's errors, which Oban writes from
  what the job returns. None of them may hold the connection's credential.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.ApplicationIntegration
  alias PhoenixKit.Modules.Emails.BrevoClient
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Provider
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.SendJob
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.Repo
  alias Swoosh.Email

  @secret "zz9SECRETvalue"

  defmodule ScriptedRelay do
    @moduledoc false
    use Swoosh.Adapter

    @impl true
    def deliver(_email, _config),
      do: {:error, Application.fetch_env!(:phoenix_kit_emails, :scripted_reason)}
  end

  defmodule RefusingClient do
    @moduledoc false
    def run(request) do
      [key] = Req.Request.get_header(request, "api-key")

      {request, %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "api-key", key}}}
    end
  end

  setup do
    previous = Application.get_env(:phoenix_kit, PhoenixKit.Mailer)
    previous_provider = Application.get_env(:phoenix_kit, :email_provider)
    Application.put_env(:phoenix_kit, PhoenixKit.Mailer, adapter: ScriptedRelay)
    ApplicationIntegration.register()
    Settings.update_boolean_setting_with_module("email_enabled", true, "email_system")

    on_exit(fn ->
      Application.delete_env(:phoenix_kit_emails, :scripted_reason)

      if previous,
        do: Application.put_env(:phoenix_kit, PhoenixKit.Mailer, previous),
        else: Application.delete_env(:phoenix_kit, PhoenixKit.Mailer)

      if previous_provider,
        do: Application.put_env(:phoenix_kit, :email_provider, previous_provider),
        else: Application.delete_env(:phoenix_kit, :email_provider)
    end)
  end

  # What a provider key saved with a trailing line break ends in, and the other
  # ways a reason has been seen to carry a credential.
  defp reasons do
    refused = {:invalid_header_value, "api-key", @secret <> "\n"}

    [
      %Finch.HTTPError{module: Mint.HTTP1, reason: refused},
      %Mint.HTTPError{module: Mint.HTTP1, reason: refused},
      refused,
      %ArgumentError{message: "bad config: [api_key: \"#{@secret}\"]"},
      {:weird, [password: @secret]},
      {:weird, [{"api-key", @secret}]},
      %{code: "Refused", message: "api_key=#{@secret} is not valid"},
      {400, %{"message" => "no", "api_key" => @secret}},
      "could not open https://user:#{@secret}@relay.test"
    ]
  end

  test "the job leaves the credential in no log line, row, event or job error" do
    for reason <- reasons(), attempt <- [1, 5] do
      Application.put_env(:phoenix_kit_emails, :scripted_reason, reason)
      log = queued_log()

      job = %Oban.Job{
        attempt: attempt,
        max_attempts: 5,
        args: %{"email" => Queue.serialize(email_for(log))}
      }

      lines =
        capture_log(fn -> send(self(), {:result, SendJob.perform(job)}) end) |> own_lines()

      assert_received {:result, {:error, _} = result}
      assert_hidden(result, reason)
      assert_hidden(lines, reason)
      assert_row_hidden(log, reason)
    end
  end

  test "the inline path writes the reason without the credential" do
    for reason <- reasons() do
      log = queued_log()
      capture_log(fn -> Provider.handle_after_send(email_for(log), {:error, reason}) end)
      assert_row_hidden(log, reason)
    end
  end

  test "an uncertain outcome is cancelled without the credential" do
    reason = {:delivery_exception, %ArgumentError{message: "api_key: \"#{@secret}\""}}
    Application.put_env(:phoenix_kit_emails, :scripted_reason, reason)
    log = queued_log()

    job = %Oban.Job{
      attempt: 1,
      max_attempts: 5,
      args: %{"email" => Queue.serialize(email_for(log))}
    }

    lines = capture_log(fn -> send(self(), {:result, SendJob.perform(job)}) end) |> own_lines()

    assert_received {:result, {:cancel, _} = result}
    assert_hidden(result, reason)
    assert_hidden(lines, reason)
  end

  test "what the provider said stays readable in the row" do
    for {reason, expected} <- [
          {%{code: "MessageRejected", message: "Email address is not verified."},
           "Email address is not verified."},
          {{:retries_exceeded, {:network_failure, ~c"smtp.test", {:error, :nxdomain}}},
           "nxdomain"},
          {{429, %{"message" => "slow down"}}, "slow down"},
          {:not_configured, "not_configured"},
          {"Mailbox unavailable", "Mailbox unavailable"}
        ] do
      log = queued_log()
      {:ok, row} = Interceptor.update_after_failure(log, reason)
      assert row.error_message =~ expected
    end
  end

  # Postgres refuses a NUL in `text` and `jsonb`, so the write would raise and
  # the row would stay "queued".
  test "a reason with a NUL byte still closes the row" do
    for reason <- ["Mailbox \0 unavailable", {550, "Mailbox \0 unavailable"}, <<255, 0, "gone">>] do
      log = queued_log()
      assert {:ok, %Log{status: "failed"} = row} = Interceptor.update_after_failure(log, reason)
      refute row.error_message =~ <<0>>
      assert [_] = Event.for_email_log_by_type(log.uuid, "failed")
    end
  end

  test "a job without a message does not log what it holds" do
    log =
      capture_log(fn ->
        assert {:cancel, :malformed_args} =
                 SendJob.perform(%Oban.Job{args: %{"html_body" => "/users/log-in/#{@secret}"}})
      end)

    assert log =~ "html_body"
    refute log =~ @secret
  end

  test "a Brevo key the HTTP client refuses is neither logged nor returned" do
    log =
      capture_log([metadata: :all], fn ->
        send(
          self(),
          {:result, BrevoClient.fetch_events(@secret <> "\n", [], adapter: RefusingClient)}
        )
      end)

    assert_received {:result, {:error, reason}}
    refute inspect(reason) =~ @secret
    refute log =~ @secret
  end

  defp assert_row_hidden(log, reason) do
    row = Repo.get!(Log, log.uuid)
    assert row.status == "failed"
    assert row.error_message not in [nil, ""]
    assert_hidden(row, reason)
    assert_hidden(Repo.all(Event), reason)
  end

  defp assert_hidden(value, reason),
    do:
      refute(
        inspect(value, limit: :infinity, printable_limit: :infinity) =~ @secret,
        "leaked for #{inspect(reason)}"
      )

  # Core writes a delivery line of its own; what it hides is core's business.
  defp own_lines(log),
    do:
      log |> String.split("\n") |> Enum.reject(&(&1 =~ "[PhoenixKit.Mailer]")) |> Enum.join("\n")

  defp queued_log do
    {:ok, log} =
      Log.create_log(%{
        message_id: "redaction-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "smtp",
        status: "queued"
      })

    log
  end

  defp email_for(log) do
    Email.new()
    |> Email.to("ann@example.com")
    |> Email.from("noreply@example.com")
    |> Email.subject("Hi")
    |> Email.text_body("text")
    |> Email.header("X-PhoenixKit-Log-Id", log.uuid)
  end
end
