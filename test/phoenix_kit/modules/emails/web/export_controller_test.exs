defmodule PhoenixKit.Modules.Emails.Web.ExportControllerTest do
  @moduledoc """
  The export actions, called the way the router calls them (the admin and
  module gates are plugs in front of them; these tests are about what the
  actions write).
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.Web.Blocklist
  alias PhoenixKit.Modules.Emails.Web.ExportController
  alias PhoenixKit.Modules.Emails.Web.Metrics

  setup do
    {:ok, _} = Emails.enable_system()
    Emails.set_ses_events(true)
    :ok
  end

  defp conn, do: Plug.Test.conn(:get, "/")

  defp log_with(attrs) do
    {:ok, log} =
      Log.create_log(
        Map.merge(
          %{
            message_id: "export-#{System.unique_integer([:positive, :monotonic])}",
            to: "someone@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent",
            sent_at: DateTime.utc_now()
          },
          attrs
        )
      )

    log
  end

  defp query_of(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  describe "export_email_details/2" do
    test "the CSV of an email that has events carries each event's data as JSON" do
      log = log_with(%{})

      {:ok, %Event{}} =
        Event.create_event(%{
          email_log_uuid: log.uuid,
          event_type: "delivery",
          occurred_at: ~U[2026-07-12 10:00:00Z],
          event_data: %{"smtpResponse" => "250 OK", "recipients" => ["someone@example.com"]}
        })

      # A map in a cell used to raise (no String.Chars for a map): a 500.
      conn = ExportController.export_email_details(conn(), %{"id" => log.uuid, "format" => "csv"})

      assert conn.status == 200
      assert conn.resp_body =~ "EVENTS"
      assert conn.resp_body =~ "delivery,2026-07-12T10:00:00Z,"
      # Quoted as one cell, the quotes inside it doubled.
      assert conn.resp_body =~ ~s(""smtpResponse"":""250 OK"")
    end

    test "an event without data leaves its cell empty" do
      log = log_with(%{})

      {:ok, %Event{}} =
        Event.create_event(%{
          email_log_uuid: log.uuid,
          event_type: "send",
          occurred_at: ~U[2026-07-12 10:00:00Z]
        })

      conn = ExportController.export_email_details(conn(), %{"id" => log.uuid, "format" => "csv"})

      assert conn.status == 200
      assert conn.resp_body |> String.split("\n") |> List.last() == "send,2026-07-12T10:00:00Z,"
    end
  end

  describe "export_logs/2" do
    setup do
      log_with(%{
        subject: "Marketing mail",
        template_name: "promo",
        message_tags: %{"category" => "marketing", "source_module" => "newsletters"}
      })

      log_with(%{
        subject: "System mail",
        template_name: "magic_link",
        message_tags: %{"category" => "system", "source_module" => "users"}
      })

      :ok
    end

    for {param, value} <- [
          {"category", "marketing"},
          {"source_module", "newsletters"},
          {"template_name", "promo"}
        ] do
      test "?#{param} narrows the export as it narrows the list" do
        conn =
          ExportController.export_logs(conn(), %{
            "format" => "csv",
            unquote(param) => unquote(value)
          })

        assert conn.status == 200
        assert conn.resp_body =~ "Marketing mail"
        refute conn.resp_body =~ "System mail"
      end
    end

    test "the JSON export carries the exported columns, not the stored body or headers" do
      log_with(%{
        subject: "Body mail",
        body_full: "<p>SECRET BODY</p>",
        headers: %{"X-Secret" => "SECRET HEADER"}
      })

      conn = ExportController.export_logs(conn(), %{"format" => "json"})

      assert conn.status == 200
      refute conn.resp_body =~ "SECRET BODY"
      refute conn.resp_body =~ "SECRET HEADER"

      rows = JSON.decode!(conn.resp_body)
      assert row = Enum.find(rows, &(&1["subject"] == "Body mail"))
      refute Map.has_key?(row, "body_full")
      refute Map.has_key?(row, "headers")
      assert row["status"] == "sent"
    end

    test "an export cut by the row cap says so in its headers" do
      Application.put_env(:phoenix_kit_emails, :logs_export_limit, 1)
      on_exit(fn -> Application.delete_env(:phoenix_kit_emails, :logs_export_limit) end)

      conn = ExportController.export_logs(conn(), %{"format" => "csv"})

      assert conn.status == 200
      assert Plug.Conn.get_resp_header(conn, "x-export-truncated") == ["true"]
      assert Plug.Conn.get_resp_header(conn, "x-export-limit") == ["1"]
      # A browser download shows the name, not the headers.
      assert [disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      assert disposition =~ "_newest_1_only.csv"
      # header line + one row
      assert conn.resp_body |> String.trim() |> String.split("\n") |> length() == 2
    end

    test "an export under the cap is not marked" do
      conn = ExportController.export_logs(conn(), %{"format" => "csv"})
      assert Plug.Conn.get_resp_header(conn, "x-export-truncated") == []
      assert [disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      refute disposition =~ "_only"
    end
  end

  describe "export_blocklist/2" do
    setup do
      :ok = RateLimiter.add_to_blocklist("one@example.com", "manual_block")
      :ok = RateLimiter.add_to_blocklist("two@example.com", "manual_block")
      :ok
    end

    test "the page's Export link downloads the whole list" do
      assert Blocklist.export_url() == Emails.Paths.export_blocklist("csv")

      conn = ExportController.export_blocklist(conn(), %{"format" => "csv"})

      assert conn.resp_body =~ "one@example.com"
      assert conn.resp_body =~ "two@example.com"
    end

    test "the Export link carries the page's search, reason and status filters" do
      :ok = RateLimiter.add_to_blocklist("bounced@example.com", "hard_bounce")

      :ok =
        RateLimiter.add_to_blocklist(
          "gone@example.com",
          "manual_block",
          expires_at: DateTime.add(DateTime.utc_now(), -3600)
        )

      export = fn filters ->
        url = Blocklist.export_url(filters)
        params = url |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()
        ExportController.export_blocklist(conn(), Map.put(params, "format", "csv")).resp_body
      end

      by_reason = export.(%{search_term: "", reason_filter: "hard_bounce", status_filter: "all"})
      assert by_reason =~ "bounced@example.com"
      refute by_reason =~ "one@example.com"

      searched = export.(%{search_term: "two", reason_filter: "", status_filter: "all"})
      assert searched =~ "two@example.com"
      refute searched =~ "one@example.com"

      # "Active Only" (status all) leaves the expired block out; Include
      # Expired takes it in, as the page does.
      refute export.(%{search_term: "", reason_filter: "", status_filter: "all"}) =~
               "gone@example.com"

      assert export.(%{search_term: "", reason_filter: "", status_filter: "expired"}) =~
               "gone@example.com"
    end

    test "the Export Selected link downloads the selection only" do
      url = Blocklist.export_url(["two@example.com"])
      assert String.starts_with?(url, Emails.Paths.export_blocklist("csv") <> "?")

      conn = ExportController.export_blocklist(conn(), Map.put(query_of(url), "format", "csv"))

      assert conn.status == 200
      assert conn.resp_body =~ "two@example.com"
      refute conn.resp_body =~ "one@example.com"
    end
  end

  describe "export_metrics/2 and the dashboard's Export links" do
    test "a named period goes into the link and the file name" do
      url = Metrics.export_url(%{period: :last_7_days, start_date: nil, end_date: nil}, "csv")
      assert String.starts_with?(url, Emails.Paths.export_metrics("csv") <> "?")
      assert query_of(url) == %{"period" => "last_7_days"}

      conn = ExportController.export_metrics(conn(), Map.put(query_of(url), "format", "csv"))

      assert conn.status == 200
      assert [disposition] = Plug.Conn.get_resp_header(conn, "content-disposition")
      assert disposition =~ "email_metrics_last_7_days_"
    end

    test "a custom range goes into the link, and the export is of that range" do
      old = DateTime.add(DateTime.utc_now(), -200 * 86_400)
      log_with(%{status: "delivered", sent_at: old})
      day = DateTime.to_date(old)

      url = Metrics.export_url(%{period: :custom, start_date: day, end_date: day}, "json")
      assert query_of(url) == %{"from" => Date.to_iso8601(day), "to" => Date.to_iso8601(day)}

      conn = ExportController.export_metrics(conn(), Map.put(query_of(url), "format", "json"))

      assert conn.status == 200
      # Outside every named period (200 days back): only the range finds it.
      assert %{"avg_open_rate" => _} = body = JSON.decode!(conn.resp_body)
      assert body["daily_stats"] |> List.wrap() |> length() == 1
    end
  end

  describe "csv formula injection" do
    test "export_logs prefixes a subject that starts like a formula" do
      log_with(%{subject: "=cmd|'/c calc'!A0"})

      conn = ExportController.export_logs(conn(), %{"format" => "csv"})

      assert conn.status == 200
      assert conn.resp_body =~ "'=cmd|"
      refute conn.resp_body =~ ",=cmd|"
    end

    test "export_blocklist prefixes a reason that starts like a formula" do
      :ok = RateLimiter.add_to_blocklist("formula@example.com", "=1+1")

      conn = ExportController.export_blocklist(conn(), %{"format" => "csv"})

      assert conn.status == 200
      assert conn.resp_body =~ "'=1+1"
      refute conn.resp_body =~ ",=1+1"
    end

    test "an ordinary subject is left untouched" do
      log_with(%{subject: "quarterly report"})

      conn = ExportController.export_logs(conn(), %{"format" => "csv"})

      assert conn.resp_body =~ "quarterly report"
      refute conn.resp_body =~ "'quarterly"
    end
  end
end
