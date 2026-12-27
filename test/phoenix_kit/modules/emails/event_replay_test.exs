defmodule PhoenixKit.Modules.Emails.EventReplayTest do
  @moduledoc """
  What a notice that arrives late, or a second time, does to a log and to a
  newsletter broadcast's counters, on the SQS path and on the SNS webhook
  path. Both happen in normal running: SQS delivers at least once, a manual
  sync replays the dead letter queue, and the Brevo poller re-reads
  yesterday's events on every cycle.
  """
  use PhoenixKitEmails.DataCase, async: false

  alias PhoenixKit.ModuleRegistry
  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.Event
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.RateLimiter
  alias PhoenixKit.Modules.Emails.SQSProcessor
  alias PhoenixKitEmails.Test.Repo

  defmodule Newsletters do
    @moduledoc false
    # The functions of phoenix_kit_newsletters that the processor calls. The
    # real `increment_broadcast_counter/2` is a bare `inc` on the broadcast.
    def module_key, do: "newsletters"
    def find_delivery_by_message_id(message_id), do: %{broadcast_uuid: message_id}
    def update_delivery_status(_delivery, _status, _attrs), do: :ok
    def increment_broadcast_counter(_broadcast_uuid, field), do: send(self(), {:counted, field})
  end

  setup do
    {:ok, _} = Emails.enable_system()
    Emails.set_ses_events(true)
    :ok
  end

  defp message_id, do: "replay-#{System.unique_integer([:positive, :monotonic])}"

  defp log_with(message_id, attrs \\ %{}) do
    {:ok, log} =
      Log.create_log(
        Map.merge(
          %{
            message_id: message_id,
            to: "someone@example.com",
            from: "sender@example.com",
            provider: "aws_ses",
            status: "sent"
          },
          attrs
        )
      )

    log
  end

  defp event(type, message_id, section, data) do
    %{"eventType" => type, "mail" => %{"messageId" => message_id}, section => data}
  end

  defp delivery(message_id, at \\ "2026-07-12T10:00:00.000Z"),
    do: event("Delivery", message_id, "delivery", %{"timestamp" => at})

  defp open(message_id, at),
    do: event("Open", message_id, "open", %{"timestamp" => at, "ipAddress" => "192.0.2.1"})

  defp click(message_id, at) do
    event("Click", message_id, "click", %{"timestamp" => at, "link" => "https://example.com/a"})
  end

  defp bounce(message_id) do
    event("Bounce", message_id, "bounce", %{
      "bounceType" => "Permanent",
      "bouncedRecipients" => [%{"emailAddress" => "someone@example.com"}],
      "timestamp" => "2026-07-12T10:00:00.000Z"
    })
  end

  defp complaint(message_id) do
    event("Complaint", message_id, "complaint", %{
      "complainedRecipients" => [%{"emailAddress" => "someone@example.com"}],
      "complaintFeedbackType" => "abuse",
      "timestamp" => "2026-07-12T11:00:00.000Z"
    })
  end

  defp reload(log), do: Repo.get!(Log, log.uuid)

  defp events_of(log, type) do
    Enum.filter(Event.for_email_log(log.uuid), &(&1.event_type == type))
  end

  defp counted do
    receive do
      {:counted, field} -> [field | counted()]
    after
      0 -> []
    end
  end

  describe "a Delivery notice on the SQS path" do
    test "moves a sent log to delivered" do
      id = message_id()
      log = log_with(id)

      assert {:ok, _} = SQSProcessor.process_email_event(delivery(id))

      assert %{status: "delivered", delivered_at: ~U[2026-07-12 10:00:00Z]} = reload(log)
    end

    for status <- ~w(opened clicked complaint hard_bounced soft_bounced rejected failed) do
      test "does not take a log at #{status} back to delivered" do
        id = message_id()
        log = log_with(id, %{status: unquote(status)})

        assert {:ok, _} = SQSProcessor.process_email_event(delivery(id))

        # The time of delivery is still worth keeping.
        assert %{status: unquote(status), delivered_at: ~U[2026-07-12 10:00:00Z]} = reload(log)
      end
    end

    test "seen again after an open leaves the log opened and its delivery time alone" do
      id = message_id()
      log = log_with(id)

      assert {:ok, _} = SQSProcessor.process_email_event(delivery(id))
      assert {:ok, _} = SQSProcessor.process_email_event(open(id, "2026-07-12T12:00:00.000Z"))
      assert {:ok, _} = SQSProcessor.process_email_event(delivery(id, "2026-07-13T09:00:00.000Z"))

      assert %{status: "opened", delivered_at: ~U[2026-07-12 10:00:00Z]} = reload(log)
    end
  end

  describe "Log.mark_as_delivered/2" do
    test "keeps a complaint a complaint" do
      log = log_with(message_id(), %{status: "complaint"})

      assert {:ok, %{status: "complaint"}} = Log.mark_as_delivered(log)
    end

    test "moves a delayed log to delivered" do
      log = log_with(message_id(), %{status: "delayed"})

      assert {:ok, %{status: "delivered"}} = Log.mark_as_delivered(log)
    end
  end

  # Only one event row is kept per log and type, so a hard bounce after a soft
  # one leaves the soft one's row: the hard notice has to be known by itself.
  describe "a hard bounce after a soft one, seen again" do
    for path <- [:sqs, :webhook] do
      test "does not put back an address an admin unblocked (#{path})" do
        process =
          case unquote(path) do
            :sqs -> &SQSProcessor.process_email_event/1
            :webhook -> &Emails.process_webhook_event/1
          end

        id = message_id()
        log = log_with(id)

        soft =
          event("Bounce", id, "bounce", %{
            "bounceType" => "Transient",
            "bouncedRecipients" => [%{"emailAddress" => "someone@example.com"}],
            "timestamp" => "2026-07-12T09:00:00.000Z"
          })

        assert {:ok, _} = process.(soft)
        refute RateLimiter.is_blocked?("someone@example.com")

        assert {:ok, _} = process.(bounce(id))
        assert RateLimiter.is_blocked?("someone@example.com")

        RateLimiter.remove_from_blocklist("someone@example.com")
        assert {:ok, _} = process.(bounce(id))
        refute RateLimiter.is_blocked?("someone@example.com")

        # The soft bounce's own row is still the one that is kept.
        assert [%{event_data: data}] = events_of(log, "bounce")
        assert (data["bounce"] || data)["bounceType"] == "Transient"

        # A later hard bounce of the same message is new.
        again = put_in(bounce(id), ["bounce", "timestamp"], "2026-07-13T10:00:00.000Z")
        assert {:ok, _} = process.(again)
        assert RateLimiter.is_blocked?("someone@example.com")
      end
    end
  end

  describe "a Bounce notice on the SQS path" do
    defp soft_bounce(message_id) do
      event("Bounce", message_id, "bounce", %{
        "bounceType" => "Transient",
        "bouncedRecipients" => [%{"emailAddress" => "someone@example.com"}],
        "timestamp" => "2026-07-12T12:00:00.000Z"
      })
    end

    test "a soft bounce after a complaint leaves the log at complaint" do
      id = message_id()
      log = log_with(id, %{status: "complaint", error_message: "Spam complaint: abuse"})

      assert {:ok, _} = SQSProcessor.process_email_event(soft_bounce(id))

      assert %{status: "complaint", error_message: "Spam complaint: abuse"} = reload(log)
    end

    test "a soft bounce after a hard one leaves it hard, and the first bounce time stays" do
      id = message_id()
      first = ~U[2026-07-01 08:00:00Z]
      log = log_with(id, %{status: "hard_bounced", bounced_at: first})

      assert {:ok, _} = SQSProcessor.process_email_event(soft_bounce(id))

      assert %{status: "hard_bounced", bounced_at: ^first} = reload(log)
    end

    test "a hard bounce after a soft one moves the log to hard_bounced" do
      id = message_id()
      log = log_with(id, %{status: "soft_bounced"})

      assert {:ok, _} = SQSProcessor.process_email_event(bounce(id))

      assert %{status: "hard_bounced"} = reload(log)
    end
  end

  describe "Log.bounce_changes/2" do
    test "keeps complaint and hard_bounced, and the first bounced_at" do
      at = ~U[2026-07-12 10:00:00Z]
      changes = %{status: "soft_bounced", bounced_at: at, error_message: "x"}

      assert Log.bounce_changes(%Log{status: "complaint"}, changes) == %{bounced_at: at}
      assert Log.bounce_changes(%Log{status: "hard_bounced", bounced_at: at}, changes) == %{}
      assert Log.bounce_changes(%Log{status: "delivered"}, changes) == changes
      assert Log.bounce_changes(%Log{status: "soft_bounced"}, %{status: "bounced"}) == %{}
    end
  end

  describe "the SNS webhook path" do
    test "an open is stored once, at the time SES gives" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(open(id, "2026-07-12T12:00:00.000Z"))

      assert [%{occurred_at: ~U[2026-07-12 12:00:00Z]}] = events_of(log, "open")
      assert %{status: "opened", opened_at: ~U[2026-07-12 12:00:00Z]} = reload(log)
    end

    test "a click is stored once and moves the log to clicked" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(click(id, "2026-07-12T12:30:00.000Z"))

      assert [%{link_url: "https://example.com/a"}] = events_of(log, "click")
      assert %{status: "clicked", clicked_at: ~U[2026-07-12 12:30:00Z]} = reload(log)
    end

    test "an open of a bounced mail is recorded without changing the status" do
      id = message_id()
      log = log_with(id, %{status: "hard_bounced"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(open(id, "2026-07-12T12:00:00.000Z"))

      assert %{status: "hard_bounced", opened_at: ~U[2026-07-12 12:00:00Z]} = reload(log)
    end

    test "a bounce moves the log to hard_bounced and is stored once" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(bounce(id))

      assert %{status: "hard_bounced", bounced_at: %DateTime{}} = reload(log)
      assert [_one] = events_of(log, "bounce")
    end

    test "a soft bounce after a complaint leaves the log at complaint" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(complaint(id))

      soft =
        event("Bounce", id, "bounce", %{
          "bounceType" => "Transient",
          "bouncedRecipients" => [%{"emailAddress" => "someone@example.com"}],
          "timestamp" => "2026-07-12T12:00:00.000Z"
        })

      assert {:ok, %Event{}} = Emails.process_webhook_event(soft)

      assert %{status: "complaint"} = reload(log)
      assert [_one] = events_of(log, "bounce")
    end

    test "a complaint moves the log to complaint" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(complaint(id))

      assert %{
               status: "complaint",
               complained_at: ~U[2026-07-12 11:00:00Z],
               error_message: "Spam complaint: abuse"
             } = reload(log)
    end

    test "a reject moves the log to rejected" do
      id = message_id()
      log = log_with(id)

      assert {:ok, %Event{}} =
               Emails.process_webhook_event(
                 event("Reject", id, "reject", %{"reason" => "Bad content"})
               )

      assert %{status: "rejected", error_message: "Email rejected by SES: Bad content"} =
               reload(log)

      refute is_nil(reload(log).rejected_at)
    end

    test "a rendering failure moves the log to failed" do
      id = message_id()
      log = log_with(id)

      failure = %{"errorMessage" => "missing name", "templateName" => "welcome"}

      assert {:ok, %Event{}} =
               Emails.process_webhook_event(event("Rendering Failure", id, "failure", failure))

      assert %{
               status: "failed",
               error_message: "Template rendering failed: missing name (template: welcome)"
             } = reload(log)
    end

    test "a delay marks a sent log delayed, and leaves a delivered one delivered" do
      sent_id = message_id()
      sent = log_with(sent_id)
      delivered_id = message_id()
      delivered = log_with(delivered_id, %{status: "delivered"})

      delay = fn id ->
        event("DeliveryDelay", id, "deliveryDelay", %{"delayType" => "General"})
      end

      assert {:ok, %Event{}} = Emails.process_webhook_event(delay.(sent_id))
      assert {:ok, %Event{}} = Emails.process_webhook_event(delay.(delivered_id))

      assert %{status: "delayed"} = reload(sent)
      assert %{status: "delivered"} = reload(delivered)
    end

    test "a late delivery notice does not take a complaint back to delivered" do
      id = message_id()
      log = log_with(id, %{status: "delivered"})

      assert {:ok, %Event{}} = Emails.process_webhook_event(complaint(id))
      assert {:ok, %Event{}} = Emails.process_webhook_event(delivery(id))

      assert %{status: "complaint"} = reload(log)
    end
  end

  describe "a database failure half way through a webhook notice" do
    # The webhook answers 503 and SNS delivers the notice again. The event row
    # is written before the log: kept on its own, it made the retry a replay.
    test "leaves nothing behind, so the retry updates the log and blocklists" do
      id = message_id()
      log = log_with(id)

      Repo.exit_on(:update)
      assert catch_exit(Emails.process_webhook_event(bounce(id))) == :noproc
      Repo.exit_on(nil)

      assert events_of(log, "bounce") == []

      assert {:ok, %Event{}} = Emails.process_webhook_event(bounce(id))
      assert %{status: "hard_bounced"} = reload(log)
      assert RateLimiter.is_blocked?("someone@example.com")
    end
  end

  describe "placeholder logs for a notice about an unknown message" do
    for {name, build} <- [
          {"complaint", quote(do: &complaint/1)},
          {"reject", quote(do: &event("Reject", &1, "reject", %{"reason" => "Bad content"}))},
          {"rendering failure",
           quote(do: &event("Rendering Failure", &1, "failure", %{"errorMessage" => "x"}))}
        ] do
      test "a #{name} creates none while the setting is off" do
        {:ok, _} = Emails.set_placeholder_logs(false)
        id = message_id()

        assert {:error, :email_log_not_found} =
                 SQSProcessor.process_email_event(unquote(build).(id))

        assert Repo.get_by(Log, message_id: id) == nil
      end
    end

    test "a complaint creates one while the setting is on" do
      {:ok, _} = Emails.set_placeholder_logs(true)
      id = message_id()

      assert {:ok, %{created_placeholder: true}} =
               SQSProcessor.process_email_event(complaint(id))

      assert %{status: "complaint"} = Repo.get_by(Log, message_id: id)
    end
  end

  describe "a newsletter broadcast's counters" do
    setup do
      unless Process.whereis(ModuleRegistry), do: start_supervised!(ModuleRegistry)
      :ok = ModuleRegistry.register(Newsletters)

      on_exit(fn ->
        if Process.whereis(ModuleRegistry), do: ModuleRegistry.unregister(Newsletters)
      end)

      :ok
    end

    test "a delivery notice counts once, however often it is processed" do
      id = message_id()
      log_with(id)

      for _ <- 1..3, do: assert({:ok, _} = SQSProcessor.process_email_event(delivery(id)))

      assert counted() == [:delivered_count]
    end

    test "only a recipient's first open counts" do
      id = message_id()
      log_with(id, %{status: "delivered"})

      assert {:ok, _} = SQSProcessor.process_email_event(open(id, "2026-07-12T12:00:00.000Z"))
      # The same notice again, then a second open.
      assert {:ok, _} = SQSProcessor.process_email_event(open(id, "2026-07-12T12:00:00.000Z"))
      assert {:ok, _} = SQSProcessor.process_email_event(open(id, "2026-07-12T15:00:00.000Z"))

      assert counted() == [:opened_count]
    end

    test "a bounce notice counts once, however often it is processed" do
      id = message_id()
      log_with(id)

      for _ <- 1..2, do: assert({:ok, _} = SQSProcessor.process_email_event(bounce(id)))

      assert counted() == [:bounced_count]
    end

    # A Brevo-only site can have SES events off; no event rows are stored then,
    # for any provider.
    test "count once each with event recording off" do
      Emails.set_ses_events(false)
      id = message_id()
      log_with(id)

      for _ <- 1..2 do
        assert {:ok, _} = SQSProcessor.process_email_event(delivery(id))
        assert {:ok, _} = SQSProcessor.process_email_event(open(id, "2026-07-12T12:00:00.000Z"))
      end

      assert counted() == [:delivered_count, :opened_count]

      bounced_id = message_id()
      log_with(bounced_id)

      for _ <- 1..2, do: assert({:ok, _} = SQSProcessor.process_email_event(bounce(bounced_id)))

      assert counted() == [:bounced_count]
    end
  end
end
