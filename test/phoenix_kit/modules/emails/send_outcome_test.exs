defmodule PhoenixKit.Modules.Emails.SendOutcomeTest do
  @moduledoc """
  Which failed sends may have reached the recipient. Those must not be sent
  again and their row must not read "failed"; everything else is retried as
  before, because a mail wrongly cancelled is never sent at all.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.ApplicationIntegration
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Provider
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.SendJob
  alias PhoenixKit.Modules.Emails.SendOutcome
  alias PhoenixKit.Modules.Emails.Web.SendErrorMessage
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.FakeSmtp
  alias PhoenixKitEmails.Test.Repo
  alias Swoosh.Adapters.SMTP
  alias Swoosh.Email

  # Answers whatever the test put there.
  defmodule ScriptedRelay do
    @moduledoc false
    use Swoosh.Adapter

    @impl true
    def deliver(_email, _config),
      do: {:error, Application.fetch_env!(:phoenix_kit_emails, :scripted_reason)}
  end

  defp smtp(failure), do: {:send, {failure, ~c"smtp.test", "451 later\r\n"}}

  defp transport(reason, phase \\ nil), do: %Finch.TransportError{reason: reason, phase: phase}

  defp http(reason, module \\ Mint.HTTP1),
    do: %Finch.HTTPError{reason: reason, module: module}

  defp uncertain do
    [
      {{:delivery_exception, :timeout}, "send was interrupted"},
      {{:delivery_exception, ArgumentError}, "send was interrupted"},
      {{:send, {:network_failure, ~c"smtp.test", {:error, :closed}}}, "broke off"},
      {{:send, {:network_failure, ~c"smtp.test", {:error, :timeout}}}, "broke off"},
      {{:send, {:unexpected_response, ~c"smtp.test", "garbage\r\n"}}, "could not be read"},
      {{:send, {:permanent_failure, ~c"smtp.test", "250-queued\r\n250 ok\r\n"}},
       "multiline success reply"},
      {http(:invalid_status_line), "could not be read"},
      {http(:invalid_header), "could not be read"},
      {http(:invalid_chunk_size), "could not be read"},
      {http(:missing_crlf_after_chunk), "could not be read"},
      {http(:invalid_trailer_header), "could not be read"},
      {http(:more_than_one_content_length_header), "could not be read"},
      {http(:transfer_encoding_and_content_length), "could not be read"},
      {http(:empty_token_list), "could not be read"},
      {http({:invalid_content_length_header, "x"}), "could not be read"},
      {http({:invalid_token_list, "x"}), "could not be read"},
      {http({:unexpected_data, "x"}), "could not be read"},
      {http({:response_line_too_long, 9, 1}), "could not be read"},
      {http({:max_header_list_size_exceeded, 9, 1}), "could not be read"},
      {transport(:timeout), "did not answer in time"},
      # The same responses as Req wraps them, and as Finch before 0.22 has them.
      {%Req.HTTPError{protocol: :http1, reason: :invalid_status_line}, "could not be read"},
      {%Mint.HTTPError{module: Mint.HTTP1, reason: :invalid_status_line}, "could not be read"},
      {{:acceptance_unknown, 200, "{}"}, "could not be read"}
    ]
  end

  defp retried do
    [
      # SMTP: nothing was handed over, or the server refused.
      {:retries_exceeded, {:network_failure, ~c"smtp.test", {:error, :closed}}},
      {:no_more_hosts, {:permanent_failure, ~c"smtp.test", :auth_failed}},
      smtp(:temporary_failure),
      # Before the session opened (banner, EHLO, AUTH), whatever the reply.
      {:retries_exceeded, {:unexpected_response, ~c"smtp.test", "220 hello\r\n"}},
      {:no_more_hosts, {:permanent_failure, ~c"smtp.test", "250-hello\r\n"}},
      {:send, {:permanent_failure, ~c"smtp.test", "550 no such user\r\n"}},
      # A 2xx refusal of a recipient comes before the body: nothing was sent.
      {:send, {:permanent_failure, ~c"smtp.test", "252 cannot verify\r\n"}},
      # HTTP: the request never left.
      transport(:timeout, :connect),
      transport(:econnrefused, :connect),
      %Finch.Error{reason: :connection_not_ready},
      %Finch.Error{reason: :pool_not_available},
      %Finch.Error{reason: :connection_dead},
      http({:invalid_header_value, "api-key", "k\n"}),
      http({:invalid_request_target, "/ x"}),
      http(:closed),
      # A pooled connection the server closed looks like this: kept on retry.
      transport(:closed),
      transport(:econnreset),
      # Not covered: HTTP/2, and clients that report no phase.
      http(:invalid_header, Mint.HTTP2),
      %Req.HTTPError{protocol: :http2, reason: :invalid_header},
      %Req.HTTPError{protocol: :http2, reason: :request_timeout},
      # Req wraps Finch.Error as HTTP/2, "never sent" reasons included.
      %Req.HTTPError{protocol: :http2, reason: :pool_not_available},
      %Mint.HTTPError{module: Mint.HTTP2, reason: :invalid_header},
      %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "api-key", "k\n"}},
      %Req.TransportError{reason: :timeout},
      %Mint.TransportError{reason: :timeout},
      # Finch before 0.25 has no phase to tell connecting from waiting.
      Map.delete(transport(:timeout), :phase),
      %Finch.Error{reason: :connection_closed},
      :timeout,
      :closed,
      # The provider answered.
      {429, %{"message" => "slow down"}},
      {504, "gateway timeout"},
      %{code: "Throttling", message: "slow down"},
      {:not_sent, DBConnection.ConnectionError},
      :not_configured,
      :something_nobody_planned
    ]
  end

  describe "classify/1" do
    test "names the outcome unknown where the message may have left" do
      for {reason, expected} <- uncertain() do
        assert {:uncertain, sentence} = SendOutcome.classify(reason), inspect(reason)
        assert sentence =~ expected, inspect(reason)
      end
    end

    test "retries everything else, including shapes it does not know" do
      for reason <- retried() do
        assert SendOutcome.classify(reason) == :retry, inspect(reason)
      end
    end
  end

  describe "through the job and the inline path" do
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

    test "an uncertain send is cancelled and its row reads delayed" do
      for {reason, expected} <- uncertain() do
        {log, result} = run_job(reason)

        assert {:cancel, cause} = result
        assert cause == SendErrorMessage.log_reason(reason), inspect(reason)
        row = Repo.get!(Log, log.uuid)
        assert row.status == "delayed", inspect(reason)
        assert row.failed_at == nil
        assert row.error_message =~ expected
        assert row.error_message =~ "Not retried"
      end
    end

    test "every other failure is still handed back to Oban" do
      for reason <- [
            {:retries_exceeded, {:network_failure, ~c"smtp.test", {:error, :closed}}},
            transport(:closed),
            {429, %{"message" => "slow down"}}
          ] do
        {log, result} = run_job(reason)

        assert {:error, cause} = result
        assert cause == SendErrorMessage.log_reason(reason), inspect(reason)
        assert Repo.get!(Log, log.uuid).status == "failed", inspect(reason)
      end
    end

    test "the inline path writes the same two statuses" do
      for {reason, status} <- [
            {{:send, {:network_failure, ~c"smtp.test", {:error, :closed}}}, "delayed"},
            {transport(:timeout), "delayed"},
            {transport(:closed), "failed"}
          ] do
        log = queued_log()

        capture_log(fn -> Provider.handle_after_send(email_for(log), {:error, reason}) end)

        assert Repo.get!(Log, log.uuid).status == status, inspect(reason)
      end
    end
  end

  # The shapes above, as the real Swoosh SMTP adapter and gen_smtp report them.
  describe "against a server that goes wrong" do
    defp send_to(script) do
      config = FakeSmtp.start(script)

      capture_log(fn ->
        send(self(), {:result, SMTP.deliver(email_for(nil), config)})
      end)

      assert_received {:result, result}
      result
    end

    test "a connection dropped after the body may have delivered" do
      assert {:error, reason} = send_to(body: :drop)
      assert {:send, {:network_failure, _, {:error, :closed}}} = reason
      assert {:uncertain, _} = SendOutcome.classify(reason)
    end

    test "a multiline 250 after the body may have delivered" do
      assert {:error, reason} = send_to(body: "250-queued\r\n250 ok\r\n")
      assert {:send, {:permanent_failure, _, "250-" <> _}} = reason
      assert {:uncertain, sentence} = SendOutcome.classify(reason)
      assert sentence =~ "multiline success reply"
    end

    test "a 2xx that refuses a recipient sent nothing" do
      assert {:error, reason} = send_to(rcpt: "252 cannot verify\r\n")
      assert SendOutcome.classify(reason) == :retry
    end
  end

  defp queued_log do
    {:ok, log} =
      Log.create_log(%{
        message_id: "outcome-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "smtp",
        status: "queued"
      })

    log
  end

  defp email_for(log) do
    email =
      Email.new()
      |> Email.to("ann@example.com")
      |> Email.from("noreply@example.com")
      |> Email.subject("Hi")
      |> Email.text_body("text")

    if log, do: Email.header(email, "X-PhoenixKit-Log-Id", log.uuid), else: email
  end

  defp run_job(reason) do
    Application.put_env(:phoenix_kit_emails, :scripted_reason, reason)
    log = queued_log()

    job = %Oban.Job{
      attempt: 1,
      max_attempts: 5,
      args: %{"email" => Queue.serialize(email_for(log))}
    }

    capture_log(fn -> send(self(), {:result, SendJob.perform(job)}) end)
    assert_received {:result, result}
    {log, result}
  end
end
