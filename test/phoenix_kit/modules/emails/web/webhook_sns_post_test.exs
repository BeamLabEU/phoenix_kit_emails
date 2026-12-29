defmodule PhoenixKit.Modules.Emails.Web.WebhookSNSPostTest do
  @moduledoc """
  The SNS webhook against a request shaped like the ones SNS really sends: the
  JSON document as the body with `Content-Type: text/plain; charset=UTF-8`,
  through a stock Phoenix endpoint's `Plug.Parsers` (which parses only
  urlencoded, multipart and JSON, and passes everything else on unread), with a
  real RSA signature over the SNS string-to-sign.

  Before: `params` held no "Type"/"Timestamp", so every request was a 400; with
  a body that did get through, the certificate's public key was read from the
  wrong tuple positions, so every signature check failed; and a message from
  any topic in any AWS account was confirmed and processed.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  require Logger

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.Web.WebhookController
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.Repo

  @topic "arn:aws:sns:eu-north-1:123456789012:site-email-events"
  @foreign_topic "arn:aws:sns:eu-north-1:999999999999:someone-elses-topic"
  @cert_url "https://sns.eu-north-1.amazonaws.com/SimpleNotificationService-test.pem"

  setup do
    Settings.update_boolean_setting("webhook_check_aws_ip", false)
    Settings.update_boolean_setting("webhook_rate_limit_enabled", false)
    Settings.update_boolean_setting("webhook_verify_sns_signature", true)

    # A self-signed certificate stands in for SNS's; the controller caches the
    # PEM it fetched under this key, so no request leaves the test.
    %{cert: der, key: key} =
      :public_key.pkix_test_root_cert(~c"SNS test", [{:key, {:rsa, 2048, 65_537}}])

    pem = :public_key.pem_encode([{:Certificate, der, :not_encrypted}])
    :persistent_term.put({:sns_cert_cache, @cert_url}, pem)
    on_exit(fn -> :persistent_term.erase({:sns_cert_cache, @cert_url}) end)

    %{key: key}
  end

  # The fields and order SNS signs for a Notification (signature version 2).
  defp notification(key, topic, opts \\ []) do
    message = %{
      "Type" => "Notification",
      "MessageId" => Keyword.get_lazy(opts, :message_id, &Ecto.UUID.generate/0),
      "TopicArn" => topic,
      "Message" =>
        Keyword.get_lazy(opts, :message, fn ->
          JSON.encode!(%{"eventType" => "Delivery", "mail" => %{"messageId" => "ses-msg-1"}})
        end),
      "Timestamp" =>
        DateTime.utc_now()
        |> DateTime.add(-Keyword.get(opts, :age, 0), :second)
        |> DateTime.to_iso8601(),
      "SignatureVersion" => "2",
      "SigningCertURL" => Keyword.get(opts, :cert_url, @cert_url)
    }

    signing_string =
      ["Message", "MessageId", "Timestamp", "TopicArn", "Type"]
      |> Enum.map_join("", fn field -> "#{field}\n#{message[field]}\n" end)

    signature = :public_key.sign(signing_string, :sha256, key) |> Base.encode64()
    Map.put(message, "Signature", signature)
  end

  # What a stock endpoint does before the router: Plug.Parsers with phx.new's
  # options, then the controller action.
  defp post_like_sns(body) do
    parsers =
      Plug.Parsers.init(
        parsers: [:urlencoded, :multipart, :json],
        pass: ["*/*"],
        json_decoder: Phoenix.json_library()
      )

    Plug.Test.conn(:post, "/phoenix_kit/webhooks/ses", body)
    |> Plug.Conn.put_req_header("content-type", "text/plain; charset=UTF-8")
    |> Plug.Conn.put_req_header("x-amz-sns-message-type", "Notification")
    |> Plug.Parsers.call(parsers)
    |> WebhookController.handle(%{})
  end

  test "a signed notification from the site's topic is accepted", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    conn = post_like_sns(JSON.encode!(notification(key, @topic)))

    assert conn.status == 200
    assert conn.resp_body == "OK"
  end

  describe "the age window" do
    # SNS keeps the publish Timestamp across its delivery retries (about an
    # hour by default), so a 5-minute window refused every retry after a
    # short outage, and the notice was lost.
    test "a verified notice 20 minutes old is accepted", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      assert post_like_sns(JSON.encode!(notification(key, @topic, age: 20 * 60))).status == 200
    end

    test "a verified notice older than an hour and five minutes is refused", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      assert post_like_sns(JSON.encode!(notification(key, @topic, age: 70 * 60))).status == 400
    end

    test "a verified notice from more than five minutes in the future is refused", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      assert post_like_sns(JSON.encode!(notification(key, @topic, age: -6 * 60))).status == 400
    end

    test "with signature checking off a notice 6 minutes old is still refused", %{key: key} do
      Settings.update_boolean_setting("webhook_verify_sns_signature", false)
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      assert post_like_sns(JSON.encode!(notification(key, @topic, age: 6 * 60))).status == 400
      assert post_like_sns(JSON.encode!(notification(key, @topic, age: 60))).status == 200
    end
  end

  test "a database error while recording the event is a 503, so SNS retries", %{key: key} do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    {:ok, _} =
      Log.create_log(%{
        message_id: "ses-db-down",
        aws_message_id: "ses-db-down",
        to: "someone@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: "sent"
      })

    # Inside the test's sandbox transaction, so it is undone at the end: the
    # event insert now fails with an undefined-table error.
    Repo.query!("ALTER TABLE phoenix_kit_email_events RENAME TO phoenix_kit_email_events_gone")

    message =
      JSON.encode!(%{"eventType" => "Delivery", "mail" => %{"messageId" => "ses-db-down"}})

    capture_log(fn ->
      conn = post_like_sns(JSON.encode!(notification(key, @topic, message: message)))
      assert conn.status == 503
    end)
  end

  test "a database error is logged by its name, not by the row it quotes", %{key: key} do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    {:ok, _} =
      Log.create_log(%{
        message_id: "ses-refused",
        aws_message_id: "ses-refused",
        to: "someone@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: "sent"
      })

    on_exit(fn -> Repo.run_on(nil, nil) end)

    Repo.run_on(:insert, fn ->
      raise %Postgrex.Error{
        postgres: %{
          severity: "ERROR",
          pg_code: "P0001",
          code: :raise_exception,
          message: "refused row for zz9@example.com",
          detail: "Failing row contains (zz9SECRET)."
        }
      }
    end)

    body = JSON.encode!(notification(key, @topic, message: ses_delivery("ses-refused")))

    lines =
      capture_log([metadata: :all], fn ->
        conn = post_like_sns(body)
        assert conn.status == 503
        assert conn.resp_body == "Service Unavailable"
      end)

    assert lines =~ "Webhook event not recorded"
    assert lines =~ "Postgrex.Error"
    refute lines =~ "zz9"
  end

  # A notice as SES writes it: the recipient, the subject and both addresses.
  defp ses_delivery(message_id, to \\ "zz9@example.com") do
    JSON.encode!(%{
      "eventType" => "Delivery",
      "mail" => %{
        "messageId" => message_id,
        "destination" => [to],
        "commonHeaders" => %{"to" => [to], "subject" => "zz9 subject"}
      },
      "delivery" => %{
        "timestamp" => "2026-07-12T12:00:00.000Z",
        "recipients" => [to]
      }
    })
  end

  defp post_logged(key, opts, status) do
    body = JSON.encode!(notification(key, @topic, opts))

    capture_log([metadata: :all], fn ->
      assert post_like_sns(body).status == status
    end)
  end

  test "a notice that is not JSON is logged by its size, not its text", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    cut = binary_part(ses_delivery("ses-cut"), 0, 150)

    lines = post_logged(key, [message: cut, message_id: "id-cut"], 400)

    assert lines =~ "Failed to parse SNS message JSON"
    assert lines =~ "id-cut"
    assert lines =~ "150"
    refute lines =~ "zz9"
  end

  test "the envelope's own id is logged short and on one line", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    id = "one\ntwo\e[31m" <> String.duplicate("a", 500)

    lines = post_logged(key, [message: "{", message_id: id], 400)

    assert lines =~ "one?two?[31m"
    refute lines =~ "one\ntwo"
    refute lines =~ String.duplicate("a", 101)
  end

  # What a notice for a known email logs, once per `to`. Each has an email of its
  # own: a second delivery of the same one is a duplicate and logs no such line.
  defp processed_lines(key, tos, delivery \\ &ses_delivery/2) do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    for {to, n} <- Enum.with_index(tos) do
      id = "ses-seen-#{n}"

      {:ok, _} =
        Log.create_log(%{
          message_id: id,
          aws_message_id: id,
          to: "zz9local@example.com",
          from: "sender@example.com",
          provider: "aws_ses",
          status: "sent"
        })

      key
      |> post_logged([message: delivery.(id, to)], 200)
      |> String.split("\n")
      |> Enum.find(&(&1 =~ "Email webhook event processed successfully"))
    end
  end

  test "a processed notice names its recipient only masked", %{key: key} do
    assert [line] = processed_lines(key, ["Ann Zz9 <zz9local@example.com>"])

    assert line =~ "ses-seen"
    assert line =~ "z***@example.com"
    refute line =~ "zz9local"
    refute line =~ "Ann Zz9"
  end

  test "two addresses in one string are both masked", %{key: key} do
    tos = [
      "zz9local@example.com, zz9other@example.org",
      "Ann <zz9local@example.com>, Bob <zz9other@example.org>",
      "zz9local@example.com;zz9other@example.org"
    ]

    for {line, to} <- Enum.zip(processed_lines(key, tos), tos) do
      assert line =~ "z***@example.com, z***@example.org", to
      refute line =~ "zz9local", to
      refute line =~ "zz9other", to
    end
  end

  # The recipient once, in the header the line is made from: `ses_delivery/2`
  # names it three times, which is past the webhook's body limit for a long one.
  defp delivery_to_header(message_id, to) do
    message_id
    |> ses_delivery()
    |> JSON.decode!()
    |> put_in(["mail", "commonHeaders", "to"], [to])
    |> JSON.encode!()
  end

  # A pattern tried from every character of a word this long takes tens of
  # seconds. The word is as long as fits under the webhook's body limit.
  test "a long word beside the address does not stall the masking", %{key: key} do
    to = String.duplicate("a", 40_000) <> " <zz9local@example.org>"

    {microseconds, [line]} =
      :timer.tc(fn -> processed_lines(key, [to], &delivery_to_header/2) end)

    assert line =~ "z***@example.org"
    assert microseconds < 10_000_000
  end

  test "an event the database refuses is logged without what was in it", %{key: key} do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    {:ok, _} =
      Log.create_log(%{
        message_id: "ses-bad",
        aws_message_id: "ses-bad",
        to: "zz9@example.com",
        from: "sender@example.com",
        subject: "zz9 subject",
        provider: "aws_ses",
        status: "sent"
      })

    # An open from an address that is not one: the event's changeset refuses it.
    message =
      JSON.encode!(%{
        "eventType" => "Open",
        "mail" => %{"messageId" => "ses-bad", "destination" => ["zz9@example.com"]},
        "open" => %{
          "timestamp" => "2026-07-12T12:00:00.000Z",
          "ipAddress" => "zz9 not an address",
          "userAgent" => "zz9 client"
        }
      })

    lines = post_logged(key, [message: message], 400)

    assert lines =~ "Failed to process email event"
    refute lines =~ "Event not recorded"
    assert lines =~ "ip_address"
    refute lines =~ "zz9"
  end

  # The notice is recorded or answered for good: a 503 would have SNS send it
  # again, and it would fail the same way every time.
  defp sent_log(id) do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    {:ok, log} =
      Log.create_log(%{
        message_id: id,
        aws_message_id: id,
        to: "zz9@example.com",
        from: "sender@example.com",
        provider: "aws_ses",
        status: "sent"
      })

    log
  end

  test "a NUL byte in a notice does not have SNS send it again", %{key: key} do
    log = sent_log("ses-nul")

    message =
      JSON.encode!(%{
        "eventType" => "Reject",
        "mail" => %{"messageId" => "ses-nul", "destination" => ["zz9@example.com"]},
        "reject" => %{"reason" => "Bad" <> <<0>> <> "content"}
      })

    post_logged(key, [message: message], 200)

    assert %{status: "rejected", error_message: "Email rejected by SES: Bad?content"} =
             Repo.get!(Log, log.uuid)
  end

  # The notice can arrive before the id SES gave the email is stored on it.
  defp unmarked_log(extra \\ %{}) do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_ses_events(true)
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    {:ok, log} =
      Log.create_log(
        Map.merge(
          %{
            message_id: "pk_early#{System.unique_integer([:positive])}",
            to: "zz9@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent"
          },
          extra
        )
      )

    log
  end

  defp early_delivery(headers, age_seconds \\ 0) do
    sent = DateTime.utc_now() |> DateTime.add(-age_seconds, :second) |> DateTime.to_iso8601()

    "ses-early"
    |> ses_delivery()
    |> JSON.decode!()
    |> update_in(["mail"], &Map.merge(&1, %{"timestamp" => sent, "headers" => headers}))
    |> JSON.encode!()
  end

  defp log_header(uuid), do: [%{"name" => "X-PhoenixKit-Log-Id", "value" => uuid}]

  defp events_of(log), do: Event.for_email_log(log.uuid)

  test "a notice that names its email by the header is recorded on it", %{key: key} do
    log = unmarked_log()

    post_logged(key, [message: early_delivery(log_header(log.uuid))], 200)

    assert %{aws_message_id: "ses-early", status: "delivered"} = Repo.get!(Log, log.uuid)
    assert [%{event_type: "delivery"}] = events_of(log)
  end

  test "the id already stored on the email is kept", %{key: key} do
    log = unmarked_log(%{aws_message_id: "ses-first"})

    post_logged(key, [message: early_delivery(log_header(log.uuid))], 200)

    assert Repo.get!(Log, log.uuid).aws_message_id == "ses-first"
    assert [_] = events_of(log)
  end

  test "a header naming an email that is not here is answered for good", %{key: key} do
    _log = unmarked_log()

    post_logged(key, [message: early_delivery(log_header(UUIDv7.generate()))], 200)
  end

  test "without the header a fresh notice is asked for again", %{key: key} do
    _log = unmarked_log()

    post_logged(key, [message: early_delivery([])], 503)
  end

  test "without the header an old notice is answered for good", %{key: key} do
    _log = unmarked_log()

    post_logged(key, [message: early_delivery([], 10 * 60)], 200)
  end

  test "with signature checking off the header is not taken at its word", %{key: key} do
    log = unmarked_log()
    Settings.update_boolean_setting("webhook_verify_sns_signature", false)

    post_logged(key, [message: early_delivery(log_header(log.uuid))], 503)

    assert Repo.get!(Log, log.uuid).aws_message_id == nil
    assert events_of(log) == []
  end

  test "an early notice does not take back what another one wrote meanwhile", %{key: key} do
    log = unmarked_log(%{status: "queued"})

    # The delivery's notice is recorded while this one is at work.
    Repo.run_on(:update, fn ->
      Repo.run_on(nil, nil)
      Repo.query!("UPDATE phoenix_kit_email_logs SET status = 'delivered'")
    end)

    send_notice =
      log_header(log.uuid)
      |> early_delivery()
      |> JSON.decode!()
      |> Map.delete("delivery")
      |> Map.merge(%{"eventType" => "Send", "send" => %{}})
      |> JSON.encode!()

    post_logged(key, [message: send_notice], 200)

    assert Repo.get!(Log, log.uuid).status == "delivered"
    assert Event.event_exists?(log.uuid, "send")
  end

  test "a row closed as failed is delivered once a notice proves SES took the mail", %{key: key} do
    log =
      unmarked_log(%{
        status: "failed",
        failed_at: DateTime.utc_now() |> DateTime.truncate(:second),
        error_message: "the connection broke off"
      })

    {:ok, _} =
      Event.create_event(%{
        email_log_uuid: log.uuid,
        event_type: "failed",
        event_data: %{reason: "the connection broke off"}
      })

    post_logged(key, [message: early_delivery(log_header(log.uuid))], 200)

    assert %{status: "delivered", failed_at: nil, error_message: nil, sent_at: %DateTime{}} =
             Repo.get!(Log, log.uuid)

    refute Event.event_exists?(log.uuid, "failed")

    # The retry of the send goes through, and its own notice arrives.
    capture_log(fn ->
      {:ok, _} =
        Interceptor.update_after_send(Repo.get!(Log, log.uuid), %{"MessageId" => "ses-retry"})
    end)

    post_logged(key, [message: ses_delivery("ses-retry")], 200)

    assert Repo.get!(Log, log.uuid).status == "delivered"
  end

  defp other_headers(truncated) do
    early_delivery([%{"name" => "Subject", "value" => "zz9"}])
    |> JSON.decode!()
    |> put_in(["mail", "headersTruncated"], truncated)
    |> JSON.encode!()
  end

  test "a complete list of headers without ours is not this package's mail", %{key: key} do
    _log = unmarked_log()

    for truncated <- [false, "false"] do
      post_logged(key, [message: other_headers(truncated)], 200)
    end
  end

  test "a cut list of headers does not say whose mail it is", %{key: key} do
    _log = unmarked_log()

    for truncated <- [true, "true"] do
      post_logged(key, [message: other_headers(truncated)], 503)
    end
  end

  test "a lookup that finds the system off asks for the notice again", %{key: key} do
    _log = unmarked_log()
    depth = :erlang.system_flag(:backtrace_depth, 60)

    on_exit(fn ->
      :erlang.system_flag(:backtrace_depth, depth)
      Repo.run_on(nil, nil)
    end)

    # A setting that cannot be read answers "off".
    Repo.run_on(:all, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({Emails, :get_log_by_message_id, _, _}, &1)),
        do: raise("settings are away")
    end)

    post_logged(key, [message: ses_delivery("ses-away")], 503)
  end

  test "a NUL byte in a notice's message id is answered like an unknown id", %{key: key} do
    sent_log("ses-nul-id")

    message =
      JSON.encode!(%{
        "eventType" => "Delivery",
        "mail" => %{"messageId" => "ses" <> <<0>> <> "id", "destination" => ["zz9@example.com"]},
        "delivery" => %{}
      })

    lines = post_logged(key, [message: message], 200)

    assert lines =~ "Email log not found in database for webhook event"
  end

  test "a notice the database cannot hold is refused for good", %{key: key} do
    sent_log("ses-data")
    on_exit(fn -> Repo.run_on(nil, nil) end)

    # A data error (SQLSTATE class 22) that quotes the value it could not take.
    Repo.run_on(:insert, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({Event, :insert_event, _, _}, &1)) do
        Repo.run_on(nil, nil)
        Repo.query!("SELECT 'zz9 value'::text::int")
      end
    end)

    lines = post_logged(key, [message: ses_delivery("ses-data")], 400)

    assert lines =~ "Webhook event refused by the database"
    assert lines =~ "invalid_text_representation"
    refute lines =~ "zz9"
  end

  test "an email removed while its notice is recorded is answered like a missing one",
       %{key: key} do
    log = sent_log("ses-gone")
    on_exit(fn -> Repo.run_on(nil, nil) end)

    # The row goes between the lookup and the event's insert, as the retention
    # cleanup can do.
    Repo.run_on(:insert, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({Event, :insert_event, _, _}, &1)),
        do: Repo.query!("DELETE FROM phoenix_kit_email_logs WHERE uuid::text = $1", [log.uuid])
    end)

    lines = post_logged(key, [message: ses_delivery("ses-gone")], 200)

    assert lines =~ "Email log not found in database for webhook event"
    refute lines =~ "zz9"
    assert Repo.get(Log, log.uuid) == nil
  end

  test "a topic configured on an SES account's tracking row is accepted", %{key: key} do
    {:ok, _} = Emails.set_aws_tracking(Ecto.UUID.generate(), %{"sns_topic_arn" => @topic})

    assert post_like_sns(JSON.encode!(notification(key, @topic))).status == 200
  end

  test "a correctly signed message from another topic is refused", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    assert post_like_sns(JSON.encode!(notification(key, @foreign_topic))).status == 403
  end

  test "an UnsubscribeConfirmation from another topic is refused too", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)

    # Its string-to-sign has other fields; with the check off, the topic is
    # the only thing that can refuse it.
    Settings.update_boolean_setting("webhook_verify_sns_signature", false)

    message =
      notification(key, @foreign_topic)
      |> Map.put("Type", "UnsubscribeConfirmation")

    conn = post_like_sns(JSON.encode!(message))
    assert conn.status == 403
    refute conn.resp_body == "Invalid Signature"
  end

  test "with no topic configured anywhere nothing is accepted", %{key: key} do
    assert post_like_sns(JSON.encode!(notification(key, @topic))).status == 403
  end

  test "a tampered message fails the signature check", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    tampered = notification(key, @topic) |> Map.put("Message", ~s({"eventType":"Complaint"}))

    conn = post_like_sns(JSON.encode!(tampered))
    assert conn.status == 403
    assert conn.resp_body == "Invalid Signature"
  end

  # A certificate URL the controller would accept only from its cache: the
  # test PEM is put there, so a pass means the URL itself was accepted.
  defp cache_cert_at(url) do
    pem = :persistent_term.get({:sns_cert_cache, @cert_url})
    :persistent_term.put({:sns_cert_cache, url}, pem)
    on_exit(fn -> :persistent_term.erase({:sns_cert_cache, url}) end)
  end

  test "a message from another topic is refused before any certificate is fetched", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    uncached = "https://sns.eu-north-1.amazonaws.com/SimpleNotificationService-uncached.pem"

    conn = post_like_sns(JSON.encode!(notification(key, @foreign_topic, cert_url: uncached)))

    # "Forbidden" is the topic check's answer; the signature check (which
    # would have gone to fetch the certificate) answers "Invalid Signature".
    assert conn.status == 403
    assert conn.resp_body == "Forbidden"
    assert :persistent_term.get({:sns_cert_cache, uncached}, nil) == nil
  end

  test "a non-string Message is an invalid signature, not a crash", %{key: key} do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    message = notification(key, @topic) |> Map.put("Message", %{"eventType" => "Complaint"})

    conn = post_like_sns(JSON.encode!(message))
    assert conn.status == 403
    assert conn.resp_body == "Invalid Signature"
  end

  describe "the signing certificate URL" do
    test "a China-partition SNS host is accepted", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)
      url = "https://sns.cn-north-1.amazonaws.com.cn/SimpleNotificationService-test.pem"
      cache_cert_at(url)

      assert post_like_sns(JSON.encode!(notification(key, @topic, cert_url: url))).status == 200
    end

    test "a query string, a fragment, dot segments, a port or userinfo is refused", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      for url <- [
            @cert_url <> "?n=1",
            @cert_url <> "#x",
            "https://sns.eu-north-1.amazonaws.com/SimpleNotificationService-1/../SimpleNotificationService-test.pem",
            "https://sns.eu-north-1.amazonaws.com:8443/SimpleNotificationService-test.pem",
            "https://u:p@sns.eu-north-1.amazonaws.com/SimpleNotificationService-test.pem"
          ] do
        cache_cert_at(url)
        conn = post_like_sns(JSON.encode!(notification(key, @topic, cert_url: url)))
        assert conn.status == 403, url
        assert conn.resp_body == "Invalid Signature", url
      end
    end
  end

  describe "a refusal after the body was read" do
    # The answer has to go out on the conn `read_body/2` returned: on the one
    # from before it, the adapter still holds the body as unread (Bandit then
    # reads it again before the connection's next request).
    defp unread_body(%Plug.Conn{adapter: {Plug.Adapters.Test.Conn, state}}), do: state.req_body

    test "a foreign topic is answered on the conn that read the body", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      conn = post_like_sns(JSON.encode!(notification(key, @foreign_topic)))

      assert conn.status == 403
      assert unread_body(conn) == ""
    end

    test "so is a body over the payload limit, with a 413", %{key: key} do
      {:ok, _} = Emails.set_sns_topic_arn(@topic)
      # No content-length header (a chunked post), so only the read finds out.
      body = JSON.encode!(notification(key, @topic, message: String.duplicate("x", 60_000)))

      conn = post_like_sns(body)

      assert conn.status == 413
      assert byte_size(unread_body(conn)) < byte_size(body)
    end
  end

  test "the certificate and the SubscribeURL are fetched with the peer verified" do
    options = WebhookController.http_options()

    assert options[:autoredirect] == false
    assert options[:ssl][:verify] == :verify_peer
    assert is_list(options[:ssl][:cacerts]) and options[:ssl][:cacerts] != []
  end

  test "a SubscriptionConfirmation without a string SubscribeURL is a 400, not a crash" do
    {:ok, _} = Emails.set_sns_topic_arn(@topic)
    Settings.update_boolean_setting("webhook_verify_sns_signature", false)

    message = %{
      "Type" => "SubscriptionConfirmation",
      "TopicArn" => @topic,
      "SubscribeURL" => 42,
      "Timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    assert post_like_sns(JSON.encode!(message)).status == 400
  end

  describe "a notice for a message already holding an event of its type" do
    setup do
      {:ok, _} = Emails.enable_system()
      {:ok, _} = Emails.set_ses_events(true)
      {:ok, _} = Emails.set_sns_topic_arn(@topic)

      message_id = "ses-dup-#{System.unique_integer([:positive])}"

      {:ok, log} =
        Log.create_log(%{
          message_id: message_id,
          aws_message_id: message_id,
          to: "dup@example.com",
          from: "sender@example.com",
          provider: "aws_ses",
          status: "sent"
        })

      %{message_id: message_id, log: log}
    end

    test "a redelivered notice is answered 200, not a crash", %{key: key, message_id: id} do
      # The crash was in the arguments of a `Logger.info`, which are not
      # evaluated below that level: log at :info, as production does.
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)

      body = bounce_message(id, "Transient", "fb-1")

      capture_log(fn ->
        assert post_like_sns(JSON.encode!(notification(key, @topic, message: body))).status == 200
        assert post_like_sns(JSON.encode!(notification(key, @topic, message: body))).status == 200
      end)
    end

    test "a duplicate hard bounce does not move a complaint log", %{
      key: key,
      message_id: id,
      log: log
    } do
      soft = bounce_message(id, "Transient", "fb-soft")
      hard = bounce_message(id, "Permanent", "fb-hard")

      assert post_like_sns(JSON.encode!(notification(key, @topic, message: soft))).status == 200
      {:ok, _} = Log.update_log(Log.get_log(log.uuid), %{status: "complaint"})
      assert post_like_sns(JSON.encode!(notification(key, @topic, message: hard))).status == 200

      assert %Log{status: "complaint"} = Log.get_log(log.uuid)
    end

    test "a hard bounce after a soft one leaves the log hard-bounced",
         %{key: key, message_id: id, log: log} do
      soft = bounce_message(id, "Transient", "fb-soft")
      hard = bounce_message(id, "Permanent", "fb-hard")

      assert post_like_sns(JSON.encode!(notification(key, @topic, message: soft))).status == 200
      refute RateLimiter.is_blocked?("dup@example.com")
      assert post_like_sns(JSON.encode!(notification(key, @topic, message: hard))).status == 200

      assert %Log{status: "hard_bounced"} = Log.get_log(log.uuid)
      # The stored soft notice is the webhook's envelope (the notice under
      # "bounce"): read as it is, the hard one would pass for its replay.
      assert RateLimiter.is_blocked?("dup@example.com")
    end
  end

  defp bounce_message(message_id, bounce_type, feedback_id) do
    JSON.encode!(%{
      "eventType" => "Bounce",
      "mail" => %{"messageId" => message_id, "destination" => ["dup@example.com"]},
      "bounce" => %{
        "bounceType" => bounce_type,
        "bounceSubType" => "General",
        "feedbackId" => feedback_id,
        "bouncedRecipients" => [%{"emailAddress" => "dup@example.com"}],
        "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
      }
    })
  end
end
