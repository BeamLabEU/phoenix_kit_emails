defmodule PhoenixKit.Modules.Emails.SendErrorRedactionTest do
  @moduledoc """
  A failed send leaves its reason in three places: the server log, the email's
  log row (with its `failed` event) and the job's errors, which Oban writes from
  what the job returns. None of them may hold the connection's credential.
  """
  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.ApplicationIntegration
  alias PhoenixKit.Modules.Emails.BrevoClient
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Provider
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.RateLimiter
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

  # Rebuilding the message raises here, and the exception quotes the value it
  # was given. Stands for any raise between the queue and the adapter.
  defp raising_job(attempt, log) do
    headers = %{
      "X-PhoenixKit-Log-Id" => log.uuid,
      "X-Extra" => %{"api_key" => @secret, "for" => "ann@example.com"}
    }

    %Oban.Job{
      attempt: attempt,
      max_attempts: 5,
      args: %{"email" => Map.put(Queue.serialize(email_for(log)), "headers", headers)}
    }
  end

  defp raised(job) do
    SendJob.perform(job)
  rescue
    error -> {error, __STACKTRACE__}
  end

  test "a job that raises keeps the credential and the call's arguments out of its errors" do
    for attempt <- [1, 5] do
      log = queued_log()
      lines = capture_log(fn -> send(self(), {:raised, raised(raising_job(attempt, log))}) end)
      assert_received {:raised, {error, stacktrace}}

      # What Oban writes into the job's errors.
      written = Exception.format(:error, error, stacktrace)
      refute written =~ @secret
      refute lines =~ @secret
      refute written =~ "ann@example.com"
      # The kind only: an exception's message quotes what it was given.
      assert error.message == "ArgumentError"
      assert Enum.all?(stacktrace, fn frame -> is_integer(elem(frame, tuple_size(frame) - 2)) end)

      row = Repo.get!(Log, log.uuid)
      # Only the last attempt closes the row; before it Oban retries.
      assert row.status == if(attempt == 5, do: "failed", else: "queued")
      refute inspect(row, limit: :infinity, printable_limit: :infinity) =~ @secret
    end
  end

  # A `KeyError`, a `MatchError` or Swoosh's own check prints the term it was
  # given, and in this job that term is a piece of the mail.
  test "a job that raises leaves no word of the mail in the row, its event or its errors" do
    log = queued_log()

    headers = %{
      "X-PhoenixKit-Log-Id" => log.uuid,
      "X-Extra" => %{
        "subject" => "zz9SUBJECT",
        "body" => "Sign in: https://app.example.com/users/log-in/zz9SIGNIN"
      }
    }

    job = %Oban.Job{
      attempt: 5,
      max_attempts: 5,
      args: %{"email" => Map.put(Queue.serialize(email_for(log)), "headers", headers)}
    }

    lines = capture_log(fn -> send(self(), {:raised, raised(job)}) end)
    assert_received {:raised, {error, stacktrace}}

    refute Exception.format(:error, error, stacktrace) =~ "zz9"
    refute lines =~ "zz9"

    # What the admin reads on the email and in the queue.
    sentence = "The message could not be prepared for sending (ArgumentError)."

    assert %Log{status: "failed", error_message: ^sentence} = Repo.get!(Log, log.uuid)
    assert [event] = Event.for_email_log_by_type(log.uuid, "failed")
    assert event.failure_reason == sentence
    refute inspect(event.event_data) =~ "zz9"
  end

  # Here the value is not in the exception's message but among the arguments of
  # the call that had no clause for it, in the top frame of the stacktrace.
  test "a job that raises keeps a call's arguments out of its errors" do
    log = queued_log()

    job = %Oban.Job{
      attempt: 5,
      max_attempts: 5,
      args: %{"email" => Map.put(Queue.serialize(email_for(log)), "to", @secret)}
    }

    lines = capture_log(fn -> send(self(), {:raised, raised(job)}) end)
    assert_received {:raised, {error, stacktrace}}

    written = Exception.format(:error, error, stacktrace)
    refute written =~ @secret
    refute lines =~ @secret
    assert written =~ "FunctionClauseError"
    assert written =~ "Queue.put_recipients/3"
  end

  test "a row deleted under the after-send hook is not printed into the log" do
    log = queued_log()
    handler = "delete-under-the-hook-#{log.uuid}"
    test = self()

    # The retention cleanup can delete a row between the hook's read and write;
    # Ecto's stale error then carries the whole row.
    :telemetry.attach(
      handler,
      [:phoenix_kit_emails, :test, :repo, :query],
      fn _event, _measurements, %{source: source, query: query}, _config ->
        if self() == test and source == "phoenix_kit_email_logs" and
             String.starts_with?(query, "SELECT") do
          :telemetry.detach(handler)
          Repo.delete_all(from(l in Log, where: l.uuid == ^log.uuid))
        end
      end,
      nil
    )

    lines =
      capture_log(fn -> Provider.handle_after_send(email_for(log), {:error, :timeout}) end)

    assert lines =~ "Failed to update email tracking: "
    assert lines =~ "Ecto.StaleEntryError"
    refute lines =~ "ann@example.com"
  end

  test "a long reason is still recorded as a failed event, cut to the column" do
    log = queued_log()
    reason = String.duplicate("щ", 240) <> " api_key=#{@secret} " <> String.duplicate("x", 200)

    capture_log(fn -> Provider.handle_after_send(email_for(log), {:error, reason}) end)

    assert [event] = Event.for_email_log_by_type(log.uuid, "failed")
    assert String.length(event.failure_reason) == 255
    refute event.failure_reason =~ "zz9"
    assert event.event_data["reason"] =~ "api_key=***"
  end

  # Each of these writers reads the row and then writes it. The retention cleanup
  # can delete it in between, and Ecto's stale error carries the whole row.
  test "a row deleted under the job's own writes is not printed into the log" do
    depth = :erlang.system_flag(:backtrace_depth, 60)
    on_exit(fn -> :erlang.system_flag(:backtrace_depth, depth) end)

    reject = fn log ->
      :ok = RateLimiter.add_to_blocklist("ann@example.com", "manual_block")
      job = job_for(log, 1)
      assert {:cancel, :recipient_blocked} = SendJob.perform(job)
    end

    # Without the after-send hook nothing has touched the row, so it is the job
    # that writes it.
    unhooked = fn reason, attempt ->
      fn log ->
        Application.delete_env(:phoenix_kit, :email_provider)
        Application.put_env(:phoenix_kit_emails, :scripted_reason, reason)
        SendJob.perform(job_for(log, attempt))
        ApplicationIntegration.register()
      end
    end

    cases = [
      {:fail_log, "could not close", fn log -> raised(raising_job(5, log)) end},
      {:uncertain_log, "could not close", unhooked.({:delivery_exception, :boom}, 1)},
      {:fail_queued_log, "could not close", unhooked.({429, %{"message" => "slow"}}, 5)},
      {:reject_log, "could not reject", reject}
    ]

    for {writer, words, run} <- cases do
      log = queued_log()
      delete_under(writer, log)

      lines = capture_log(fn -> run.(log) end) |> own_lines()

      assert lines =~ "[Emails.SendJob] #{words} the log row: ", "no warning from #{writer}"
      assert lines =~ "Ecto.StaleEntryError"
      refute lines =~ "ann@example.com", "#{writer} printed the recipient"
    end
  end

  test "a raise or an exit while logging a message keeps its values out of the log" do
    email =
      Email.new()
      |> Email.to("ann@example.com")
      |> Email.from("noreply@example.com")
      |> Email.subject("Hi")
      |> Email.text_body("text")

    on_exit(fn -> Repo.run_on(nil, nil) end)

    for {fail, kept} <- [
          {fn -> raise ArgumentError, "api_key: \"#{@secret}\"" end, "ArgumentError"},
          # The value is not in the message but in the call that had no clause.
          {fn -> List.first(Process.get(:unset, %{body: @secret})) end, "FunctionClauseError"},
          {fn -> exit({:timeout, {GenServer, :call, [:pool, {:insert, @secret}, 5000]}}) end,
           "GenServer"}
        ] do
      Repo.run_on(:insert, fail)

      lines =
        capture_log([metadata: :all], fn ->
          assert Interceptor.intercept_before_send(email) == email
        end)

      Repo.run_on(nil, nil)

      assert lines =~ kept
      refute lines =~ @secret, "leaked with #{kept}"
    end
  end

  defp job_for(log, attempt) do
    %Oban.Job{
      attempt: attempt,
      max_attempts: 5,
      args: %{"email" => Queue.serialize(email_for(log))}
    }
  end

  # Deletes the row right after the read `SendJob.writer/_` makes of it.
  defp delete_under(writer, log) do
    handler = "delete-under-#{writer}-#{log.uuid}"
    test = self()

    :telemetry.attach(
      handler,
      [:phoenix_kit_emails, :test, :repo, :query],
      fn _event, _measurements, %{source: source, query: query}, _config ->
        if self() == test and source == "phoenix_kit_email_logs" and
             String.starts_with?(query, "SELECT") and in_function?(writer) do
          :telemetry.detach(handler)
          Repo.delete_all(from(l in Log, where: l.uuid == ^log.uuid))
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp in_function?(function) do
    {:current_stacktrace, frames} = Process.info(self(), :current_stacktrace)
    Enum.any?(frames, &match?({SendJob, ^function, _, _}, &1))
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
