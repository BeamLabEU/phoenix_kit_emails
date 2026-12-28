defmodule PhoenixKit.Modules.Emails.SendOutcome do
  @moduledoc """
  Whether a failed send may still have reached the recipient.

  `SendJob` and `Provider.handle_after_send/2` both ask here. A send of unknown
  outcome is not repeated, so that nobody gets the message twice, and its log
  row reads `delayed`. Everything else is retried.

  The errors of a wrong answer are not equal: a message wrongly cancelled is
  never sent, while a message wrongly retried arrives twice at worst. So a
  reason counts as unknown only when it is listed here, and a shape this module
  does not know is retried.
  """

  @stopped_answering "Outcome unknown: the relay stopped answering after the message was handed over, " <>
                       "so it may have been sent."
  @broke_off "Outcome unknown: the connection to the mail server broke off before it confirmed " <>
               "the message, so it may have been sent."
  @unreadable "Outcome unknown: the mail server's answer could not be read, " <>
                "so the message may have been sent."
  @no_answer "Outcome unknown: the mail server did not answer in time, " <>
               "so the message may have been sent."
  @accepted "The server accepted the message, but its reply could not be read."

  # What Mint's HTTP/1 client answers when the response cannot be parsed. Its
  # other reasons (a header it refuses to send, a connection already closed)
  # mean the request never left.
  @unparsed ~w(
    invalid_status_line invalid_header invalid_chunk_size missing_crlf_after_chunk
    invalid_trailer_header more_than_one_content_length_header
    transfer_encoding_and_content_length empty_token_list
  )a
  @unparsed_with_detail ~w(invalid_content_length_header invalid_token_list unexpected_data)a
  @over_size ~w(response_line_too_long max_header_list_size_exceeded)a

  # Error structs are named as atoms, never as `%Module{}` patterns: core allows
  # a Finch older than some of them, and a pattern on a missing struct does not
  # compile. Finch before 0.22 hands Mint's struct through.
  @http_errors [Mint.HTTPError, Finch.HTTPError, Req.HTTPError]

  @doc """
  `{:uncertain, sentence}` for the log row, or `:retry`.

  `reason` is what `PhoenixKit.Mailer` answered in `{:error, reason}`.

  Known limits, both retried although the server may have taken the request:

    * an HTTP connection that dropped (`:closed`, `:econnreset`). A pooled
      connection that the server had already closed gives the very same error,
      and that message was never received; losing it is worse than a rare
      duplicate.
    * an HTTP timeout that does not say whether it came while connecting or
      while waiting for the answer: `Req.TransportError` (Swoosh's Req client),
      `Mint.TransportError`, and Finch before 0.25.
  """
  @spec classify(term()) :: {:uncertain, String.t()} | :retry
  # Core's SMTP deadline expired, or the adapter raised mid-send.
  def classify({:delivery_exception, _}), do: {:uncertain, @stopped_answering}

  # gen_smtp, with the session open. It reports a connection lost before the
  # message body and one lost after it in the same way.
  def classify({:send, {:network_failure, _host, _}}), do: {:uncertain, @broke_off}
  def classify({:send, {:unexpected_response, _host, _}}), do: {:uncertain, @unreadable}

  # A multiline 250 after the body: gen_smtp expects "250 " and calls anything
  # else a permanent failure. Only that prefix: `MAIL` and `RCPT` take "250-" as
  # success, while another 2xx can be the refusal of a recipient.
  def classify({:send, {:permanent_failure, _host, "250-" <> _}}), do: {:uncertain, @accepted}

  # The request was written and no response came.
  def classify(%{__struct__: Finch.TransportError, reason: :timeout, phase: nil}),
    do: {:uncertain, @no_answer}

  def classify(%{__struct__: module, reason: reason} = error) when module in @http_errors do
    if http1?(error) and unparsed?(reason), do: {:uncertain, @unreadable}, else: :retry
  end

  # An HTTP API answered 2xx without confirming.
  def classify({:acceptance_unknown, _status, _body}), do: {:uncertain, @unreadable}

  def classify(_reason), do: :retry

  # Req names the protocol, Finch and Mint the module that speaks it.
  defp http1?(error),
    do: Map.get(error, :protocol) == :http1 or Map.get(error, :module) == Mint.HTTP1

  defp unparsed?({kind, _}), do: kind in @unparsed_with_detail
  defp unparsed?({kind, _, _}), do: kind in @over_size
  defp unparsed?(reason), do: reason in @unparsed
end
