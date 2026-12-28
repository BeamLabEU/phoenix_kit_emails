defmodule PhoenixKit.Modules.Emails.QueueIntegrationSendTest do
  @moduledoc """
  A message sent through an explicitly chosen connection keeps that connection
  across the queue, and an enqueue that may have been written is never also
  sent inline.

  Before: the opts allowlist dropped `:integration_uuid`, so the job re-sent
  through `deliver_email/2` and the default connection; an `Oban.insert/1` that
  raised after its row was committed answered `:continue`, which core reads as
  "send it now" while the job sends it again.
  """
  use PhoenixKitEmails.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias PhoenixKit.Integrations
  alias PhoenixKit.Modules.Emails.Log
  alias PhoenixKit.Modules.Emails.Provider
  alias PhoenixKit.Modules.Emails.Queue
  alias PhoenixKit.Modules.Emails.SendJob
  alias PhoenixKit.Settings
  alias PhoenixKitEmails.Test.Repo
  alias Swoosh.Email

  defmodule InsertThenRaise do
    @moduledoc false
    # Writes the job, then fails the way a connection lost before the reply does.
    def insert(changeset) do
      {:ok, _job} = Oban.insert(changeset)
      raise DBConnection.ConnectionError, "connection closed after commit"
    end
  end

  defmodule ExitBeforeInsert do
    @moduledoc false
    # Fails before anything was written (a checkout timeout).
    def insert(_changeset), do: exit({:timeout, {DBConnection.Holder, :checkout, []}})
  end

  defmodule DatabaseDown do
    @moduledoc false
    # No connection to be had: the insert fails in the pool, and so does
    # every query after it.
    def insert(_changeset) do
      Repo.exit_on(:all)
      raise DBConnection.ConnectionError.exception("request dropped from queue", :queue_timeout)
    end
  end

  defmodule LostReply do
    @moduledoc false
    # The connection broke mid-insert and the jobs table cannot be read.
    def insert(_changeset) do
      Repo.exit_on(:all)
      raise DBConnection.ConnectionError, "connection closed"
    end
  end

  setup do
    start_supervised!({Oban, repo: Repo, testing: :manual, queues: [], plugins: false})

    app = PhoenixKit.Config.get_parent_app()
    original = Application.get_env(app, Oban)
    Application.put_env(app, Oban, queues: [emails: 5])

    on_exit(fn ->
      if original,
        do: Application.put_env(app, Oban, original),
        else: Application.delete_env(app, Oban)

      Application.delete_env(:phoenix_kit_emails, :queue_inserter)
    end)

    Settings.update_boolean_setting_with_module("email_enabled", true, "email_system")
    Settings.update_boolean_setting_with_module("email_queue_enabled", true, "email_system")
    :ok
  end

  defp email(log_uuid \\ nil) do
    email =
      Email.new()
      |> Email.to("ann@example.com")
      |> Email.from("noreply@example.com")
      |> Email.subject("Hi")
      |> Email.text_body("text")

    if log_uuid, do: Email.header(email, "X-PhoenixKit-Log-Id", log_uuid), else: email
  end

  defp queued_log do
    {:ok, log} =
      Log.create_log(%{
        message_id: "queued-#{System.unique_integer([:positive])}",
        to: "ann@example.com",
        from: "noreply@example.com",
        provider: "smtp",
        status: "queued"
      })

    log
  end

  defp send_jobs do
    Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(SendJob)))
  end

  defp job_for(log, opts) do
    %Oban.Job{
      attempt: 1,
      max_attempts: 5,
      args: %{
        "email" => Queue.serialize(email(log.uuid)),
        "opts" => Queue.serialize_opts_for_test(opts)
      }
    }
  end

  test "the provider tells core it keeps the chosen connection" do
    assert Provider.queues_integration_sends?() == true
  end

  test "a queued send carries the connection it was made through" do
    uuid = "019f0000-0000-7000-8000-000000000001"

    assert {:queued, _ref} =
             Queue.maybe_enqueue(email(), provider: "smtp", integration_uuid: uuid)

    assert [%Oban.Job{args: %{"opts" => %{"integration_uuid" => ^uuid}}}] = send_jobs()
  end

  test "the job sends on the chosen connection, not the default" do
    {:ok, %{uuid: uuid}} = Integrations.add_connection("smtp", "Chosen relay")
    # Connected, but its host is blank: only a send through THIS connection
    # answers with this error (the default path has no connection at all here).
    {:ok, _} = Integrations.save_setup(uuid, %{"status" => "connected", "username" => "u"})

    log = queued_log()

    capture_log(fn ->
      assert {:error, ~s({:incomplete_credentials, ["host"]})} =
               SendJob.perform(job_for(log, integration_uuid: uuid))
    end)
  end

  test "a deleted connection fails the job and closes the row, with no default fallback" do
    {:ok, %{uuid: uuid}} = Integrations.add_connection("smtp", "Gone relay")
    :ok = Integrations.remove_connection(uuid)

    log = queued_log()

    capture_log(fn ->
      assert SendJob.perform(job_for(log, integration_uuid: uuid)) == {:cancel, :deleted}
    end)

    assert %Log{status: "failed", error_message: message} = Repo.get!(Log, log.uuid)
    assert message =~ "no longer exists"
  end

  test "an error before the send closes a still-queued row on the last attempt" do
    {:ok, %{uuid: uuid}} = Integrations.add_connection("smtp", "Half set up")
    {:ok, _} = Integrations.save_setup(uuid, %{"status" => "connected", "username" => "u"})

    log = queued_log()
    job = %{job_for(log, integration_uuid: uuid) | attempt: 5}

    capture_log(fn -> assert {:error, _} = SendJob.perform(job) end)

    assert %Log{status: "failed"} = Repo.get!(Log, log.uuid)
  end

  test "an insert that raised after writing the job is not also sent inline" do
    Application.put_env(:phoenix_kit_emails, :queue_inserter, InsertThenRaise)

    capture_log(fn ->
      assert {:queued, _ref} = Queue.maybe_enqueue(email(), [])
    end)

    assert [%Oban.Job{}] = send_jobs()
  end

  test "an insert that failed before writing anything still sends inline" do
    Application.put_env(:phoenix_kit_emails, :queue_inserter, ExitBeforeInsert)

    capture_log(fn ->
      assert Queue.maybe_enqueue(email(), []) == :continue
    end)

    assert send_jobs() == []
  end

  test "with the database down the message is sent inline, not reported as queued" do
    Application.put_env(:phoenix_kit_emails, :queue_inserter, DatabaseDown)

    capture_log(fn -> assert Queue.maybe_enqueue(email(), []) == :continue end)
  after
    Repo.exit_on(nil)
  end

  test "a lost reply that cannot be checked is not sent inline" do
    Application.put_env(:phoenix_kit_emails, :queue_inserter, LostReply)

    capture_log(fn -> assert {:queued, "job-ref-" <> _} = Queue.maybe_enqueue(email(), []) end)
  after
    Repo.exit_on(nil)
  end
end
