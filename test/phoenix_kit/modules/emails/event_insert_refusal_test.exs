defmodule PhoenixKit.Modules.Emails.EventInsertRefusalTest do
  @moduledoc """
  What the database refuses in an event: text it cannot hold is stored without
  the offending byte, a missing email is an error the caller gets back.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Log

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
end
