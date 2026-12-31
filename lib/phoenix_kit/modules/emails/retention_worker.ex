defmodule PhoenixKit.Modules.Emails.RetentionWorker do
  @moduledoc """
  The nightly, opt-in half of email data retention.

  Declared through the module's `c:PhoenixKit.Module.oban_crons/0`, so
  `mix phoenix_kit.install` / `mix phoenix_kit.update` put it into the host's
  crontab (03:30, the core `default` queue).

  ## Nothing is deleted unless an admin ticked it

  Two switches, both **off by default on every install** and on upgrade:

    * `email_auto_cleanup_enabled` — delete logs (and, through the foreign key,
      their events) older than `email_retention_days`: what Run Cleanup Now does;
    * `email_auto_body_removal_enabled` — remove the stored full body of logs
      older than `email_compress_body` days, keeping failed, rejected, bounced and
      complaint bodies: what Remove Old Bodies Now does.

  They are independent: agreeing to drop 90-day-old logs is not agreeing to
  strip 30-day-old ones of their bodies. With the emails system off, the run does
  nothing.

  Body removal also needs `email_save_body` on. The settings page shows its
  switch only while bodies are saved, so with saving off a switch ticked
  earlier would delete where no admin can see or untick it: the run skips the
  step instead.

  ## Archival

  While S3 archival is on with a bucket set, cleanup only deletes rows archival
  has already shipped (`PhoenixKit.Modules.Emails.cleanup_old_logs/2`). With
  archival on and **no** bucket, nothing could ever be shipped; the manual button
  still deletes, but this run pauses its cleanup and logs a warning (the
  settings page shows the same) rather than drop unarchived rows every night.

  ## Bounded

  Each step deletes in batches and stops after `@max_batches` of them; a
  backlog is worked off over several nights rather than in one long run.
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    # Without `:suspended`, which an Oban schema below v14 does not have: the
    # insert would fail there (see `PhoenixKit.Modules.Emails.ArchiveWorker`).
    unique: [period: :infinity, states: [:available, :scheduled, :executing, :retryable]]

  require Logger

  alias PhoenixKit.Modules.Emails
  alias PhoenixKit.Settings

  @batch_size 2_000
  @max_batches 50

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Emails.enabled?() do
      cleanup()
      remove_bodies()
    end

    :ok
  end

  defp cleanup do
    cond do
      not Emails.auto_cleanup_enabled?() ->
        :off

      Emails.archival_missing_bucket?() ->
        Logger.warning(
          "Emails retention: automatic cleanup paused, S3 archival is on but no bucket is set"
        )

        :paused

      true ->
        {count, _} = Emails.cleanup_old_logs(nil, bounds())
        if count > 0, do: Logger.info("Emails retention: deleted #{count} old email logs")
        count
    end
  end

  defp remove_bodies do
    # Only while the switch is on the page: it is shown with "Save Email
    # Bodies" only, so a hidden switch never deletes. Read uncached, like the
    # switch itself.
    if Settings.prune_enabled?("email_save_body") and Emails.auto_body_removal_enabled?() do
      {count, _} = Emails.compress_old_bodies(nil, bounds())
      if count > 0, do: Logger.info("Emails retention: removed #{count} old stored bodies")
      count
    else
      :off
    end
  end

  defp bounds, do: [batch_size: @batch_size, max_batches: @max_batches]
end
