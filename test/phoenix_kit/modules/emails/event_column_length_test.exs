defmodule PhoenixKit.Modules.Emails.EventColumnLengthTest do
  @moduledoc """
  A provider's text can be longer than the event's column. The event is what
  counts the open, so it is stored with the text cut, not lost.
  """
  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias PhoenixKit.Modules.Emails.Archiver
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKitEmails.Test.Repo

  # Two links that differ only past the column's width.
  @base "https://example.com/" <> String.duplicate("a", 250)
  @first @base <> "?u=1"
  @second @base <> "?u=2"
  @short "https://example.com/short"

  defp sent_log do
    {:ok, log} =
      Log.create_log(%{
        message_id: "column-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "smtp",
        status: "sent"
      })

    log
  end

  defp at(minute), do: DateTime.add(~U[2026-01-01 00:00:00Z], minute, :minute)

  defp click(log, url, minute, event_data \\ %{}) do
    {:ok, event} =
      Event.create_event(%{
        email_log_uuid: log.uuid,
        event_type: "click",
        occurred_at: at(minute),
        link_url: url,
        event_data: event_data
      })

    event
  end

  defp column(event),
    do: Repo.one!(from(e in Event, where: e.uuid == ^event.uuid, select: e.link_url))

  test "long links that share a beginning are counted apart, a short one as before" do
    log = sent_log()

    click(log, @first, 1)
    click(log, @first, 2)
    click(log, @second, 3)
    click(log, @short, 4)
    # A row written before this change: the column and nothing else.
    Repo.insert!(%Event{
      email_log_uuid: log.uuid,
      event_type: "click",
      occurred_at: at(5),
      link_url: @short
    })

    counts =
      Event.get_top_clicked_links(at(0), at(10))
      |> Map.new(&{&1.url, &1.clicks})

    assert counts == %{@first => 2, @second => 1, @short => 2}
  end

  test "every way the module reads an event gives the whole link" do
    log = sent_log()
    event = click(log, @first, 1)

    assert column(event) == String.slice(@first, 0, 255)
    assert Event.get_event(event.uuid).link_url == @first
    assert Event.get_event!(event.uuid).link_url == @first
    assert [%{link_url: @first}] = Event.for_email_log(log.uuid)
    assert [%{link_url: @first}] = Event.for_email_log_by_type(log.uuid, "click")
    assert [%{link_url: @first}] = Event.for_period_by_type(at(0), at(10), "click")
    assert Event.get_latest_event_by_type(log.uuid, "click").link_url == @first
    assert [%{link_url: @first}] = Log.get_log(log.uuid).events
    # Archival lists only what was sent before its cutoff.
    Repo.update_all(from(l in Log, where: l.uuid == ^log.uuid), set: [sent_at: at(0)])
    assert [%{events: [%{link_url: @first}]}] = Log.get_logs_for_archival(1)

    archive = Archiver.prepare_archive_data([log], :json, true) |> JSON.decode!()
    assert [%{"events" => [%{"link_url" => @first}]}] = archive["records"]
  end

  test "event_data takes the link only when it does not fit, and keeps its own key" do
    log = sent_log()

    refute Map.has_key?(click(log, @short, 1).event_data, "link_url")
    assert click(log, @first, 2).event_data["link_url"] == @first

    theirs = click(log, @second, 3, %{"link_url" => "their own value"})
    assert theirs.event_data["link_url"] == "their own value"
    # Not ours, so not read back as the address.
    assert Event.get_event(theirs.uuid).link_url == String.slice(@second, 0, 255)
  end

  test "the column is cut by characters" do
    log = sent_log()
    url = "https://example.com/" <> String.duplicate("щ", 300)
    event = click(log, url, 1)

    assert column(event) == String.slice(url, 0, 255)
    assert Event.get_event(event.uuid).link_url == url
  end

  test "a reject with a long reason is stored, the whole reason in event_data" do
    log = sent_log()
    reason = String.duplicate("щ", 300)

    assert {:ok, event} =
             Event.create_event(%{
               email_log_uuid: log.uuid,
               event_type: "reject",
               occurred_at: at(1),
               reject_reason: reason,
               event_data: %{"reason" => reason}
             })

    stored = Repo.get!(Event, event.uuid)
    assert stored.reject_reason == String.duplicate("щ", 255)
    assert stored.event_data["reason"] == reason
  end

  test "an open with a long user agent is stored, the whole text in event_data" do
    log = sent_log()

    agent = "Mozilla/5.0 " <> String.duplicate("щ", 300)

    assert {:ok, event} =
             Event.create_event(%{
               email_log_uuid: log.uuid,
               event_type: "open",
               user_agent: agent,
               event_data: %{"userAgent" => agent}
             })

    assert event.user_agent == String.slice(agent, 0, 255)
    assert event.event_data["userAgent"] == agent
  end
end
