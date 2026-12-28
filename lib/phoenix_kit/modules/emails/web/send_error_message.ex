defmodule PhoenixKit.Modules.Emails.Web.SendErrorMessage do
  @moduledoc """
  Turns the reason of a failed send into a sentence for an administrator.

  The reason is whatever `PhoenixKit.Mailer.deliver_email/2` or the mail
  adapter answered. `message/1` never prints it with `inspect/1`: an adapter
  error may quote the connection's configuration, credentials included. Only
  text the provider itself wrote (an SMTP reply, an API error message) is
  quoted, cut short. `log_reason/1` is the same reason for the server log.

  Both mask the usual ways a credential is written. That is a safety net, not a
  guarantee: a secret in an unforeseen shape passes through.
  """

  use Gettext, backend: PhoenixKit.Modules.Emails.Gettext

  alias PhoenixKit.Mailer
  alias PhoenixKit.Mailer.SmtpEndpointPolicy

  @max_reply 300

  # How much of a text the patterns are run over, in bytes: a reply can be a
  # whole page, and one grapheme of it can be of any length.
  @max_text 10_000

  # SES error codes whose message can quote the signed request, access key
  # included. The code alone says what is wrong.
  @ses_credential_codes ~w(
    SignatureDoesNotMatch InvalidClientTokenId IncompleteSignature
    MissingAuthenticationToken UnrecognizedClientException InvalidSignatureException
  )

  # Reasons that mean the request never left.
  @unreachable ~w(
    nxdomain econnrefused ehostunreach enetunreach could_not_connect connection_dead
    connection_not_ready pool_not_available
  )a
  @not_reached_in_time ~w(etimedout connect_timeout checkout_timeout)a

  # Reasons after which the other side may already have the message.
  @no_answer ~w(timeout request_timeout)a
  @dropped ~w(closed econnreset connection_closed disconnected connection_process_went_down read_only)a

  @network_reasons @unreachable ++ @not_reached_in_time ++ @no_answer ++ @dropped

  # Named as atoms and never as `%Module{}` patterns: core allows a Finch older
  # than these structs (`TransportError` and `HTTPError` came in 0.22, `phase`
  # in 0.25), and a pattern on a missing struct does not compile.
  @transport_errors [Mint.TransportError, Finch.TransportError, Req.TransportError]
  @http_errors [Mint.HTTPError, Finch.HTTPError, Req.HTTPError]

  # HTTP/2 answers that the request was not taken.
  @not_taken ~w(closed_for_writing too_many_concurrent_requests unprocessed)a

  @doc "A translated sentence naming why the send failed."
  @spec message(term()) :: String.t()
  # Send settings
  def message(:not_configured),
    do: gettext("The send integration is not configured. Check the email sending settings.")

  def message(:deleted),
    do: gettext("The send integration connection no longer exists. Choose another one.")

  def message({:incomplete_credentials, fields}) do
    if is_list(fields) and Enum.all?(fields, &is_binary/1) do
      gettext("The send integration is missing required field(s): %{fields}",
        fields: Enum.join(fields, ", ")
      )
    else
      message(:not_configured)
    end
  end

  def message(:unsupported_provider), do: unsupported_provider()
  def message({:unsupported_provider, _provider}), do: unsupported_provider()

  def message(:swoosh_api_client_disabled),
    do:
      gettext(
        "Swoosh has no HTTP client: your config turns the Swoosh API client off (phx.new does this in config/dev.exs). Set it to Swoosh.ApiClient.Finch and restart."
      )

  def message({:invalid_smtp_port, _}), do: invalid_setting(gettext("port"))
  def message({:invalid_security, _}), do: invalid_setting(gettext("encryption"))

  def message({:invalid_verify_cert, _}),
    do: invalid_setting(gettext("certificate verification"))

  def message({:invalid_auth, _}), do: invalid_setting(gettext("authentication"))
  def message({:invalid_timeout, _}), do: invalid_setting(gettext("timeout"))
  def message(:invalid_ca_cert), do: invalid_setting(gettext("CA certificate"))

  def message(:no_ca_store),
    do:
      gettext(
        "The server has no system CA certificates, so the mail server cannot be verified. Install them (for example the ca-certificates package)."
      )

  def message({:smtp_endpoint_refused, reason}) when reason in [:blocked_port, :blocked_host],
    do: SmtpEndpointPolicy.message(reason)

  def message({:smtp_endpoint_refused, _}),
    do: gettext("This SMTP server is not allowed for this connection.")

  def message({:blocked, :blocklist}), do: gettext("The recipient is on the blocklist.")
  def message({:blocked, _}), do: gettext("Sending to this recipient is blocked.")

  # Failures inside the application
  def message({:delivery_exception, :timeout}), do: no_answer()

  def message({:delivery_exception, _}),
    do:
      gettext(
        "The mail adapter failed. The message may or may not have been sent. Details are in the server log."
      )

  def message({:not_sent, _}),
    do:
      gettext(
        "An internal error occurred and the message was not sent. Details are in the server log."
      )

  # Structs come before the provider answers: an exception may carry `code` and
  # `message` too, and its text is never quoted.
  def message(%module{reason: reason} = error) when module in @transport_errors,
    do: transport(reason, Map.get(error, :phase))

  def message(%Finch.Error{reason: reason}) when reason in @network_reasons,
    do: transport(reason, nil)

  def message(%module{reason: reason} = error) when module in @http_errors,
    do: http(reason, http2?(error))

  def message(%{__exception__: true}),
    do: gettext("An internal error occurred. Details are in the server log.")

  # Addresses
  def message({kind, _}) when kind in [:smtp_rfc5322_parse, :smtp_rfc5322_scan],
    do: bad_address()

  def message({:invalid_address, _}), do: bad_address()

  def message(:from_not_set),
    do: gettext("No sender address is set. Check the sender settings.")

  # Network
  def message({:acceptance_unknown, _status, _body}), do: unreadable()
  def message(reason) when reason in @network_reasons, do: transport(reason, nil)

  # Amazon SES
  def message({_status, %{code: code, message: _}}) when code in @ses_credential_codes,
    do: rejected_credentials(code)

  def message({status, %{code: code, message: text}}) when is_integer(status),
    do: refused(join(code || "HTTP #{status}", text))

  def message(%{code: code, message: _}) when code in @ses_credential_codes,
    do: rejected_credentials(code)

  def message(%{code: code, message: text}), do: refused(join(code, text))

  # HTTP API providers
  def message({status, body}) when is_integer(status),
    do: refused(join("HTTP #{status}", body_text(body)))

  # SMTP, as `gen_smtp` reports it. With `:send` the session was already open,
  # so a lost connection does not say the server has not taken the message.
  def message({:send, {:network_failure, _host, {:error, :timeout}}}), do: no_answer()
  def message({:send, {:network_failure, _host, _}}), do: broke_off()

  # A multiline 250 is a success `gen_smtp` cannot parse, not a refusal, and an
  # unparsed reply leaves the message's fate just as open.
  def message({:send, {:permanent_failure, _host, "250-" <> _}}), do: unreadable()
  def message({:send, {:unexpected_response, _host, _}}), do: unreadable()

  def message({type, failure}) when type in [:retries_exceeded, :no_more_hosts, :send],
    do: smtp(failure)

  def message(_),
    do: gettext("Unknown error. Details are in the server log.")

  # Req names the protocol, Finch and Mint the module that speaks it.
  defp http2?(error),
    do: Map.get(error, :protocol) == :http2 or Map.get(error, :module) == Mint.HTTP2

  # Mint refused to build the request, so nothing left. The value it names can
  # be the API key itself, so it is never quoted.
  defp http({:invalid_header_value, _, _}, _), do: bad_request()

  defp http({kind, _}, _)
       when kind in [:invalid_header_name, :invalid_request_target, :invalid_request_method],
       do: bad_request()

  # The proxy did not open the tunnel, so the request never left.
  defp http({:proxy, _}, _), do: cannot_connect()

  defp http(reason, true) when reason in @not_taken, do: message({:not_sent, reason})
  defp http({:server_closed_request, _}, true), do: broke_off()
  defp http({:server_closed_connection, _, _}, true), do: broke_off()

  # What `Finch.Error` says, when Req wrapped it.
  defp http(reason, _) when reason in @network_reasons, do: transport(reason, nil)

  # The request had left; what came back is not valid HTTP. Headers over the
  # size limit land here too: HTTP/2 applies it to the response as well.
  defp http(_, _), do: unreadable()

  defp smtp({:permanent_failure, _host, :auth_failed}), do: rejected_credentials(nil)

  defp smtp({kind, _host, :tls_failed}) when kind in [:temporary_failure, :permanent_failure],
    do: gettext("The TLS connection to the mail server failed.")

  # `smtp/1` sees these two only under `:retries_exceeded` and `:no_more_hosts`
  # (the `:send` ones are matched above): the banner, EHLO or AUTH, so nothing
  # was handed over.
  defp smtp({:permanent_failure, _host, "250-" <> _}), do: unexpected_before_send()

  defp smtp({kind, _host, reply}) when kind in [:temporary_failure, :permanent_failure],
    do: refused(clean(reply))

  defp smtp({:missing_requirement, _host, :auth}),
    do: gettext("The mail server does not offer the required authentication.")

  defp smtp({:missing_requirement, _host, :tls}),
    do: gettext("The mail server does not offer the required TLS.")

  defp smtp({:network_failure, _host, {:error, reason}}), do: transport(reason, :connect)

  defp smtp({:unexpected_response, _host, _}), do: unexpected_before_send()

  defp smtp(_), do: message(:unknown)

  defp transport({:tls_alert, _}, _phase),
    do: gettext("The TLS connection failed. Check the mail server's certificate.")

  # `:connect` — the connection never opened, so nothing was sent.
  defp transport(reason, :connect) when reason in [:timeout | @not_reached_in_time],
    do: timed_out()

  defp transport(_, :connect), do: cannot_connect()
  defp transport(reason, _) when reason in @no_answer, do: no_answer()
  defp transport(reason, _) when reason in @dropped, do: broke_off()
  defp transport(reason, _) when reason in @not_reached_in_time, do: timed_out()
  defp transport(_, _), do: cannot_connect()

  defp no_answer,
    do:
      gettext(
        "The mail server did not answer in time. The message may still have been sent; check before trying again."
      )

  defp broke_off,
    do:
      gettext(
        "The connection broke off before the mail server confirmed. The message may have been sent; check before trying again."
      )

  defp unreadable,
    do:
      gettext(
        "The mail server's answer could not be read. The message may have been sent; check before trying again."
      )

  defp bad_request,
    do:
      gettext(
        "The message was not sent: the request could not be built. Check the API key and the server address for extra spaces or invisible characters."
      )

  defp unexpected_before_send,
    do:
      gettext(
        "The mail server sent an unexpected response before taking the message. It was not sent."
      )

  defp bad_address, do: gettext("The sender or recipient address is not valid.")

  defp timed_out, do: gettext("The mail server did not answer in time.")

  defp cannot_connect,
    do: gettext("Could not connect to the mail server. Check its address and port.")

  defp unsupported_provider,
    do: gettext("The provider of this send integration is not supported.")

  defp invalid_setting(setting),
    do: gettext("The SMTP connection has an invalid setting: %{setting}.", setting: setting)

  defp rejected_credentials(nil),
    do: gettext("The mail provider rejected the credentials.")

  defp rejected_credentials(code),
    do: gettext("The mail provider rejected the credentials (%{code}).", code: code)

  defp refused(""), do: gettext("The mail provider refused the message.")

  defp refused(reply),
    do: gettext("The mail provider refused the message: %{reply}", reply: reply)

  # Brevo and Mailgun say "message", Postmark "Message", SendGrid "errors".
  defp body_text(%{"message" => text}), do: text
  defp body_text(%{"Message" => text}), do: text

  defp body_text(%{"errors" => errors}) when is_list(errors) do
    errors
    |> Enum.flat_map(fn
      %{"message" => text} when is_binary(text) -> [text]
      _ -> []
    end)
    |> Enum.join("; ")
  end

  defp body_text(_), do: nil

  defp join(prefix, text) do
    [clean(prefix), clean(text)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" – ")
  end

  # The provider's own words: valid text, one line, no credentials, short.
  defp clean(text) when is_binary(text) do
    text
    |> readable(too_long())
    |> one_line()
    |> redact()
    |> String.trim()
    |> truncate()
  end

  defp clean(_), do: ""

  defp one_line(text), do: String.replace(text, ~r/\s+/u, " ")

  # Every text is brought to this before a pattern runs over it: valid UTF-8
  # with no NUL, and not so long that masking it takes seconds.
  defp readable(text, omitted), do: text |> valid() |> bounded(omitted)

  # A long text ends at the last whole word within the limit. The word the limit
  # falls in goes whole: no pattern knows half of a password in a URL, or half of
  # a key's id. `omitted` stands for a text that is one such word, as compressed
  # JSON is.
  defp bounded(text, _omitted) when byte_size(text) <= @max_text, do: text

  defp bounded(text, omitted) do
    kept = Regex.replace(~r/(?<!\S)\S++\z/u, cut_bytes(text, @max_text), "")

    if String.trim(kept) == "", do: omitted, else: kept <> "…"
  end

  # The first `size` bytes, less what is left of a character cut in two.
  defp cut_bytes(text, size) do
    part = binary_part(text, 0, size)
    if String.valid?(part), do: part, else: cut_bytes(text, size - 1)
  end

  # For a page, which shows it at once. A log row keeps the English sentence, as
  # it does its other ones, whoever sent the message.
  defp too_long, do: gettext("The provider's reply is too long and was left out.")

  # A reply in another encoding keeps its ASCII part, which holds the SMTP code.
  # A NUL is valid UTF-8, but Postgres refuses it in `text` and `jsonb`: the
  # write that closes the log row would raise.
  defp valid(text) do
    if String.valid?(text) do
      String.replace(text, <<0>>, "?")
    else
      for <<byte <- text>>, into: "", do: if(byte in 1..127, do: <<byte>>, else: "?")
    end
  end

  # Between the words of a key's name, a line break included.
  @gap ~S/(?:[-_]|\s+)?/

  @secret_keys "password|passwd|(?<![a-z])pass|(?<![a-z])pwd|secret(?:#{@gap}(?:access#{@gap})?key)?|" <>
                 "api#{@gap}key|access#{@gap}key|token|signature"

  # A header whose value is a secret, though its name is not a key's.
  @secret_names @secret_keys <> "|authorization|cookie"

  # A string or a charlist as `inspect` writes it. One that never closes (cut
  # short, say) runs to the end of the text.
  @quoted ~S/(?:~[a-z])?(?:"(?:[^"\\]++|\\.)*+(?:"|\\?\z)|'(?:[^'\\]++|\\.)*+(?:'|\\?\z))/

  defp redact(text) do
    text
    |> String.replace(~r/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/, "***")
    |> String.replace(~r/\b(?:xkeysib|xsmtpsib)-[\w-]+|\bSG\.[\w-]+\.[\w-]+/, "***")
    |> String.replace(~r/\bBearer\s+[\w.~+\/=-]+/i, "Bearer ***")
    |> String.replace(~r/:\/\/[^\/\s:@"']*:[^\/\s"']*@/, "://***@")
    # A pair, such as a header or a keyword entry: `{"api-key", "…"}`,
    # `{:password, ~c"…"}`.
    |> mask_after(
      ~s/\\{\\s*(?:(?:~c)?["'][\\w-]*(?:#{@secret_names})["']|:"?[\\w-]*(?:#{@secret_names})"?)\\s*,\\s*/,
      @quoted
    )
    |> mask_after(~S/(?:authorization|cookie)["']?\s*(?:=>|[:=])\s*/, @quoted)
    # A header as a request writes it. A value needs its `name=`, so
    # "Cookie: not accepted" is a sentence.
    |> mask_after(
      ~S/cookie\s*:\s*/,
      ~S/[^\s=;,"'{}]+=[^\s;,"']*+(?:;\s*[^\s=;,"'{}]+(?:=[^\s;,"']*+)?)*/
    )
    # A Digest header is a list of parameters, the response among them.
    |> mask_after(
      ~S/authorization["']?\s*(?:=>|[:=])\s*digest\s+/,
      ~S/(?:[\w-]+\s*=\s*(?:"(?:[^"\\]|\\.)*+"|[^\s,"]+)(?:\s*,\s*)?)+/
    )
    # Only with a scheme: "Authorization: denied" is a sentence.
    |> mask_after(
      ~S/authorization["']?\s*(?:=>|[:=])\s*(?:basic|token|apikey)\s+/,
      ~S{[\w.~+/=-]+}
    )
    |> mask_after(
      ~s/(?:#{@secret_keys})["']?\\s*(?:=>|[:=])\\s*/,
      ~s/(?:#{@quoted}|[^\\s"',;&\\]\\)}]+)/
    )
  end

  defp mask_after(text, name, value),
    do: String.replace(text, Regex.compile!("(#{name})#{value}", "i"), "\\1***")

  defp truncate(text) do
    if String.length(text) > @max_reply,
      do: String.slice(text, 0, @max_reply) <> "…",
      else: text
  end

  @doc """
  A text from a provider or an exception with the usual ways a credential is
  written masked, for the log row's error message. Otherwise as it came, save
  for what a column cannot hold (a NUL, bytes that are not UTF-8) and the tail
  of a very long text, left out by whole words.
  """
  @spec mask(String.t()) :: String.t()
  def mask(text) when is_binary(text),
    do: text |> readable("The provider's reply is too long and was left out.") |> redact()

  @doc """
  A stacktrace with each call's arguments replaced by their count: a frame can
  hold them, and a message with them.
  """
  @spec without_arguments(Exception.stacktrace()) :: Exception.stacktrace()
  def without_arguments(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, arguments, location} ->
        {module, function, arity(arguments), Keyword.take(location, [:file, :line])}

      {function, arguments, location} ->
        {function, arity(arguments), Keyword.take(location, [:file, :line])}
    end)
  end

  defp arity(arguments) when is_list(arguments), do: length(arguments)
  defp arity(arity), do: arity

  @doc """
  An exit for the server log: what failed and in which call. Never the call's
  arguments, or the value a server crashed on.
  """
  @spec log_exit(term()) :: String.t()
  def log_exit({why, {module, function, arguments}})
      when is_atom(module) and is_atom(function) and is_list(arguments),
      do: "#{log_exit(why)} in #{inspect(module)}.#{function}/#{length(arguments)}"

  def log_exit(why) when is_atom(why), do: inspect(why)
  def log_exit({%module{__exception__: true}, _}), do: inspect(module)
  def log_exit({why, _}), do: log_exit(why)
  def log_exit(_), do: "an unnamed reason"

  @doc """
  The reason as one line for the server log, a log row or a job's errors:
  addresses and credentials masked, and an exception named by its module only —
  its message can carry the adapter's whole configuration. A changeset is its
  fields and the checks they failed: its changes can hold a whole message, and
  an error's text can quote a value.
  """
  @spec log_reason(term()) :: String.t()
  def log_reason(reason), do: log_line(reason, &Mailer.describe_delivery_error/1)

  # `describe_delivery_error/1` is hidden in core, so it may change; the log
  # line is built before the flash and must not take it down. Takes it as an
  # argument for the test only.
  @doc false
  def log_line(reason, describe) do
    reason
    |> scrub()
    |> describe.()
    |> redact()
  rescue
    error -> not_described(inspect(error.__struct__))
  catch
    kind, _ -> not_described(Atom.to_string(kind))
  end

  defp not_described(why), do: "(the reason could not be described: #{why})"

  # Before `inspect`: strings are masked while they are still whole, so the
  # address masking cannot leave half of a password from a URL behind.
  defp scrub(%module{reason: reason}) when module in @transport_errors,
    do: {module, scrub(reason)}

  # The kind of failure only: the rest of the reason can quote the request.
  defp scrub(%module{reason: reason}) when module in @http_errors,
    do: {module, if(is_tuple(reason), do: elem(reason, 0), else: scrub(reason))}

  defp scrub(%module{__exception__: true}), do: module
  # The message itself: subject, body, sign-in link.
  defp scrub(%Swoosh.Email{}), do: Swoosh.Email

  # Which field failed which check. A message and its options can quote the
  # value, so neither is taken.
  defp scrub(%Ecto.Changeset{errors: errors}) do
    checks =
      for {field, {_message, options}} <- errors,
          do: {field, options[:validation] || options[:constraint] || :invalid}

    {:invalid_changeset, checks}
  end

  # The server log is in English, whoever reads the page.
  defp scrub(text) when is_binary(text),
    do: text |> readable("(too long, left out)") |> redact()

  defp scrub([head | tail]), do: [scrub(head) | scrub(tail)]

  # A header or a keyword entry; and the header value Mint refused to send.
  defp scrub({name, value}) when is_atom(name) or is_binary(name),
    do: {scrub(name), scrub_value(name, value)}

  defp scrub({:invalid_header_value, name, _value}), do: {:invalid_header_value, name, "***"}

  defp scrub(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&scrub/1) |> List.to_tuple()

  defp scrub(%_{} = struct), do: struct |> Map.from_struct() |> scrub()

  defp scrub(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {key, scrub_value(key, value)} end)

  defp scrub(other), do: other

  # An entry is named apart from its value, so the name alone marks a secret.
  defp scrub_value(key, value) do
    if (is_atom(key) or is_binary(key)) and
         Regex.match?(Regex.compile!("(?:#{@secret_names})$", "i"), to_string(key)),
       do: "***",
       else: scrub(value)
  end
end
