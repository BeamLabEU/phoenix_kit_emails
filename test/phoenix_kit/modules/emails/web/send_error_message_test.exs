defmodule PhoenixKit.Modules.Emails.Web.SendErrorMessageTest do
  @moduledoc """
  The "send test email" button is a diagnostic screen: the flash has to say why
  the send failed, in a sentence — never as an Elixir term, and never carrying a
  credential.
  """

  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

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
        {:no_clause, argument} -> only_ok(argument)
        result -> result
      end
    end

    # A real FunctionClauseError: its stacktrace holds the argument.
    defp only_ok(:ok), do: :ok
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
    {{:retries_exceeded, {:unexpected_response, "smtp.test", ["220 hello"]}}, "unexpected"},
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

    test "a connection lost while sending does not claim nothing was sent" do
      for reason <- [
            {:send, {:network_failure, "h", {:error, :closed}}},
            {:acceptance_unknown, 200, "{}"},
            %Finch.TransportError{reason: :closed},
            %Finch.Error{reason: :connection_closed}
          ] do
        assert SendErrorMessage.message(reason) =~ "may have been sent", inspect(reason)
      end

      assert SendErrorMessage.message(%Finch.TransportError{reason: :timeout}) =~
               "may still have been sent"

      connect = %Finch.TransportError{reason: :timeout, phase: :connect}
      refute SendErrorMessage.message(connect) =~ "sent"
    end

    test "an SMTP reply that cannot be taken at its word may have delivered" do
      for reason <- [
            # A multiline 250: gen_smtp calls it a permanent failure.
            {:send, {:permanent_failure, "h", "250-queued\r\n250 ok\r\n"}},
            {:send, {:unexpected_response, "h", ["220 hello"]}}
          ] do
        message = SendErrorMessage.message(reason)

        assert message =~ "may have been sent", inspect(reason)
        refute message =~ "refused", inspect(reason)
      end
    end

    test "the same replies before the session opened say nothing was sent" do
      for wrapper <- [:retries_exceeded, :no_more_hosts],
          failure <- [
            {:permanent_failure, "h", "250-hello\r\n250 ok\r\n"},
            {:unexpected_response, "h", ["220 hello"]}
          ] do
        message = SendErrorMessage.message({wrapper, failure})

        assert message =~ "unexpected response", inspect({wrapper, failure})
        assert message =~ "was not sent", inspect({wrapper, failure})
        refute message =~ "may have been sent"
      end
    end

    test "names a certificate problem, not the address and port" do
      alert = {:tls_alert, {:unknown_ca, ~c"unknown ca"}}

      for reason <- [
            {:retries_exceeded, {:network_failure, "h", {:error, alert}}},
            %Mint.TransportError{reason: alert},
            %Finch.TransportError{reason: alert, phase: :connect}
          ] do
        assert SendErrorMessage.message(reason) =~ "certificate", inspect(reason)
      end
    end

    test "quotes what each HTTP adapter puts its error text under" do
      for {reason, expected} <- [
            {{400, %{code: "BadRequestException", message: "Missing subject"}},
             "Missing subject"},
            {{422, %{"ErrorCode" => 300, "Message" => "Invalid From"}}, "Invalid From"},
            {{400, %{"errors" => [%{"message" => "Bad to"}, %{"message" => "Bad from"}]}},
             "Bad to; Bad from"},
            {{403, %{code: "InvalidSignatureException", message: "canonical"}},
             "rejected the credentials"}
          ] do
        assert SendErrorMessage.message(reason) =~ expected, inspect(reason)
      end
    end

    test "names the common reasons that used to be unknown" do
      for {reason, expected} <- [
            {{:smtp_rfc5322_parse, ~c"syntax error"}, "address is not valid"},
            {{:smtp_rfc5322_scan, ~c"illegal"}, "address is not valid"},
            {{:invalid_address, "a\r\n@b.test"}, "address is not valid"},
            {:from_not_set, "sender address"},
            {:etimedout, "did not answer in time"},
            {:connect_timeout, "did not answer in time"},
            {:checkout_timeout, "did not answer in time"},
            {%Finch.Error{reason: :request_timeout}, "may still have been sent"},
            {%Finch.Error{reason: :could_not_connect}, "Could not connect"}
          ] do
        assert SendErrorMessage.message(reason) =~ expected, inspect(reason)
      end
    end

    test "masks the other ways a credential is written" do
      for text <- [
            ~s(secret_key=zz9SECRET),
            ~s("secret_access_key": "zz9SECRET"),
            ~s(pwd=zz9SECRET),
            ~s(pass: zz9SECRET),
            ~s(Signature=zz9SECRET),
            ~s(Authorization: Bearer zz9SECRET),
            ~s(smtp://user:zz9SECRET@mail.test),
            ~s(password="two words zz9SECRET"),
            ~s(key SG.abcdefgh.zz9SECRET rejected)
          ] do
        refute SendErrorMessage.message({500, %{"message" => text}}) =~ "zz9SECRET", text
        refute SendErrorMessage.log_reason({:x, text}) =~ "zz9SECRET", text
      end
    end

    test "masks a key named apart from its value, and a Basic header" do
      for text <- [
            ~s({"api-key", "zz9SECRET"}),
            ~s([{"x-api-key", "zz9SECRET"}]),
            ~s({"client_secret", "zz9SECRET"}),
            ~s({"Authorization", "Basic zz9SECRET"}),
            ~s({"proxy-authorization", "zz9SECRET"}),
            ~s(Authorization: Basic zz9SECRET),
            ~s(%{"authorization" => "Basic zz9SECRET"}),
            ~s(password: ~c"zz9SECRET"),
            ~s(secret: ~c"two words zz9SECRET"),
            ~s({:api_key, "zz9SECRET"}),
            ~s([{:smtp_password, "two words zz9SECRET"}]),
            ~s({:"x-api-key", "zz9SECRET"}),
            ~s({:password, ~c"zz9SECRET"}),
            ~s({"Cookie", "session=zz9SECRET"}),
            ~s({"set-cookie", "sid=zz9SECRET; Path=/"}),
            ~s(%{"cookie" => "sid=zz9SECRET"}),
            ~s(Authorization: Digest username="ann", nonce="n1", response="zz9SECRET"),
            ~s(Authorization: Digest username=ann, response=zz9SECRET, qop=auth)
          ] do
        refute SendErrorMessage.mask(text) =~ "zz9SECRET", text
        refute SendErrorMessage.message({500, %{"message" => text}}) =~ "zz9SECRET", text
      end

      for term <- [
            {"Authorization", "Basic zz9SECRET"},
            [{"Authorization", "Basic zz9SECRET"}],
            %{headers: [{"authorization", "Basic zz9SECRET"}]},
            %{"Proxy-Authorization" => "Basic zz9SECRET"},
            [password: ~c"zz9SECRET"],
            [cookie: "session=zz9SECRET"],
            {:error, {"Cookie", "session=zz9SECRET"}}
          ] do
        refute SendErrorMessage.log_reason(term) =~ "zz9SECRET", inspect(term)
      end
    end

    test "leaves the words around a credential's name readable" do
      for text <- [
            "Basic authentication failed",
            "Authorization: denied for this sender",
            "the api key is missing",
            "invalid API key",
            "the api key\nis missing",
            ~s(missing fields: ["api_key", "secret_key"])
          ] do
        assert SendErrorMessage.mask(text) == text
      end
    end

    test "keeps the readable part of a reply that is not UTF-8, on one line" do
      reply = <<"550 no  such\r\n user ", 0xE9, "\r\n">>
      message = SendErrorMessage.message({:send, {:permanent_failure, "h", reply}})

      assert message =~ "550 no such user ?"
      assert String.valid?(message)
    end

    test "log_reason/1 keeps the cause and never an exception's text" do
      assert SendErrorMessage.log_reason({:send, :nxdomain}) =~ "nxdomain"

      logged = SendErrorMessage.log_reason({:x, [ArgumentError.exception("zz9SECRET")]})

      assert logged =~ "ArgumentError"
      refute logged =~ "zz9SECRET"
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

      Gettext.with_locale(PhoenixKit.Modules.Emails.Gettext, "uk", fn ->
        assert SendErrorMessage.message(:not_configured) =~ "не налаштовано"
      end)
    end
  end

  describe "text from outside, as it is stored or logged" do
    # The bytes a text is cut to before any pattern runs over it.
    @window 10_000
    @omitted "The provider's reply is too long and was left out."

    defp straddling(text, visible),
      do: "x" <> String.duplicate(" ", @window - visible - 1) <> text

    test "carries no NUL, which Postgres takes in neither text nor jsonb" do
      for text <- ["550 no\0 such box", <<"caf", 0xE9, 0, " x">>] do
        refute SendErrorMessage.mask(text) =~ <<0>>
        refute SendErrorMessage.message({500, %{"message" => text}}) =~ <<0>>
      end
    end

    test "a changeset is logged as its fields and checks, never a value" do
      changeset =
        {%{}, %{to: :string, subject: :string}}
        |> Ecto.Changeset.cast(%{to: "zz9@example.com", subject: "zz9 subject"}, [:to, :subject])
        |> Ecto.Changeset.validate_length(:subject, max: 1)
        |> Ecto.Changeset.add_error(:to, "zz9 is taken", value: "zz9")

      logged = SendErrorMessage.log_reason(changeset)

      assert logged =~ "to"
      assert logged =~ "subject"
      assert logged =~ "length"
      refute logged =~ "zz9"
    end

    test "knows a key's name written over a line break" do
      for text <- [
            "api\nkey=zz9SECRET",
            "access\r\n  key: zz9SECRET",
            "secret\naccess\nkey=zz9SECRET"
          ] do
        refute SendErrorMessage.mask(text) =~ "zz9SECRET", text
        refute SendErrorMessage.message({500, %{"message" => text}}) =~ "zz9SECRET", text
        refute SendErrorMessage.log_reason({:x, text}) =~ "zz9SECRET", text
      end
    end

    test "a very long word before an @ does not stall the masking" do
      text = String.duplicate("a", 60_000) <> "@x"

      {microseconds, _} =
        :timer.tc(fn ->
          SendErrorMessage.mask(text)
          SendErrorMessage.log_reason({:x, text})
        end)

      assert microseconds < 5_000_000
    end

    test "a cut through a credential leaves no piece of it" do
      for {text, visible, piece} <- [
            {"AKIA0123456789ABCDEF", 8, "AKIA"},
            {"https://user:zz9SECRET@relay.test", 16, "zz9"},
            {~s(password="two words zz9SECRET"), 17, "two"},
            {~s({"api-key", "two words zz9SECRET"}), 20, "two"}
          ] do
        masked = SendErrorMessage.mask(straddling(text, visible))

        assert byte_size(masked) <= @window + byte_size("…")
        refute masked =~ piece, text
      end
    end

    # `password=…` and `Bearer …` are masked even cut short, so they would prove
    # nothing here. Half of a password in a URL, or of a bare key id, is not.
    test "the word the limit falls in goes whole, wherever in it the limit is" do
      for secret <- ["smtp://user:zz9SECRETpassword@relay.test", "AKIA0123456789ABCDEF"],
          # The second has fewer characters than bytes: the limit is of bytes.
          start <- ["x", String.duplicate("щ ", 2_000)],
          visible <- 1..(byte_size(secret) - 1) do
        before = start <> String.duplicate(" ", @window - visible - byte_size(start))

        assert SendErrorMessage.mask(before <> secret) == before <> "…",
               "#{visible} bytes of #{secret}"
      end
    end

    test "a reply that is one long word is left out in a sentence, the HTTP code kept" do
      reply = ~s({"error":"boom","data":") <> String.duplicate("a", 20_000) <> ~s("})

      assert SendErrorMessage.mask(reply) == @omitted

      message = SendErrorMessage.message({500, %{"message" => reply}})
      assert message =~ "HTTP 500"
      assert message =~ @omitted

      line = SendErrorMessage.log_reason({500, reply})
      assert line =~ "500"
      assert line =~ "too long, left out"
      refute line =~ "aaaa"
    end

    test "says that a reply was left out in the reader's language" do
      reply = {500, %{"message" => String.duplicate("a", 20_000)}}

      for {locale, sentence} <- [
            {"en", @omitted},
            {"et", "liiga pikk"},
            {"ru", "слишком длинный"},
            {"uk", "задовга"}
          ] do
        Gettext.with_locale(PhoenixKit.Modules.Emails.Gettext, locale, fn ->
          assert SendErrorMessage.message(reply) =~ sentence
        end)
      end
    end

    # `mask/1` is what the log row keeps, and the row's sentences are English
    # whoever sent the message.
    test "keeps the sentence about a left out reply in English in the log row" do
      Gettext.with_locale(PhoenixKit.Modules.Emails.Gettext, "ru", fn ->
        assert SendErrorMessage.mask(String.duplicate("a", 20_000)) == @omitted
      end)
    end

    test "masks a Cookie header written without quotes" do
      for text <- [
            "Cookie: session=zz9SECRET",
            "cookie:session=zz9SECRET",
            "Set-Cookie: sid=zz9SECRET; Path=/; HttpOnly",
            "request had Cookie: theme=dark; session=zz9SECRET and failed"
          ] do
        refute SendErrorMessage.mask(text) =~ "zz9SECRET", text
        refute SendErrorMessage.message({500, %{"message" => text}}) =~ "zz9SECRET", text
      end

      for text <- ["cookie policy: accepted", "Cookie: not accepted by the server"] do
        assert SendErrorMessage.mask(text) == text
      end
    end

    test "a reason that holds the message names the struct only" do
      email =
        Swoosh.Email.new(
          to: "zz9@example.com",
          subject: "zz9 subject",
          text_body: "Sign in: https://app.example.com/users/log-in/zz9SIGNIN"
        )

      for reason <- [{:badmatch, email}, {:error, {:x, email}}, %{email: email}, [email]] do
        line = SendErrorMessage.log_reason(reason)

        assert line =~ "Swoosh.Email", inspect(line)
        refute line =~ "zz9", inspect(line)
      end
    end

    test "counts bytes, not graphemes, and cuts between characters" do
      one_grapheme = "e" <> String.duplicate("\u0301", 300_000)

      assert SendErrorMessage.mask(one_grapheme) == @omitted
      assert SendErrorMessage.message({500, %{"message" => one_grapheme}}) =~ @omitted
      assert SendErrorMessage.mask("x " <> String.duplicate("щ", 20_000)) == "x …"
    end

    test "a quoted credential that never closes is masked to the end" do
      for text <- [~s(password="two words zz9SECRET), ~s({"api-key", "zz9SECRET)] do
        refute SendErrorMessage.mask(text) =~ "zz9SECRET", text
      end
    end
  end

  describe "an outcome nobody knows" do
    test "an answer that could not be read says so, and that the message may be out" do
      for reason <- [
            {:acceptance_unknown, 200, "garbled"},
            %Finch.HTTPError{reason: :invalid_status_line, module: Mint.HTTP1}
          ] do
        message = SendErrorMessage.message(reason)

        assert message =~ "could not be read", inspect(reason)
        assert message =~ "may have been sent", inspect(reason)
      end
    end

    test "a request that could not be built was not sent, and the key is not quoted" do
      for reason <- [
            {:invalid_header_value, "api-key", "zz9KEY\n"},
            {:invalid_header_name, "zz9KEY\n"},
            {:invalid_request_target, "/zz9KEY\n"},
            {:invalid_request_method, "zz9KEY\n"}
          ] do
        error = %Finch.HTTPError{reason: reason, module: Mint.HTTP1}
        message = SendErrorMessage.message(error)

        assert message =~ "was not sent", inspect(reason)
        assert message =~ "invisible characters", inspect(reason)
        refute message =~ "zz9KEY"
        refute SendErrorMessage.log_reason(error) =~ "zz9KEY"
      end
    end

    test "a timeout during the SMTP send is not called a broken connection" do
      message =
        SendErrorMessage.message({:send, {:network_failure, "smtp.test", {:error, :timeout}}})

      assert message =~ "did not answer in time"
      assert message =~ "may still have been sent"
    end
  end

  # Req wraps the same reasons (the Swoosh client of a new Phoenix app's
  # production config), Finch before 0.22 hands Mint's struct through.
  describe "an HTTP error, whichever client wrapped it" do
    defp http_errors(reason, protocol) do
      module = if protocol == :http2, do: Mint.HTTP2, else: Mint.HTTP1

      [
        %Req.HTTPError{protocol: protocol, reason: reason},
        %Finch.HTTPError{module: module, reason: reason},
        %Mint.HTTPError{module: module, reason: reason}
      ]
    end

    defp assert_said(reason, protocol, expected) do
      for error <- http_errors(reason, protocol) do
        message = SendErrorMessage.message(error)

        assert message =~ expected, "#{inspect(error)} gave: #{message}"
        refute message =~ "zz9KEY"
        refute SendErrorMessage.log_reason(error) =~ "zz9KEY"
      end
    end

    test "a refused header was not sent, and the key is not quoted" do
      for protocol <- [:http1, :http2],
          reason <- [
            {:invalid_header_value, "api-key", "zz9KEY\n"},
            {:invalid_header_name, "zz9KEY\n"},
            {:invalid_request_target, "/zz9KEY\n"}
          ] do
        assert_said(reason, protocol, "invisible characters")
      end
    end

    test "a response that cannot be parsed may have been sent" do
      assert_said(:invalid_status_line, :http1, "could not be read")
      # Mint applies the header limit to the response in both protocols, so the
      # server may have the request.
      assert_said({:max_header_list_size_exceeded, 9, 1}, :http1, "could not be read")
      assert_said({:max_header_list_size_exceeded, 9, 1}, :http2, "could not be read")
      # "Not taken" is HTTP/2's answer only.
      assert_said(:unprocessed, :http1, "could not be read")
      assert_said({:protocol_error, "zz9KEY"}, :http2, "could not be read")
    end

    test "a request HTTP/2 did not take was not sent" do
      for reason <- [:closed_for_writing, :too_many_concurrent_requests, :unprocessed] do
        assert_said(reason, :http2, "was not sent")
      end
    end

    test "a server that closed on the request may have the message" do
      assert_said({:server_closed_request, :cancel}, :http2, "broke off")
      assert_said({:server_closed_connection, :internal_error, "zz9KEY"}, :http2, "broke off")
    end

    test "a network reason reads as one, as Finch.Error gives it" do
      assert_said(:could_not_connect, :http2, "Could not connect")
      assert_said(:connection_closed, :http2, "may have been sent")
      assert_said(:request_timeout, :http2, "may still have been sent")
    end

    test "a proxy that did not open the tunnel got nothing through" do
      for reason <- [{:proxy, {:unexpected_status, 407}}, {:proxy, :tunnel_timeout}] do
        assert_said(reason, :http1, "Could not connect")
      end
    end

    test "Req's transport error says what Finch's does" do
      assert SendErrorMessage.message(%Req.TransportError{reason: :econnrefused}) =~
               "Could not connect"

      assert SendErrorMessage.message(%Req.TransportError{reason: :closed}) =~
               "may have been sent"
    end
  end

  describe "credentials" do
    @ses_codes ~w(
      SignatureDoesNotMatch InvalidClientTokenId IncompleteSignature
      MissingAuthenticationToken UnrecognizedClientException InvalidSignatureException
    )

    test "an SES signature or token error shows the code only" do
      for code <- @ses_codes,
          reason <- [
            %{code: code, message: "quoted request zz9SECRET"},
            {403, %{code: code, message: "quoted request zz9SECRET"}}
          ] do
        message = SendErrorMessage.message(reason)

        assert message =~ "rejected the credentials (#{code})"
        refute message =~ "zz9SECRET", code
      end
    end

    test "a value under a secret-named key is masked in the log line" do
      # Values the text patterns cannot see: only the key says they are secret.
      line =
        SendErrorMessage.log_reason(
          {:weird, %{:password => ["zz9one"], "api_key" => {:plain, "zz9two"}}}
        )

      assert line =~ "***"
      refute line =~ "zz9"
    end

    test "a log line that cannot be built does not raise, and does not quote why" do
      for describe <- [
            fn _ -> raise "zz9SECRET" end,
            fn _ -> exit("zz9SECRET") end,
            fn _ -> throw("zz9SECRET") end
          ] do
        line = SendErrorMessage.log_line(:boom, describe)

        assert line =~ "could not be described"
        refute line =~ "zz9SECRET"
      end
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

    test "writes the cause into the log line itself" do
      log =
        capture_log(fn ->
          flash_after({:error, {:weird_cause, "zz9"}})
          flash_after({:raise, ArgumentError.exception("zz9SECRET")})
        end)

      assert log =~ "Failed to send test email: {:weird_cause"
      assert log =~ "Exception while sending test email: ArgumentError at "
      refute log =~ "zz9SECRET"
    end

    test "keeps the arguments of a failed function clause out of the log" do
      log =
        capture_log(fn ->
          flash = flash_after({:no_clause, [secret: "zz9SECRET"]})
          refute flash =~ "zz9SECRET"
        end)

      assert log =~ "Exception while sending test email: FunctionClauseError at "
      refute log =~ "zz9SECRET"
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
