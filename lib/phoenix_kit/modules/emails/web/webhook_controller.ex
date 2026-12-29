defmodule PhoenixKit.Modules.Emails.Web.WebhookController do
  @compile {:no_warn_undefined, [PhoenixKit.Users.RateLimiter.Backend]}
  @moduledoc """
  Secure webhook controller for AWS SNS email events.

  Handles incoming webhook notifications from AWS Simple Notification Service (SNS)
  for email events like bounces, complaints, deliveries, opens, and clicks.

  ## Security Features

  - **SNS Signature Verification**: Validates authentic AWS requests
  - **IP Whitelist**: Restricts access to AWS IP ranges
  - **Rate Limiting**: Prevents abuse with configurable limits
  - **Replay Attack Protection**: Timestamp window. 5 minutes for a request
    whose signature is not verified (verification off); for a verified one up
    to 1 hour 5 minutes old, because SNS keeps the publish `Timestamp` across
    its delivery retries, which run for up to an hour. A timestamp more than
    5 minutes in the future is refused either way.
  - **Retries**: a transient failure while recording the event (a database
    error, settings that cannot be read) is answered 503 so SNS delivers the
    notice again, as is a notice for an unknown email sent less than 5 minutes
    ago: its id may not be stored yet. A notice whose complete `mail.headers`
    have no `X-PhoenixKit-Log-Id` is not asked for again. A bad signature, a
    foreign topic or a malformed body stay 4xx.
  - **Early notices**: a verified notice whose `mail.headers` carry
    `X-PhoenixKit-Log-Id` is recorded on that email even before the id is.
  - **Request Size Limits**: Prevents oversized payloads
  - **Automatic Subscription Confirmation**: Handles SNS subscription setup

  ## Supported Event Types

  All 10 AWS SES email event types are supported:

  - **Send**: Email accepted by AWS SES for sending
  - **Reject**: Email rejected before sending (virus, content policy violation)
  - **Bounce**: Hard and soft bounces with detailed reasons
  - **Complaint**: Spam complaints and feedback loops
  - **Delivery**: Successful delivery confirmations
  - **Open**: Email open detection (AWS SES tracking pixel)
  - **Click**: Link click tracking in emails
  - **Rendering Failure**: Email template rendering errors
  - **Delivery Delay**: Temporary delivery delays
  - **Subscription**: Subscription preference updates or unsubscribes

  ## Configuration

  Security settings are stored in the database and managed via Settings:

      # Settings keys (all default to true)
      webhook_verify_sns_signature    # Validate AWS SNS signatures
      webhook_check_aws_ip            # Restrict to AWS IP ranges
      webhook_rate_limit_enabled      # Enable rate limiting

  Configure via Admin UI at `/admin/settings` or programmatically:

      PhoenixKit.Settings.update_boolean_setting("webhook_verify_sns_signature", false)

  ## Usage

  PhoenixKit registers the public POST endpoint at `{prefix}/webhooks/ses`
  through this module's `route_module/0` callback (`Web.Routes`). Do not add a
  second route in the host router: the generated route uses a dedicated pipeline
  so AWS SNS notifications do not require a browser session or CSRF token.

  `{prefix}` is the configured PhoenixKit URL prefix (default: `/phoenix_kit`).

  ## AWS SNS Setup

  1. Create SNS topic for SES events
  2. Subscribe this endpoint to the topic
  3. Configure SES to publish events to the topic
  4. The controller will automatically confirm subscriptions

  ## Example Webhook Payload

      %{
        "Type" => "Notification",
        "Message" => JSON.encode!(%{
          "eventType" => "bounce",
          "mail" => %{"messageId" => "abc123"},
          "bounce" => %{
            "bounceType" => "Permanent", 
            "bouncedRecipients" => [%{"emailAddress" => "user@example.com"}]
          }
        })
      }
  """

  use PhoenixKitWeb, :controller
  import Bitwise

  require Logger

  alias PhoenixKit.Mailer
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Web.SendErrorMessage
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.RateLimiter.Backend, as: RateLimiterBackend
  alias PhoenixKit.Utils.Date, as: UtilsDate

  # Rate limiting: max 100 requests per 60 seconds per IP
  @rate_limit_max 100
  @rate_limit_window_ms :timer.seconds(60)
  # 5 minutes: the window for an unverified request, and the clock skew
  # allowed into the future.
  @max_request_age_seconds 300
  # A verified notice may be older: SNS keeps the publish Timestamp across
  # retries, and its default HTTP/S delivery policy retries for about an hour.
  @max_verified_age_seconds 3600 + 300
  # 50KB
  @max_payload_size 50_000

  # A subset of AWS's published SNS IP ranges. Deliberately NOT the authority:
  # the list is IPv4-only and goes stale as AWS rotates ranges, so verify_aws_ip
  # only hard-fails on a miss when signature verification is off. With signature
  # verification on (default) a miss is a warning — see verify_aws_ip/1.
  @aws_sns_ip_ranges [
    # US East (N. Virginia)
    "54.240.217.0/24",
    "54.240.218.0/23",
    "54.240.220.0/22",
    # EU (Ireland)
    "176.34.159.192/26",
    "176.34.185.0/24",
    # Asia Pacific (Sydney)
    "54.240.197.0/24",
    "54.240.198.0/24"
  ]

  ## --- Main Handler ---

  @doc """
  Main webhook handler for AWS SNS notifications.

  Processes all incoming webhook requests with full security validation.
  """
  def handle(conn, params) do
    start_time = System.monotonic_time(:microsecond)

    # Rebound here, not inside the `with` below: its `else` branches answer on
    # `conn` too, and a refusal sent on the conn from BEFORE `read_body/2` goes
    # out on an adapter that still holds the body as unread (Bandit then tries
    # to read it again before the next request on the connection).
    {conn, message} =
      with :ok <- check_request_size(conn),
           :ok <- check_rate_limit(conn),
           :ok <- verify_aws_ip(conn) do
        sns_params(conn, params)
      else
        error -> {conn, error}
      end

    with {:ok, params} <- message,
         {:ok, sns_message} <- parse_sns_message(params),
         # The topic first: it is a settings read, while the signature check
         # fetches a certificate — nothing from a foreign topic gets that far.
         :ok <- verify_topic(sns_message),
         {:ok, verified?} <- verify_sns_signature(sns_message),
         # After the signature: how old a notice may be depends on whether it
         # was verified (see @max_verified_age_seconds).
         :ok <- verify_request_age(params, verified?),
         {:ok, result} <- process_sns_message(sns_message, verified?) do
      # Log successful processing
      processing_time = System.monotonic_time(:microsecond) - start_time

      Logger.info("Webhook processed successfully", %{
        message_type: sns_message["Type"],
        processing_time_ms: div(processing_time, 1000),
        result: result
      })

      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(200, "OK")
    else
      {:error, :rate_limited} ->
        Logger.warning("Webhook rejected: rate limited", %{
          remote_ip: get_remote_ip(conn)
        })

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(429, "Too Many Requests")

      {:error, :unknown_topic} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Forbidden")

      {:error, :request_too_large} ->
        Logger.warning("Webhook rejected: request too large")

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(413, "Request Entity Too Large")

      {:error, :invalid_aws_ip} ->
        Logger.warning("Webhook rejected: invalid AWS IP", %{
          remote_ip: get_remote_ip(conn)
        })

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Forbidden")

      {:error, :request_too_old} ->
        Logger.warning("Webhook rejected: request too old")

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(400, "Request Too Old")

      {:error, :invalid_signature} ->
        Logger.warning("Webhook rejected: invalid SNS signature")

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(403, "Invalid Signature")

      # SNS retries a 5xx (and gives up on most 4xx): a notice that failed for
      # a reason that may pass is answered so it comes again.
      {:error, :transient_failure} ->
        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(503, "Service Unavailable")

      {:error, reason} ->
        Logger.error("Webhook processing failed", %{
          reason: SendErrorMessage.log_reason(reason),
          remote_ip: get_remote_ip(conn)
        })

        conn
        |> put_resp_content_type("text/plain")
        |> send_resp(400, "Bad Request")
    end
  end

  ## --- Security Functions ---

  # Check request payload size
  defp check_request_size(conn) do
    content_length =
      case Plug.Conn.get_req_header(conn, "content-length") do
        [length_str] ->
          case Integer.parse(length_str) do
            {length, _} -> length
            _ -> 0
          end

        _ ->
          0
      end

    if content_length <= @max_payload_size do
      :ok
    else
      {:error, :request_too_large}
    end
  end

  # Check rate limiting per IP
  defp check_rate_limit(conn) do
    if rate_limiting_enabled?() do
      remote_ip = get_remote_ip(conn)
      check_ip_rate_limit(remote_ip)
    else
      :ok
    end
  end

  # Verify request comes from AWS IP ranges
  defp verify_aws_ip(conn) do
    if aws_ip_check_enabled?() do
      remote_ip = get_remote_ip(conn)

      if ip_in_aws_ranges?(remote_ip) do
        :ok
      else
        # The bundled @aws_sns_ip_ranges is a stale, IPv4-only subset of AWS's
        # published ranges, so a hard 403 here rejects legitimate SNS
        # deliveries — including every IPv6 peer. When SNS signature
        # verification is on (the default, and the cryptographic proof of
        # origin), the IP list is only defense-in-depth: warn, don't block.
        # When signature verification is off, the list is the only gate, so it
        # stays a hard failure.
        if signature_verification_enabled?() do
          Logger.warning(
            "Webhook source IP not in bundled AWS SNS ranges; signature verification will still authenticate the message",
            %{ip: remote_ip}
          )

          :ok
        else
          {:error, :invalid_aws_ip}
        end
      end
    else
      :ok
    end
  end

  # SNS posts its JSON with `Content-Type: text/plain; charset=UTF-8`. A stock
  # Phoenix endpoint's `Plug.Parsers` parses only urlencoded, multipart and
  # JSON bodies and passes everything else on UNREAD, so `params` holds the
  # path params alone and every real SNS request used to fail the timestamp
  # check (400) — the subscription was never confirmed and no notification
  # was processed. When the parsers did not give us the message, read the body
  # ourselves (bounded by the same limit `check_request_size/1` applies).
  #
  # Always answers `{conn, result}`: once the body is read, every response has
  # to go out on the conn `read_body/2` returned.
  defp sns_params(conn, %{"Type" => _} = params), do: {conn, {:ok, params}}

  defp sns_params(conn, params) do
    case Plug.Conn.read_body(conn, length: @max_payload_size) do
      {:ok, body, conn} ->
        case JSON.decode(body) do
          {:ok, %{} = message} -> {conn, {:ok, Map.merge(params, message)}}
          _ -> {conn, {:ok, params}}
        end

      {:more, _partial, conn} ->
        {conn, {:error, :request_too_large}}

      {:error, _reason} ->
        {conn, {:ok, params}}
    end
  end

  # The signature proves a message came from SNS — from ANY topic in any AWS
  # account, including one an attacker owns and subscribes this endpoint to.
  # Only the topics this site configured (each SES account's tracking row, and
  # the legacy global setting) may confirm a subscription or have their
  # notifications processed: a forged complaint from a foreign topic would
  # otherwise blocklist any address. With no topic configured anywhere nothing
  # is accepted, and the log says which setting is missing.
  # Every message type: an UnsubscribeConfirmation (or any type this
  # controller does not know) from a foreign topic is refused as well.
  defp verify_topic(message) do
    topic = message["TopicArn"]
    allowed = Emails.configured_sns_topic_arns()

    cond do
      is_binary(topic) and topic in allowed ->
        :ok

      allowed == [] ->
        Logger.warning(
          "Webhook rejected: no SNS topic is configured. Set the topic ARN of the SES account " <>
            "(Delivery Event Tracking -> Amazon SES) so its messages are accepted",
          %{topic_arn: topic}
        )

        {:error, :unknown_topic}

      true ->
        Logger.warning("Webhook rejected: SNS topic is not one of this site's", %{
          topic_arn: topic
        })

        {:error, :unknown_topic}
    end
  end

  # Verify request timestamp is recent
  defp verify_request_age(params, verified?) do
    timestamp = params["Timestamp"] || params["timestamp"]

    case timestamp do
      nil ->
        {:error, :missing_timestamp}

      timestamp_str when is_binary(timestamp_str) ->
        case parse_timestamp(timestamp_str) do
          {:ok, request_time} ->
            age_seconds = DateTime.diff(UtilsDate.utc_now(), request_time, :second)

            # Bound both directions: a timestamp far in the future (negative
            # age) would pass a bare `<= max` and defeat the replay window when
            # signature verification is off, while sub-second clock skew makes
            # a fresh request read as -1s — so accept a symmetric window
            # rather than `age >= 0`.
            max_age = if verified?, do: @max_verified_age_seconds, else: @max_request_age_seconds

            if age_seconds >= -@max_request_age_seconds and age_seconds <= max_age do
              :ok
            else
              {:error, :request_too_old}
            end

          {:error, _} ->
            {:error, :invalid_timestamp}
        end

      _other ->
        {:error, :invalid_timestamp}
    end
  end

  # Parse and validate SNS message structure
  defp parse_sns_message(params) do
    required_fields = ["Type"]

    if Enum.all?(required_fields, &Map.has_key?(params, &1)) do
      {:ok, params}
    else
      {:error, :invalid_sns_message}
    end
  end

  # Verify SNS message signature
  # `{:ok, true}` when the signature was checked and holds, `{:ok, false}`
  # when checking is off.
  defp verify_sns_signature(sns_message) do
    if signature_verification_enabled?() do
      case verify_aws_sns_signature(sns_message) do
        :ok -> {:ok, true}
        :error -> {:error, :invalid_signature}
      end
    else
      {:ok, false}
    end
  end

  ## --- Message Processing ---

  # Process different types of SNS messages
  defp process_sns_message(%{"Type" => "SubscriptionConfirmation"} = message, _verified?) do
    # Automatically confirm SNS subscription
    confirm_subscription(message)
  end

  defp process_sns_message(%{"Type" => "UnsubscribeConfirmation"} = message, _verified?) do
    # Log unsubscription
    Logger.info("SNS topic unsubscribed", %{
      topic_arn: message["TopicArn"],
      subscription_arn: message["SubscriptionArn"]
    })

    {:ok, :unsubscribed}
  end

  defp process_sns_message(%{"Type" => "Notification"} = message, verified?) do
    # Process email event notification
    process_email_event_notification(message, verified?)
  end

  defp process_sns_message(%{"Type" => type}, _verified?) do
    Logger.warning("Unknown SNS message type", %{type: type})
    {:ok, :unknown_type}
  end

  # Automatically confirm SNS subscription by issuing the GET to SubscribeURL.
  # The URL host is validated the same way as the signing cert URL to avoid SSRF.
  defp confirm_subscription(%{"SubscribeURL" => subscribe_url} = message)
       when is_binary(subscribe_url) do
    # Never the URL itself: its query carries the subscription's Token.
    Logger.info("SNS subscription confirmation requested", %{
      topic_arn: message["TopicArn"]
    })

    with :ok <- validate_aws_sns_url(subscribe_url),
         {:ok, status} <- http_get_status(subscribe_url) do
      if status == 200 do
        Logger.info("SNS subscription confirmed")
        {:ok, :subscription_confirmed}
      else
        Logger.error("Failed to confirm SNS subscription", %{status_code: status})
        {:error, :confirmation_failed}
      end
    else
      :error ->
        Logger.error("Invalid SNS SubscribeURL", %{host: URI.parse(subscribe_url).host})
        {:error, :invalid_subscribe_url}

      {:error, reason} ->
        Logger.error("HTTP error confirming SNS subscription", %{reason: inspect(reason)})
        {:error, :http_error}
    end
  end

  defp confirm_subscription(_message) do
    {:error, :missing_subscribe_url}
  end

  # Process email event notification
  defp process_email_event_notification(%{"Message" => message_json} = notification, verified?)
       when is_binary(message_json) do
    case JSON.decode(message_json) do
      {:ok, event_data} when is_map(event_data) ->
        process_email_event(event_data, verified?)

      # A Message that decodes to a list/scalar is not an SES event payload.
      {:ok, other} ->
        Logger.warning("SNS Message JSON is not an object", %{decoded_type: json_type(other)})
        {:error, :invalid_message}

      {:error, reason} ->
        # Never the message itself: it names the recipients and the subject.
        # Of the error its kind only: the rest of it can quote the text.
        Logger.error("Failed to parse SNS message JSON", %{
          reason: elem(reason, 0),
          type: envelope_label(notification["Type"]),
          sns_message_id: envelope_label(notification["MessageId"]),
          bytes: byte_size(message_json)
        })

        {:error, :invalid_json}
    end
  end

  defp process_email_event_notification(_message, _verified?) do
    {:error, :missing_message}
  end

  # A label of the envelope, which comes from outside: short, one line, no
  # control characters.
  defp envelope_label(value) when is_binary(value) do
    for <<byte <- binary_part(value, 0, min(byte_size(value), 100))>>,
      into: "",
      do: if(byte in 0x20..0x7E, do: <<byte>>, else: "?")
  end

  defp envelope_label(_value), do: nil

  defp json_type(v) when is_map(v), do: "map"
  defp json_type(v) when is_list(v), do: "list"
  defp json_type(_), do: "scalar"

  # `mail` may be a list/scalar in a malformed payload; reading its keys or the
  # "to" list must not raise inside a Logger call.
  defp mail_keys(event_data) do
    case event_data do
      %{"mail" => mail} when is_map(mail) -> Map.keys(mail)
      _ -> []
    end
  end

  defp first_recipient(event_data) do
    case get_in(event_data, ["mail", "commonHeaders", "to"]) do
      list when is_list(list) -> List.first(list)
      other -> other
    end
  end

  # `commonHeaders.to` is `Name <address>`, a bare address, or several of them in
  # one string. The log keeps enough of each address to tell events apart, and
  # none of the names.
  defp masked_recipient(event_data) do
    case first_recipient(event_data) do
      nil ->
        nil

      recipient ->
        recipient
        |> addresses()
        |> Enum.map_join(", ", &Mailer.mask_address/1)
        |> envelope_label()
    end
  end

  # What has no address in it goes to `mask_address/1` whole, which names it so.
  # An address is tried from the start of a word only: from each of its
  # characters, a long word takes seconds.
  defp addresses(recipient) when is_binary(recipient) do
    case Regex.scan(~r/(?<![^\s<>,;:"'()])[^\s<>,;:"'()@]++@[^\s<>,;:"'()]+/, recipient) do
      [] -> [recipient]
      found -> Enum.map(found, &hd/1)
    end
  end

  defp addresses(other), do: [other]

  # Process individual email event. A database error while recording it
  # (connection lost, timeout, the table briefly unavailable) is transient:
  # answered 503 so SNS delivers the notice again rather than losing it. A
  # value the database cannot take is not: it would fail the same way each time.
  defp process_email_event(event_data, verified?) do
    do_process_email_event(event_data, verified?)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      record_failure(error, event_data)
  end

  # SQLSTATE class 22 is "data exception".
  defp record_failure(%Postgrex.Error{postgres: %{pg_code: "22" <> _, code: code}}, event_data) do
    # The code only: the error's own text quotes the value.
    Logger.error("Webhook event refused by the database", %{
      code: code,
      event_type: event_data["eventType"]
    })

    {:error, :processing_failed}
  end

  defp record_failure(error, event_data) do
    Logger.error("Webhook event not recorded, asking SNS to retry", %{
      # A database error can quote the row, recipient and all.
      error: SendErrorMessage.log_reason(error),
      event_type: event_data["eventType"]
    })

    {:error, :transient_failure}
  end

  defp do_process_email_event(event_data, verified?) do
    if Emails.enabled?() and Emails.ses_events_enabled?() do
      case Emails.process_webhook_event(event_data, signature_verified: verified?) do
        {:ok, :skipped} ->
          {:ok, :event_skipped}

        # SNS delivers at least once: a notice already recorded is answered
        # 200 like a new one, or SNS keeps retrying it.
        {:ok, :duplicate_event} ->
          {:ok, :event_duplicate}

        {:ok, event} ->
          Logger.info("Email webhook event processed successfully", %{
            event_type: event_data["eventType"],
            message_id: get_in(event_data, ["mail", "messageId"]),
            event_id: event.uuid,
            recipient: masked_recipient(event_data)
          })

          {:ok, :event_processed}

        {:error, :message_id_not_found} ->
          Logger.warning("Email log not found for webhook event", %{
            event_type: event_data["eventType"],
            message_id: get_in(event_data, ["mail", "messageId"]),
            available_mail_fields: mail_keys(event_data),
            timestamp: event_data["timestamp"]
          })

          {:ok, :log_not_found}

        {:error, :email_log_not_found} ->
          Logger.warning("Email log not found in database for webhook event", %{
            event_type: event_data["eventType"],
            message_id: get_in(event_data, ["mail", "messageId"]),
            suggestion: "Check if email was logged with a different message_id format"
          })

          {:ok, :log_not_found}

        # The mail is young and its id may not be stored yet: ask again.
        {:error, :too_early} ->
          Logger.info("Email log not found yet, asking SNS to send the notice again", %{
            event_type: event_data["eventType"],
            message_id: get_in(event_data, ["mail", "messageId"])
          })

          {:error, :transient_failure}

        # The system was on a moment ago: the setting cannot be read now.
        {:error, :system_disabled} ->
          Logger.warning("Email settings could not be read, asking SNS to retry", %{
            event_type: event_data["eventType"]
          })

          {:error, :transient_failure}

        {:error, reason} ->
          Logger.error("Failed to process email event", %{
            reason: SendErrorMessage.log_reason(reason),
            event_type: event_data["eventType"]
          })

          {:error, :processing_failed}
      end
    else
      Logger.debug("Email system disabled, skipping event")
      {:ok, :tracking_disabled}
    end
  end

  ## --- Helper Functions ---

  # Get remote IP address from connection.
  #
  # X-Forwarded-For is honored ONLY when the immediate peer (conn.remote_ip) is a
  # configured trusted proxy; otherwise the header is client-controlled and is
  # ignored in favour of conn.remote_ip. When honored, we walk the forwarded chain
  # from right to left and return the right-most hop that is NOT itself a trusted
  # proxy, since left-most entries can be forged by the original client.
  defp get_remote_ip(conn) do
    peer_ip = conn.remote_ip |> :inet.ntoa() |> to_string()

    with true <- peer_ip in trusted_proxies(),
         [forwarded_ips] <- Plug.Conn.get_req_header(conn, "x-forwarded-for") do
      forwarded_ips
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.reverse()
      |> Enum.find(peer_ip, &(&1 not in trusted_proxies()))
    else
      _ -> peer_ip
    end
  end

  # Trusted reverse-proxy IPs allowed to set X-Forwarded-For.
  # Defaults to an empty list, in which case the header is never trusted.
  defp trusted_proxies do
    case Settings.get_setting("webhook_trusted_proxies", "") do
      value when is_binary(value) ->
        value
        |> String.split([",", " "], trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      _ ->
        []
    end
  end

  # Check if IP is in AWS SNS ranges
  defp ip_in_aws_ranges?(ip_string) do
    case :inet.parse_address(String.to_charlist(ip_string)) do
      {:ok, ip_tuple} ->
        Enum.any?(@aws_sns_ip_ranges, fn range ->
          ip_in_cidr_range?(ip_tuple, range)
        end)

      {:error, _} ->
        false
    end
  end

  # Check if IP is in CIDR range
  defp ip_in_cidr_range?(ip_tuple, cidr_range) when is_binary(cidr_range) do
    case String.split(cidr_range, "/") do
      [network_str, prefix_len_str] ->
        case {
          :inet.parse_address(String.to_charlist(network_str)),
          Integer.parse(prefix_len_str)
        } do
          {{:ok, network_tuple}, {prefix_len, _}} ->
            ip_in_cidr_range?(ip_tuple, network_tuple, prefix_len)

          _ ->
            false
        end

      _ ->
        false
    end
  end

  # Actual CIDR range check
  defp ip_in_cidr_range?({a, b, c, d}, {na, nb, nc, nd}, prefix_len) when prefix_len <= 32 do
    ip_int = (a <<< 24) + (b <<< 16) + (c <<< 8) + d
    network_int = (na <<< 24) + (nb <<< 16) + (nc <<< 8) + nd

    mask = bnot((1 <<< (32 - prefix_len)) - 1)

    (ip_int &&& mask) == (network_int &&& mask)
  end

  defp ip_in_cidr_range?(_, _, _), do: false

  defp check_ip_rate_limit(ip) do
    key = "webhook:#{ip}"

    case RateLimiterBackend.hit(key, @rate_limit_window_ms, @rate_limit_max) do
      {:allow, _count} -> :ok
      {:deny, _retry_after} -> {:error, :rate_limited}
    end
  end

  # Parse ISO8601 timestamp. Callers (verify_request_age/2) guard `is_binary`
  # before calling, so a non-binary `"Timestamp": 123` is rejected there as
  # :invalid_timestamp rather than raising inside `DateTime.from_iso8601/1`.
  defp parse_timestamp(timestamp_str) when is_binary(timestamp_str) do
    case DateTime.from_iso8601(timestamp_str) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, reason} -> {:error, reason}
    end
  end

  # Verify AWS SNS message signature per:
  # https://docs.aws.amazon.com/sns/latest/dg/sns-verify-signature-of-message.html
  defp verify_aws_sns_signature(sns_message) do
    with {:ok, signature} <- fetch_field(sns_message, "Signature"),
         {:ok, cert_url} <- fetch_field(sns_message, "SigningCertURL"),
         {:ok, digest} <- signature_digest(sns_message),
         :ok <- validate_cert_url(cert_url),
         {:ok, cert_pem} <- fetch_certificate(cert_url),
         {:ok, public_key} <- extract_public_key(cert_pem),
         {:ok, signing_string} <- build_signing_string(sns_message),
         {:ok, decoded_sig} <- Base.decode64(signature) |> wrap_decode_result(),
         true <- :public_key.verify(signing_string, digest, decoded_sig, public_key) do
      :ok
    else
      _ -> :error
    end
  end

  # Map SNS SignatureVersion to the hash algorithm. Version "1" uses SHA-1,
  # version "2" uses SHA-256. Unknown/missing versions are rejected.
  defp signature_digest(sns_message) do
    case sns_message["SignatureVersion"] do
      "1" -> {:ok, :sha}
      "2" -> {:ok, :sha256}
      _ -> :error
    end
  end

  defp fetch_field(map, key) do
    case map[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> :error
    end
  end

  # Host pattern for AWS SNS endpoints: sns.<region>.amazonaws.com, and
  # sns.<region>.amazonaws.com.cn in the China partition.
  @sns_host_regex ~r/^sns\.[a-z0-9-]+\.amazonaws\.com(\.cn)?$/

  # Validate the signing certificate URL before any network fetch. Requires https,
  # an exact sns.<region>.amazonaws.com host, and a SimpleNotificationService PEM
  # path. This blocks SSRF and signature forgery via attacker-hosted certs on
  # arbitrary *.amazonaws.com origins (e.g. public S3 buckets).
  defp validate_cert_url(url) do
    uri = URI.parse(url)
    path = uri.path || ""

    # One path segment, letters and digits only: "/SimpleNotificationService-1/../
    # SimpleNotificationService-<real>.pem" would otherwise reach the same
    # certificate under endless distinct URLs (each cached for good).
    pem_path? = Regex.match?(~r{\A/SimpleNotificationService-[A-Za-z0-9]+\.pem\z}, path)

    # No query or fragment: each distinct URL is fetched and cached for good
    # (`fetch_certificate/1`), so `?n=1`, `?n=2`, … on a real certificate path
    # would grow that cache without bound.
    if sns_host?(uri) and pem_path? and is_nil(uri.query) and is_nil(uri.fragment),
      do: :ok,
      else: :error
  end

  # Validate the SubscribeURL before issuing the confirmation GET. Same host/scheme
  # rules as the cert URL (the path differs for SubscribeURL, so it is not checked).
  defp validate_aws_sns_url(url) do
    uri = URI.parse(url)
    if sns_host?(uri), do: :ok, else: :error
  end

  # The default port and no userinfo: SNS's own URLs carry neither, and a
  # `:8443` would have the request wait out its timeout on a closed port.
  defp sns_host?(%URI{scheme: "https", host: host, port: 443, userinfo: nil})
       when is_binary(host) do
    Regex.match?(@sns_host_regex, host)
  end

  defp sns_host?(_uri), do: false

  # Fetch the PEM certificate from AWS (with simple in-memory cache via persistent_term)
  defp fetch_certificate(cert_url) do
    cache_key = {:sns_cert_cache, cert_url}

    case :persistent_term.get(cache_key, nil) do
      nil ->
        case fetch_certificate_http(cert_url) do
          {:ok, pem} ->
            :persistent_term.put(cache_key, pem)
            {:ok, pem}

          error ->
            error
        end

      pem ->
        {:ok, pem}
    end
  end

  defp fetch_certificate_http(cert_url) do
    # Use Erlang's built-in :httpc (started with :inets)
    :inets.start()
    :ssl.start()

    case :httpc.request(:get, {String.to_charlist(cert_url), []}, http_options(), []) do
      {:ok, {{_, 200, _}, _headers, body}} ->
        {:ok, List.to_string(body)}

      _ ->
        :error
    end
  rescue
    # `:public_key.cacerts_get/0` raises on a host with no CA store.
    error ->
      Logger.error("SNS certificate fetch failed", %{exception: inspect(error.__struct__)})
      :error
  end

  # Issue a GET (reusing the :httpc pattern) and return the HTTP status code.
  defp http_get_status(url) do
    :inets.start()
    :ssl.start()

    case :httpc.request(:get, {String.to_charlist(url), []}, http_options(), []) do
      {:ok, {{_, status, _}, _headers, _body}} -> {:ok, status}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error.__struct__}
  end

  @doc false
  # The fetched certificate is what every signature is checked against, so the
  # peer is verified explicitly: `:httpc` does that by itself only from OTP 26
  # on. No redirects either — the host was validated, a redirect target is not.
  def http_options do
    [
      timeout: 10_000,
      autoredirect: false,
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ]
    ]
  end

  defp extract_public_key(pem) do
    case :public_key.pem_decode(pem) do
      [{:Certificate, der, _} | _] ->
        # {:OTPCertificate, tbsCertificate, signatureAlgorithm, signature};
        # {:OTPTBSCertificate, version, serialNumber, signature, issuer,
        #  validity, subject, subjectPublicKeyInfo, ...};
        # {:OTPSubjectPublicKeyInfo, algorithm, subjectPublicKey}.
        # The positions used to be 2 and 8 (the signature algorithm, then an
        # out-of-range index), so every signature check failed.
        {:OTPCertificate, tbs, _algorithm, _signature} =
          :public_key.pkix_decode_cert(der, :otp)

        {:OTPSubjectPublicKeyInfo, _key_algorithm, public_key} = elem(tbs, 7)
        {:ok, public_key}

      _ ->
        :error
    end
  rescue
    _ -> :error
  end

  # Build the string-to-sign per AWS SNS specification.
  # The fields and order depend on the message type.
  defp build_signing_string(%{"Type" => type} = msg) do
    fields =
      case type do
        "Notification" ->
          [
            {"Message", msg["Message"]},
            {"MessageId", msg["MessageId"]},
            {"Subject", msg["Subject"]},
            {"Timestamp", msg["Timestamp"]},
            {"TopicArn", msg["TopicArn"]},
            {"Type", type}
          ]

        _ ->
          # SubscriptionConfirmation / UnsubscribeConfirmation
          [
            {"Message", msg["Message"]},
            {"MessageId", msg["MessageId"]},
            {"SubscribeURL", msg["SubscribeURL"]},
            {"Timestamp", msg["Timestamp"]},
            {"Token", msg["Token"]},
            {"TopicArn", msg["TopicArn"]},
            {"Type", type}
          ]
      end

    fields = Enum.reject(fields, fn {_k, v} -> is_nil(v) end)

    # Every field SNS signs is a string; anything else (a JSON object posted as
    # "Message") cannot carry a valid signature, and interpolating it raised.
    if Enum.all?(fields, fn {_k, v} -> is_binary(v) end),
      do: {:ok, Enum.map_join(fields, "", fn {k, v} -> "#{k}\n#{v}\n" end)},
      else: :error
  end

  defp wrap_decode_result(:error), do: :error
  defp wrap_decode_result({:ok, _} = ok), do: ok

  # Configuration helpers - uses Settings database for centralized configuration
  defp signature_verification_enabled? do
    Settings.get_boolean_setting("webhook_verify_sns_signature", true)
  end

  defp aws_ip_check_enabled? do
    Settings.get_boolean_setting("webhook_check_aws_ip", true)
  end

  defp rate_limiting_enabled? do
    Settings.get_boolean_setting("webhook_rate_limit_enabled", true)
  end
end
