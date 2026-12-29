defmodule PhoenixKit.Modules.Emails.Web.BlocklistImportTest do
  @moduledoc """
  The blocklist's CSV import: a line it cannot read is skipped and counted,
  never imported as something else (an expiry that did not parse used to
  become a permanent block), and the module's own exports import back.
  """
  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.Web.Blocklist
  alias PhoenixKitEmails.Test.Repo

  defp entry(email) do
    case RateLimiter.list_blocklist(%{search: email, include_expired: true}) do
      [entry] -> entry
      [] -> nil
    end
  end

  test "the documented layouts import: two columns, and three with a date or nothing" do
    csv = """
    email,reason,expires_at
    a@example.com,spam
    b@example.com,spam,2099-12-31
    c@example.com,spam,
    """

    assert {:ok, 3, 0} = Blocklist.import_blocklist_csv(csv)

    assert %{reason: "spam", expires_at: nil} = entry("a@example.com")
    assert %{expires_at: ~U[2099-12-31 23:59:59Z]} = entry("b@example.com")
    assert %{expires_at: nil} = entry("c@example.com")
  end

  test "an expiry that is not a date skips the line instead of blocking for ever" do
    :ok =
      RateLimiter.add_to_blocklist("temp@example.com", "manual_block",
        expires_at: ~U[2099-01-01 00:00:00Z]
      )

    csv = """
    temp@example.com,manual_block,31/12/2099
    new@example.com,manual_block,next week
    ok@example.com,manual_block
    """

    assert {:ok, 1, 2} = Blocklist.import_blocklist_csv(csv)

    # The temporary block is still temporary.
    assert %{expires_at: ~U[2099-01-01 00:00:00Z]} = entry("temp@example.com")
    assert entry("new@example.com") == nil
    assert %{expires_at: nil} = entry("ok@example.com")
  end

  test "lines with the wrong number of columns or an invalid address are counted as skipped" do
    csv = """
    only-an-address@example.com
    not-an-address,spam
    fine@example.com,spam
    a@example.com,spam,2099-12-31,extra
    """

    assert {:ok, 1, 3} = Blocklist.import_blocklist_csv(csv)
    assert entry("fine@example.com")
  end

  test "the export controller's file imports back, by its header" do
    csv = """
    Email,Reason,Expires At,Blocked At,User UUID
    perm@example.com,hard_bounce,,2026-07-12T10:00:00Z,
    temp@example.com,manual_block,2099-06-30T12:00:00Z,2026-07-12T10:00:00Z,
    """

    assert {:ok, 2, 0} = Blocklist.import_blocklist_csv(csv)

    assert %{reason: "hard_bounce", expires_at: nil} = entry("perm@example.com")

    assert %{reason: "manual_block", expires_at: ~U[2099-06-30 12:00:00Z]} =
             entry("temp@example.com")
  end

  test "the page's own former export layout imports back, by its header" do
    csv = """
    email,reason,added_at,expires_at
    perm@example.com,complaint,2026-07-12,
    temp@example.com,manual_block,2026-07-12,2099-06-30
    """

    assert {:ok, 2, 0} = Blocklist.import_blocklist_csv(csv)

    assert %{reason: "complaint", expires_at: nil} = entry("perm@example.com")
    assert %{expires_at: ~U[2099-06-30 23:59:59Z]} = entry("temp@example.com")
  end

  test "quoted cells are read, and a line with broken quoting is only skipped" do
    csv = """
    Email,Reason,Expires At,Blocked At,User UUID
    quoted@example.com,"spam, reported ""twice\""",2099-06-30,2026-07-12T10:00:00Z,
    broken@example.com,"spam,,2026-07-12T10:00:00Z,
    after@example.com,spam,,2026-07-12T10:00:00Z,
    """

    assert {:ok, 2, 1} = Blocklist.import_blocklist_csv(csv)

    assert %{reason: ~s(spam, reported "twice"), expires_at: ~U[2099-06-30 23:59:59Z]} =
             entry("quoted@example.com")

    assert entry("broken@example.com") == nil
    assert entry("after@example.com")
  end

  test "a byte order mark does not hide the header" do
    csv =
      "\uFEFFemail,reason,added_at,expires_at\r\nbom@example.com,spam,2026-07-12,2099-06-30\r\n"

    assert {:ok, 1, 0} = Blocklist.import_blocklist_csv(csv)
    assert %{expires_at: ~U[2099-06-30 23:59:59Z]} = entry("bom@example.com")
  end

  test "the import_csv event reports skipped lines as a warning, not as a success" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        flash: %{},
        show_import_form: true,
        search_term: "",
        reason_filter: "",
        status_filter: "all",
        sort_by: :inserted_at,
        sort_dir: :desc,
        page: 1,
        per_page: 25
      }
    }

    csv = "good@example.com,spam\nbad@example.com,spam,someday\n"

    assert {:noreply, socket} =
             Blocklist.handle_event("import_csv", %{"csv_content" => csv}, socket)

    assert socket.assigns.flash["warning"] =~ "skipped 1"
    refute Map.has_key?(socket.assigns.flash, "info")
  end

  test "an import that raised logs no address, from the text or from a call's arguments" do
    on_exit(fn -> Repo.run_on(nil, nil) end)

    for fail <- [
          fn -> raise ArgumentError, "cannot store zz9@example.com" end,
          fn -> List.first(Process.get(:unset, %{email: "zz9@example.com"})) end
        ] do
      Repo.run_on(:insert, fail)

      lines =
        capture_log([metadata: :all], fn ->
          assert Blocklist.import_blocklist_csv("a@example.com,spam") ==
                   {:error, "Invalid CSV format"}
        end)

      Repo.run_on(nil, nil)

      assert lines =~ "Blocklist CSV import failed"
      refute lines =~ "zz9"
    end
  end
end
