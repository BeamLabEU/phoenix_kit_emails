defmodule PhoenixKit.Modules.Emails.EventInsertRefusalTest do
  @moduledoc """
  What the database refuses of a notice: text it cannot hold is stored without
  the offending byte, in the event and in the email, and an event of a missing
  email is an error its writers carry on from.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.SQSProcessor
  alias PhoenixKitEmails.Test.Repo

  defp sent_log do
    {:ok, log} =
      Log.create_log(%{
        message_id: "refusal-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "aws_ses",
        status: "sent"
      })

    log
  end

  test "an event of an email that is gone answers an error, not an exception" do
    assert {:error, changeset} =
             Event.create_event(%{email_log_uuid: UUIDv7.generate(), event_type: "delivery"})

    assert {_message, options} = changeset.errors[:email_log_uuid]
    assert options[:constraint] == :foreign
  end

  test "a NUL byte in a provider's text does not lose the event" do
    log = sent_log()

    assert {:ok, event} =
             Event.create_event(%{
               email_log_uuid: log.uuid,
               event_type: "open",
               user_agent: "Mail" <> <<0>> <> "client",
               event_data: %{
                 "open" => %{"userAgent" => "Mail" <> <<0>> <> "client"},
                 ("key" <> <<0>>) => ["one" <> <<0>>, 2]
               }
             })

    stored = Event.get_event(event.uuid)
    assert stored.user_agent == "Mail?client"
    assert stored.event_data["open"]["userAgent"] == "Mail?client"
    assert stored.event_data["key?"] == ["one?", 2]
  end

  test "a NUL byte in a reject reason does not lose the event" do
    log = sent_log()

    assert {:ok, event} =
             Event.create_event(%{
               email_log_uuid: log.uuid,
               event_type: "reject",
               reject_reason: "Bad" <> <<0>> <> "content"
             })

    assert Event.get_event(event.uuid).reject_reason == "Bad?content"
  end

  test "a NUL byte in a queued notice's text does not stop the email's update" do
    {:ok, _} = Emails.enable_system()
    log = sent_log()

    notice = %{
      "eventType" => "Bounce",
      "mail" => %{"messageId" => log.message_id, "destination" => ["ann@example.com"]},
      "bounce" => %{
        "bounceType" => "Permanent",
        "bouncedRecipients" => [
          %{
            "emailAddress" => "ann@example.com",
            "diagnosticCode" => "550 no" <> <<0>> <> "such user"
          }
        ]
      }
    }

    assert {:ok, %{type: "bounce"}} = SQSProcessor.process_email_event(notice)

    stored = Repo.get!(Log, log.uuid)
    assert stored.status == "hard_bounced"
    assert stored.error_message =~ "550 no?such user"
  end

  test "a NUL byte in a new email's subject and headers does not lose its log" do
    assert {:ok, log} =
             Log.create_log(%{
               message_id: "refusal-#{System.unique_integer([:positive])}",
               to: "ann@example.com",
               from: "noreply@example.com",
               provider: "aws_ses",
               subject: "Hello" <> <<0>>,
               headers: %{"X-Note" => "one" <> <<0>>}
             })

    stored = Repo.get!(Log, log.uuid)
    assert stored.subject == "Hello?"
    assert stored.headers == %{"X-Note" => "one?"}
  end

  # The email goes between its update and the event's insert.
  defp remove_at_event_insert(log) do
    Repo.run_on(:insert, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({Event, :create_event, _, _}, &1)),
        do: Repo.query!("DELETE FROM phoenix_kit_email_logs WHERE uuid::text = $1", [log.uuid])
    end)
  end

  test "writers of an event carry on when the email is gone" do
    {:ok, _} = Emails.enable_system()
    on_exit(fn -> Repo.run_on(nil, nil) end)

    delivery = fn log ->
      SQSProcessor.process_email_event(%{
        "eventType" => "Delivery",
        "mail" => %{"messageId" => log.message_id, "destination" => ["ann@example.com"]},
        "delivery" => %{"timestamp" => "2026-01-01T00:00:00.000Z"}
      })
    end

    writers = [
      bounced: &Log.mark_as_bounced(&1, "hard", "no such user"),
      opened: &Log.mark_as_opened/1,
      clicked: &Log.mark_as_clicked(&1, "https://example.com"),
      failed: &Log.mark_as_failed(&1, "relay refused"),
      after_failure: &Interceptor.update_after_failure(&1, :timeout),
      queued_delivery: delivery
    ]

    for {name, writer} <- writers do
      log = sent_log()
      remove_at_event_insert(log)

      assert {:ok, _} = writer.(log), "#{name}"
      Repo.run_on(nil, nil)
      assert Repo.get(Log, log.uuid) == nil, "#{name}: the email was not removed"
    end
  end
end
