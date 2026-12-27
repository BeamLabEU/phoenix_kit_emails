defmodule PhoenixKit.Modules.Emails.Web.SendErrorMessageTest do
  @moduledoc """
  The "send test email" button is a diagnostic screen: the flash has to say why
  the send failed, in a sentence — never as an Elixir term, and never carrying a
  credential.
  """

  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails.Web.Emails, as: EmailsLive
  alias PhoenixKit.Modules.Emails.Web.SendErrorMessage

  # An exception that happens to carry the fields of an SES error answer.
  defmodule CodedError do
    @moduledoc false
    defexception [:code, :message]
  end

  defmodule StubProvider do
    @moduledoc false
    def send_test_tracking_email(_recipient, _user_uuid) do
      case Process.get(:stub_send) do
        {:raise, exception} -> raise exception
        result -> result
      end
    end
  end

  # A term printed with `inspect/1`: a tuple, a map, a struct, a pid or an atom.
  @elixir_term ~r/\{:|%\{|%[A-Z][\w.]*\{|#PID<|(^|[\s(\[]):[a-z_]{3,}|Elixir\./

  @reasons [
    # send settings
    {:not_configured, "not configured"},
    {:deleted, "no longer exists"},
    {{:incomplete_credentials, ["host", "api_key"]}, "host, api_key"},
    {:unsupported_provider, "not supported"},
    {{:unsupported_provider, "carrier_pigeon"}, "not supported"},
    {:swoosh_api_client_disabled, "HTTP client"},
    {{:invalid_smtp_port, "abc"}, "port"},
    {{:invalid_security, "rot13"}, "encryption"},
    {{:invalid_verify_cert, "perhaps"}, "certificate verification"},
    {{:invalid_auth, "perhaps"}, "authentication"},
    {{:invalid_timeout, -1}, "timeout"},
    {:invalid_ca_cert, "CA certificate"},
    {:no_ca_store, "CA certificates"},
    {{:smtp_endpoint_refused, :blocked_port}, "ports 25, 465, 587"},
    {{:smtp_endpoint_refused, :blocked_host}, "public address"},
    {{:smtp_endpoint_refused, :something_new}, "not allowed"},
    {{:blocked, :blocklist}, "blocklist"},
    {{:blocked, :something_new}, "blocked"},
    # timeouts and the network
    {{:delivery_exception, :timeout}, "may still have been sent"},
    {:timeout, "did not answer in time"},
    {%Mint.TransportError{reason: :timeout}, "did not answer in time"},
    {%Mint.TransportError{reason: :nxdomain}, "Could not connect"},
    {:econnrefused, "Could not connect"},
    {{:retries_exceeded, {:network_failure, "smtp.test", {:error, :timeout}}},
     "did not answer in time"},
    {{:retries_exceeded, {:network_failure, "smtp.test", {:error, :econnrefused}}},
     "Could not connect"},
    # refusals
    {%{code: "MessageRejected", message: "Email address is not verified."},
     "Email address is not verified."},
    {%{code: "SignatureDoesNotMatch", message: "canonical string AKIAABCDEFGHIJKLMNOP"},
     "rejected the credentials"},
    {%{code: "", message: ""}, "refused"},
    {{401, %{"code" => "unauthorized", "message" => "Key not found"}}, "Key not found"},
    {{500, "<html>oops</html>"}, "HTTP 500"},
    {{:no_more_hosts, {:permanent_failure, "smtp.test", :auth_failed}},
     "rejected the credentials"},
    {{:send, {:permanent_failure, "smtp.test", "550 5.1.1 User unknown\r\n"}},
     "550 5.1.1 User unknown"},
    {{:retries_exceeded, {:temporary_failure, "smtp.test", "451 Try later\r\n"}},
     "451 Try later"},
    {{:retries_exceeded, {:temporary_failure, "smtp.test", :tls_failed}}, "TLS"},
    {{:retries_exceeded, {:missing_requirement, "smtp.test", :auth}}, "authentication"},
    {{:retries_exceeded, {:missing_requirement, "smtp.test", :tls}}, "TLS"},
    {{:send, {:unexpected_response, "smtp.test", ["220 hello"]}}, "unexpected"},
    # internal failures
    {{:delivery_exception, ArgumentError}, "may or may not have been sent"},
    {{:delivery_exception, :exit}, "may or may not have been sent"},
    {{:not_sent, DBConnection.ConnectionError}, "was not sent"},
    {%RuntimeError{message: "secret: hunter2"}, "internal error"},
    # unknown
    {:something_nobody_planned, "server log"},
    {{:weird, %{pid: :x}, ["a" | "b"]}, "server log"},
    {<<255, 254>>, "server log"}
  ]

  describe "message/1" do
    test "names the cause in a sentence for every known and unknown reason" do
      for {reason, expected} <- @reasons do
        message = SendErrorMessage.message(reason)

        assert message =~ expected, "#{inspect(reason)} gave: #{message}"
        refute message =~ @elixir_term, "#{inspect(reason)} leaked a term: #{message}"
        assert String.valid?(message)
      end
    end

    test "never shows a credential a provider echoed back" do
      for reason <- [
            %{code: "Throttling", message: "key AKIAABCDEFGHIJKLMNOP is throttled"},
            {400, %{"message" => "bad api-key: xkeysib-0123456789abcdef-zzz"}},
            {:send, {:permanent_failure, "h", "535 password=hunter2 refused"}}
          ] do
        message = SendErrorMessage.message(reason)

        refute message =~ "AKIAABCDEFGHIJKLMNOP"
        refute message =~ "xkeysib-0123456789"
        refute message =~ "hunter2"
      end
    end

    test "never quotes an exception, even one shaped like a provider answer" do
      message = SendErrorMessage.message(%CodedError{code: "x", message: "config: hunter2"})

      assert message =~ "internal error"
      refute message =~ "hunter2"
    end

    test "cuts an over-long provider reply short" do
      message = SendErrorMessage.message({500, %{"message" => String.duplicate("é", 5_000)}})

      assert String.length(message) < 500
      assert String.valid?(message)
    end

    test "is translated" do
      Gettext.with_locale(PhoenixKit.Modules.Emails.Gettext, "ru", fn ->
        assert SendErrorMessage.message(:not_configured) =~ "не настроен"
      end)

      Gettext.with_locale(PhoenixKit.Modules.Emails.Gettext, "et", fn ->
        refute SendErrorMessage.message(:not_configured) =~ "not configured"
      end)
    end
  end

  describe "the flash on the emails page" do
    setup do
      previous = Application.fetch_env(:phoenix_kit, :email_provider)
      Application.put_env(:phoenix_kit, :email_provider, StubProvider)

      on_exit(fn ->
        case previous do
          {:ok, provider} -> Application.put_env(:phoenix_kit, :email_provider, provider)
          :error -> Application.delete_env(:phoenix_kit, :email_provider)
        end
      end)
    end

    defp flash_after(stub) do
      Process.put(:stub_send, stub)

      socket = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, flash: %{}},
        private: %{live_temp: %{}}
      }

      {:noreply, socket} =
        EmailsLive.handle_info({:send_test_email, "to@example.com", nil}, socket)

      refute socket.assigns.test_email_sending
      socket.assigns.flash["error"]
    end

    test "shows the readable cause, not the term" do
      flash = flash_after({:error, {:incomplete_credentials, ["host"]}})

      assert flash =~ "Failed to send test email"
      assert flash =~ "host"
      refute flash =~ @elixir_term
    end

    test "does not quote a raised exception that has a code and a message" do
      flash = flash_after({:raise, %CodedError{code: "x", message: "config: hunter2"}})

      assert flash =~ "server log"
      refute flash =~ "hunter2"
    end

    test "does not show the text of an exception raised while sending" do
      flash = flash_after({:raise, ArgumentError.exception("config: [secret: \"hunter2\"]")})

      assert flash =~ "Error sending test email"
      assert flash =~ "server log"
      refute flash =~ "hunter2"
      refute flash =~ @elixir_term
    end
  end
end
