defmodule PhoenixKit.Modules.Emails.Web.SendErrorMessage do
  @moduledoc """
  Turns the reason of a failed send into a sentence for an administrator.

  The reason is whatever `PhoenixKit.Mailer.deliver_email/2` or the mail
  adapter answered. It is never printed with `inspect/1`: an adapter error may
  quote the connection's configuration, credentials included. Only text the
  provider itself wrote (an SMTP reply, an API error message) is quoted, cut
  short and with anything that looks like a credential removed. The raw term
  stays in the server log.
  """

  use Gettext, backend: PhoenixKit.Modules.Emails.Gettext

  alias PhoenixKit.Mailer.SmtpEndpointPolicy

  @max_reply 300

  # SES error codes whose message can quote the signed request, access key
  # included. The code alone says what is wrong.
  @ses_credential_codes ~w(
    SignatureDoesNotMatch InvalidClientTokenId IncompleteSignature
    MissingAuthenticationToken UnrecognizedClientException
  )

  @connect_reasons ~w(nxdomain econnrefused econnreset closed ehostunreach enetunreach)a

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
  def message({:delivery_exception, :timeout}),
    do:
      gettext(
        "The mail server did not answer in time. The message may still have been sent; check before trying again."
      )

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
  def message(%module{reason: reason})
      when module in [Mint.TransportError, Finch.TransportError, Req.TransportError],
      do: transport(reason)

  def message(%{__exception__: true}),
    do: gettext("An internal error occurred. Details are in the server log.")

  # Amazon SES
  def message(%{code: code, message: _}) when code in @ses_credential_codes,
    do: rejected_credentials(code)

  def message(%{code: code, message: text}), do: refused(join(code, text))

  # HTTP API providers
  def message({status, body}) when is_integer(status),
    do: refused(join("HTTP #{status}", body_text(body)))

  # SMTP, as `gen_smtp` reports it
  def message({type, failure}) when type in [:retries_exceeded, :no_more_hosts, :send],
    do: smtp(failure)

  # Network
  def message(:timeout), do: timed_out()
  def message(reason) when reason in @connect_reasons, do: cannot_connect()

  def message(_),
    do: gettext("Unknown error. Details are in the server log.")

  defp smtp({:permanent_failure, _host, :auth_failed}), do: rejected_credentials(nil)

  defp smtp({kind, _host, :tls_failed}) when kind in [:temporary_failure, :permanent_failure],
    do: gettext("The TLS connection to the mail server failed.")

  defp smtp({kind, _host, reply}) when kind in [:temporary_failure, :permanent_failure],
    do: refused(clean(reply))

  defp smtp({:missing_requirement, _host, :auth}),
    do: gettext("The mail server does not offer the required authentication.")

  defp smtp({:missing_requirement, _host, :tls}),
    do: gettext("The mail server does not offer the required TLS.")

  defp smtp({:network_failure, _host, {:error, reason}}), do: transport(reason)

  defp smtp({:unexpected_response, _host, _}),
    do: gettext("The mail server sent an unexpected response.")

  defp smtp(_), do: message(:unknown)

  defp transport(reason) when reason in [:timeout, :etimedout], do: timed_out()
  defp transport(_), do: cannot_connect()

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

  defp body_text(%{"message" => text}), do: text
  defp body_text(_), do: nil

  defp join(prefix, text) do
    [clean(prefix), clean(text)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" – ")
  end

  # The provider's own words: only valid text, one line, no credentials, short.
  defp clean(text) when is_binary(text) do
    if String.valid?(text) do
      text
      |> redact()
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> truncate()
    else
      ""
    end
  end

  defp clean(_), do: ""

  defp redact(text) do
    text
    |> String.replace(~r/\b(?:AKIA|ASIA)[0-9A-Z]{16}\b/, "***")
    |> String.replace(~r/\b(?:xkeysib|xsmtpsib)-[\w-]+|\bSG\.[\w-]+\.[\w-]+/, "***")
    |> String.replace(
      ~r/((?:password|passwd|secret|api[-_ ]?key|token)["']?\s*[:=]\s*)["']?[^\s"',;\]\)}]+/i,
      "\\1***"
    )
  end

  defp truncate(text) do
    if String.length(text) > @max_reply,
      do: String.slice(text, 0, @max_reply) <> "…",
      else: text
  end
end
