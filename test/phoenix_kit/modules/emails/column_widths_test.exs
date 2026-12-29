defmodule PhoenixKit.Modules.Emails.ColumnWidthsTest do
  @moduledoc """
  Values longer than their columns: the database would refuse the write, and an
  email with a long subject went out unlogged and untracked. Texts and names
  are cut; an id is refused, since a shortened one would never be found again.
  """
  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Interceptor
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.SQSProcessor
  alias PhoenixKit.Modules.Emails.Web.Blocklist
  alias PhoenixKitEmails.Test.Repo

  @long String.duplicate("a", 300)
  @long_address String.duplicate("a", 250) <> "@example.com"

  defp log_attrs(extra) do
    Map.merge(
      %{
        message_id: "widths-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "aws_ses",
        status: "sent"
      },
      extra
    )
  end

  test "a long subject and long names are cut, and the email is logged" do
    subject = String.duplicate("ж", 300)

    assert {:ok, log} =
             Log.create_log(
               log_attrs(%{
                 subject: subject,
                 to: @long_address,
                 from: @long_address,
                 template_name: @long,
                 campaign_id: @long,
                 provider: @long,
                 locale: "zh-Hant-TW-x-private"
               })
             )

    stored = Repo.get!(Log, log.uuid)
    assert stored.subject == String.duplicate("ж", 254) <> "…"

    for field <- [:to, :from, :template_name, :campaign_id, :provider] do
      assert String.length(Map.fetch!(stored, field)) == 255, "#{field}"
    end

    assert stored.locale == "zh-Hant-TW"
  end

  test "an id longer than its column is refused, not cut" do
    for field <- [:message_id, :aws_message_id, :configuration_set] do
      assert {:error, changeset} = Log.create_log(log_attrs(%{field => @long})), "#{field}"
      assert {_message, options} = changeset.errors[field]
      assert options[:validation] == :length
    end
  end

  test "an email with a long subject is tracked, and sent as it was" do
    {:ok, _} = Emails.enable_system()

    email =
      Swoosh.Email.new(
        to: "ann@example.com",
        from: "noreply@example.com",
        subject: @long,
        text_body: "hello"
      )

    tracked = Interceptor.intercept_before_send(email)

    assert tracked.subject == @long
    assert log_uuid = tracked.headers["X-PhoenixKit-Log-Id"]
    assert String.length(Repo.get!(Log, log_uuid).subject) == 255
  end

  test "an id the log cannot take after a send costs the id, not the status" do
    {:ok, _holder} = Log.create_log(log_attrs(%{aws_message_id: "0100-held"}))

    # Longer than the column, and held by another row already.
    for id <- [@long, "0100-held"] do
      {:ok, log} = Log.create_log(log_attrs(%{status: "queued"}))

      lines =
        capture_log([metadata: :all], fn ->
          assert {:ok, _} = Interceptor.update_after_send(log, %{"MessageId" => id})
        end)

      assert %{status: "sent", aws_message_id: nil, sent_at: %DateTime{}} =
               Repo.get!(Log, log.uuid)

      assert lines =~ "Message id not stored"
      refute lines =~ id
      assert Event.event_exists?(log.uuid, "send")
    end
  end

  # The column has two unique indexes and Postgres names whichever it checks
  # first: one the changeset does not declare raises instead of answering.
  test "every unique index on the provider message id is declared" do
    %{rows: rows} =
      Repo.query!("""
      SELECT indexname FROM pg_indexes
      WHERE tablename = 'phoenix_kit_email_logs'
        AND indexdef LIKE 'CREATE UNIQUE INDEX%(aws_message_id)%'
      """)

    declared =
      for %{field: :aws_message_id, constraint: name} <-
            Log.changeset(%Log{}, log_attrs(%{aws_message_id: "0100-any"})).constraints,
          do: name

    assert rows != []
    assert Enum.sort(declared) == Enum.sort(List.flatten(rows))
  end

  test "a send whose notice came first still gets its send event, once" do
    {:ok, log} = Log.create_log(log_attrs(%{status: "delivered"}))

    lines =
      capture_log([metadata: :all], fn ->
        assert {:ok, %{status: "delivered"}} = Interceptor.update_after_send(log, %{})
        assert {:ok, _} = Interceptor.update_after_send(Repo.get!(Log, log.uuid), %{})
      end)

    assert [_] = Event.for_email_log_by_type(log.uuid, "send")
    refute lines =~ "Event not recorded"
  end

  test "an update the queue path is refused is logged by its checks, not its values" do
    {:ok, _} = Emails.enable_system()
    at = "2026-07-12T12:00:00.000Z"

    notices = [
      {"Delivery", "delivery", %{"timestamp" => at, "smtpResponse" => "250 zz9SECRET"}},
      {"Open", "open", %{"timestamp" => at, "userAgent" => "zz9SECRET"}},
      {"Click", "click", %{"timestamp" => at, "link" => "https://example.com/zz9SECRET"}},
      {"DeliveryDelay", "deliveryDelay", %{"timestamp" => at, "delayType" => "zz9SECRET"}},
      {"Bounce", "bounce",
       %{
         "bounceType" => "Permanent",
         "bouncedRecipients" => [
           %{"emailAddress" => "ann@example.com", "diagnosticCode" => "zz9SECRET"}
         ]
       }}
    ]

    for {type, section, data} <- notices do
      {:ok, log} = Log.create_log(log_attrs(%{}))
      # A row every update of which is refused: a required field is blank.
      Repo.update_all(from(l in Log, where: l.uuid == ^log.uuid), set: [from: ""])

      notice = %{
        "eventType" => type,
        "mail" => %{"messageId" => log.message_id, "destination" => ["ann@example.com"]},
        section => data
      }

      lines = capture_log([metadata: :all], fn -> SQSProcessor.process_email_event(notice) end)

      assert lines =~ "Failed to update", type
      refute lines =~ "#Ecto.Changeset", type
      refute lines =~ "zz9SECRET", type
    end
  end

  test "the blocklist refuses an address or a reason longer than its column" do
    assert RateLimiter.add_to_blocklist(@long_address, "manual_block") == {:error, :too_long}
    assert RateLimiter.add_to_blocklist("ann@example.com", @long) == {:error, :too_long}
    refute RateLimiter.is_blocked?("ann@example.com")
  end

  test "the blocklist's form says what was too long" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, flash: %{}}}
    params = %{"email" => "ann@example.com", "reason" => @long}

    {:noreply, socket} = Blocklist.handle_event("add_block", params, socket)

    assert socket.assigns.flash["error"] =~ "longer than 255 characters"
  end

  test "an imported line that is too long is counted as skipped, the rest are imported" do
    csv = """
    ann@example.com,#{@long}
    bob@example.com,spam
    """

    assert {:ok, 1, 1} = Blocklist.import_blocklist_csv(csv)
    assert RateLimiter.is_blocked?("bob@example.com")
  end

  defp bounce(log, extra) do
    %{
      "eventType" => "Bounce",
      "mail" => %{"messageId" => log.message_id, "destination" => ["ann@example.com"]},
      "bounce" =>
        Map.merge(
          %{
            "bounceType" => "Permanent",
            "bouncedRecipients" => [%{"emailAddress" => "ann@example.com"}]
          },
          extra
        )
    }
  end

  test "a repeated notice with a NUL byte does not put a removed address back" do
    {:ok, _} = Emails.enable_system()
    {:ok, log} = Log.create_log(log_attrs(%{}))
    notice = bounce(log, %{"feedbackId" => "feed" <> <<0>>})

    assert {:ok, _} = SQSProcessor.process_email_event(notice)
    assert RateLimiter.is_blocked?("ann@example.com")
    :ok = RateLimiter.remove_from_blocklist("ann@example.com")

    assert {:ok, _} = SQSProcessor.process_email_event(notice)
    refute RateLimiter.is_blocked?("ann@example.com")
  end

  test "an event the queue path could not store leaves one line, without values" do
    {:ok, _} = Emails.enable_system()
    {:ok, log} = Log.create_log(log_attrs(%{}))
    level = Logger.level()
    Logger.configure(level: :info)

    on_exit(fn ->
      Logger.configure(level: level)
      Repo.run_on(nil, nil)
    end)

    Repo.run_on(:insert, fn ->
      {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)

      if Enum.any?(stack, &match?({PhoenixKit.Modules.Emails.Event, :insert_event, _, _}, &1)),
        do: Repo.query!("DELETE FROM phoenix_kit_email_logs WHERE uuid::text = $1", [log.uuid])
    end)

    lines =
      capture_log([metadata: :all], fn -> SQSProcessor.process_email_event(bounce(log, %{})) end)

    assert lines =~ "Event not recorded"
    refute lines =~ "Failed to create bounce event"
    refute lines =~ "#Ecto.Changeset"
  end
end
