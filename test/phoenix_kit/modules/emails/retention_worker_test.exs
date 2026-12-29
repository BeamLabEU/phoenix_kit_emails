defmodule PhoenixKit.Modules.Emails.RetentionWorkerTest do
  @moduledoc """
  The nightly retention run deletes nothing unless an admin ticked its switch.

  Two independent opt-ins, both off by default on every install: deleting old
  logs (with their events) and removing old stored bodies. The run is declared
  through `oban_crons/0`, so the switch the admin sees is the thing that runs.
  """

  use PhoenixKitEmails.DataCase, async: false

  import ExUnit.CaptureLog

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Modules.Emails.{Event, Log, RetentionWorker}
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKitEmails.Test.Repo

  setup do
    {:ok, _} = Emails.enable_system()
    {:ok, _} = Emails.set_retention_days(90)
    {:ok, _} = Emails.set_compress_after_days(30)
    :ok
  end

  defp log_sent(days_ago, attrs \\ %{}) do
    sent_at =
      UtilsDate.utc_now()
      |> DateTime.add(-days_ago * 86_400)
      |> DateTime.truncate(:second)

    {:ok, log} =
      %{
        message_id: "msg-#{System.unique_integer([:positive])}",
        to: "to@example.com",
        from: "from@example.com",
        subject: "s",
        provider: "aws_ses",
        status: "sent",
        body_full: "the body",
        sent_at: sent_at
      }
      |> Map.merge(attrs)
      |> Log.create_log()

    log
  end

  defp exists?(log), do: Repo.get(Log, log.uuid) != nil
  defp body(log), do: Repo.get!(Log, log.uuid).body_full

  test "is declared as a module cron, on a core queue" do
    assert {_cron, RetentionWorker} =
             Enum.find(Emails.oban_crons(), &match?({_, RetentionWorker}, &1))

    assert RetentionWorker.__opts__()[:queue] == :default
  end

  test "both switches are off on a fresh install" do
    refute Emails.auto_cleanup_enabled?()
    refute Emails.auto_body_removal_enabled?()
  end

  test "with both switches off, a run deletes and strips nothing" do
    old = log_sent(200)
    {:ok, _} = Event.create_event(%{email_log_uuid: old.uuid, event_type: "delivery"})
    mid = log_sent(60)

    assert :ok = RetentionWorker.perform(%Oban.Job{})

    assert exists?(old)
    assert Repo.aggregate(Event, :count) == 1
    assert body(mid) == "the body"
  end

  test "cleanup on: logs past the retention period go, with their events; younger stay" do
    {:ok, _} = Emails.set_auto_cleanup_enabled(true)
    old = log_sent(200)
    {:ok, _} = Event.create_event(%{email_log_uuid: old.uuid, event_type: "delivery"})
    young = log_sent(10)

    capture_log(fn -> assert :ok = RetentionWorker.perform(%Oban.Job{}) end)

    refute exists?(old)
    assert Repo.aggregate(Event, :count) == 0
    assert exists?(young)
    # Cleanup alone never strips the bodies of the logs it keeps.
    assert body(young) == "the body"
  end

  test "body removal is its own switch: bodies go, logs and error bodies stay" do
    {:ok, _} = Emails.set_save_body(true)
    {:ok, _} = Emails.set_auto_body_removal_enabled(true)
    old = log_sent(200)
    mid = log_sent(60)
    bounced = log_sent(60, %{status: "hard_bounced"})
    young = log_sent(10)

    capture_log(fn -> assert :ok = RetentionWorker.perform(%Oban.Job{}) end)

    # Cleanup is off: even the 200-day-old log stays, only its body goes.
    assert exists?(old)
    assert body(old) == nil
    assert body(mid) == nil
    assert body(bounced) == "the body"
    assert body(young) == "the body"
  end

  test "with Save Email Bodies off, a body-removal switch ticked earlier removes nothing" do
    # The page hides the switch while bodies are not saved; a deletion the
    # admin cannot see or untick must not run.
    {:ok, _} = Emails.set_save_body(true)
    {:ok, _} = Emails.set_auto_body_removal_enabled(true)
    {:ok, _} = Emails.set_save_body(false)
    old = log_sent(200)

    assert :ok = RetentionWorker.perform(%Oban.Job{})

    assert body(old) == "the body"
  end

  test "with the emails system off, a ticked switch does nothing" do
    {:ok, _} = Emails.set_auto_cleanup_enabled(true)
    {:ok, _} = Emails.set_auto_body_removal_enabled(true)
    old = log_sent(200)
    {:ok, _} = Emails.disable_system()

    assert :ok = RetentionWorker.perform(%Oban.Job{})

    assert exists?(old)
    assert body(old) == "the body"
  end

  test "archival on without a bucket pauses the automatic cleanup and says so" do
    {:ok, _} = Emails.set_auto_cleanup_enabled(true)
    {:ok, _} = Emails.set_s3_archival(true)
    old = log_sent(200)

    log = capture_log(fn -> assert :ok = RetentionWorker.perform(%Oban.Job{}) end)

    assert exists?(old)
    assert log =~ "automatic cleanup paused"
  end

  test "cleanup and body removal work in batches until done (manual buttons too)" do
    logs = for _ <- 1..5, do: log_sent(200)

    assert {5, nil} = Log.cleanup_old_logs(90, batch_size: 2)
    refute Enum.any?(logs, &exists?/1)

    bodies = for _ <- 1..5, do: log_sent(60)
    assert {5, nil} = Log.compress_old_bodies(30, batch_size: 2)
    assert Enum.all?(bodies, &(body(&1) == nil))
  end

  test "one bounded call stops after max_batches and leaves the rest" do
    for _ <- 1..5, do: log_sent(200)

    assert {4, nil} = Log.cleanup_old_logs(90, batch_size: 2, max_batches: 2)
    assert Repo.aggregate(Log, :count) == 1
  end

  test "compress_old_bodies clamps zero/negative days and no-ops on non-integers" do
    old = log_sent(10)

    # 0 clamps to the 1-day floor instead of raising FunctionClauseError (which
    # is what a settings row written directly as "0" did to the nightly worker).
    assert {1, nil} = Log.compress_old_bodies(0)
    assert body(old) == nil

    young = log_sent(0)
    assert {0, nil} = Log.compress_old_bodies(-5)
    assert body(young) == "the body"

    assert {0, nil} = Log.compress_old_bodies("not-a-number")
  end
end
