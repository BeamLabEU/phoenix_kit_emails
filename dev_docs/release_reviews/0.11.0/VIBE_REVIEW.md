# Release review: 0.11.0 — second review

**Reviewed:** 2026-12-28
**Reviewer:** Mistral Vibe (second reviewer)
**Range:** `0.10.2..HEAD` (prepared, not published; includes the first reviewer's fix commit `0ef601f` and the version bump `23cd006`)
**First review:** `CLAUDE_REVIEW.md` in this directory — its five FIXED items were verified and not reopened; its two open observations are confirmed below with additional evidence.
**Status:** Prepared, not published. Fixes from this review are committed on top; no tag, no Hex publish, no GitHub release was created.

## Summary

The second review ran four parallel read-only area reviews (SES event pipeline; retention/archival/metrics/exports; admin web layer; provider conformance/send-path tests) plus a first-hand pass over the send path, the webhook controller and the queue, with every claim verified against the locked core 3.14.1 source in `deps/phoenix_kit` and, where a claim was about data, against the live test database.

That last part mattered: one high-severity finding from the area reviews (**"`sent_at` is NULL for every send that did not succeed, so retention never deletes those rows"**) was **disproven** by writing a test against the real database — the column is `DEFAULT now() NOT NULL` (migrations.ex column catalog, unchanged since the catalog existed; expected_schema.ex declares the same), so the database stamps every inserted row and NULL rows cannot exist. The changes made on that premise were reverted and the finding is recorded below as investigated-and-disproven. The changeset doc now states where the default actually lives, which is what fooled the first pass.

Everything else that was verified as real has been fixed, with regression tests, and the full gate run. The first reviewer's verdict ("ready to publish once the second review is done") held up: no release blocker was found, but fourteen real defects — most of them in the new code this release adds — are now fixed.

## Issues found and fixed in this review

### 1. [BUG - MEDIUM] The duplicate-prevention lookup read the wrong table on prefixed installs — FIXED
**File:** `lib/phoenix_kit/modules/emails/queue.ex` (`job_written?/1`, new in this release)

The uncertain-insert handling looks for the job row by its `ref` after an `Oban.insert/1` that may have committed. It queried `Oban.Job` through the plain repo, which carries no schema prefix — core's own `PhoenixKit.Jobs.ObanStore` moduledoc documents exactly this anti-pattern. On an install whose Oban lives in a named schema (`config :app, Oban, prefix: "…"`, which PhoenixKit installs support), a miss read as "no job written" → `:continue` → inline send **while the job sends it again** — the duplicate this code exists to prevent. Now read through `Oban.Repo.one(Oban.config(), query)`, which applies the running instance's configured prefix, the same one the insert wrote through.

**Same class, pre-existing, NOT fixed (out of this release's diff):** `sqs_polling_manager.ex` (`count_pending_jobs/0`, `get_last_completed_job/0`), `event_tracker.ex` (two reads), `brevo_polling_manager.ex` (one read) also query `Oban.Job` through the plain repo. Recommended follow-up: route them through `PhoenixKit.Jobs.ObanStore` (core 3.14.1, below this package's floor).

### 2. [BUG - MEDIUM] `compress_old_bodies/2` crashed on a days value of 0 — FIXED
**File:** `lib/phoenix_kit/modules/emails/log.ex`

`cleanup_old_logs/2` was hardened in 0.10.1 against a settings row written directly as `0` (clamp + no-op clauses); `compress_old_bodies/2` got no such clauses, so a stored `email_compress_body = "0"` raised `FunctionClauseError` — failing the new nightly `RetentionWorker` every night and crashing the settings page's "Remove Old Bodies Now". The same clamp clauses were added (0/negative → 1-day floor, non-integer → `{0, nil}`), with a function header for the multi-clause default. Test added.

### 3. [BUG - MEDIUM] The archiver accepted `days_old ≤ 0` unclamped — FIXED
**File:** `lib/phoenix_kit/modules/emails/archiver.ex` (`archive_to_s3/2`, `compress_old_bodies/2`)

An unclamped cutoff of `now` (0) or the future (negative) selects every row: one bad settings value would mass-archive the whole table, and the clamped nightly cleanup would then delete it. Both functions now clamp through a shared `clamp_days_old/1` (integers → 1-day floor, non-integer → `{:error, :invalid_days_old}` / `{0, 0}`), mirroring `Log.cleanup_old_logs/2`. Tests added.

### 4. [BUG - MEDIUM] Inline sends with an uncertain outcome were logged `failed`, not `delayed` — FIXED
**File:** `lib/phoenix_kit/modules/emails/provider.ex` (`handle_after_send/2`)

Core reports "the relay may have taken the message" as `{:error, {:delivery_exception, _}}`. `SendJob` maps that to `delayed` for queued sends, but the provider's after-send hook mapped every error to `update_after_failure/2` — so on the inline path (auth mail, attachments, `queue: false`, hosts without an `:emails` queue — i.e. most sends on such hosts) the row read `failed` for a mail that may have been delivered, and an operator resending it would duplicate it. The hook now matches `{:delivery_exception, _}` first and closes the row as `delayed` via `Interceptor.update_after_uncertain_send/2` (which already leaves notice-moved rows alone). Tests added for the inline path, including the left-alone case and the ordinary-error case.

### 5. [BUG - MEDIUM] The test-email button flashed "sent successfully" when nothing was sent — FIXED
**File:** `lib/phoenix_kit/modules/emails/web/emails.ex` (`handle_info {:send_test_email, …}`)

Core's `deliver_email/2` answers `{:ok, %{suppressed: true, …}}` for a suppressed send (dev mailbox off — core's default — or an undeliverable recipient) and `{:ok, %{queued: true}}` for a queue hand-over; all matched the old `{:ok, _}` success clause. Core's own settings page handles these shapes explicitly for exactly this reason; this handler now mirrors it (warning flash for suppressed, info flash for queued). New test file `test_email_flash_test.exs` drives the handler with a stubbed provider. Gettext entries added (et/ru translations are best-effort — see Checks).

### 6. [BUG - MEDIUM] An SQS-path delay notice regressed terminal statuses — FIXED
**File:** `lib/phoenix_kit/modules/emails/sqs_processor.ex` (`process_delivery_delay_event/1`)

The SQS clause moved every status not in its list — `complaint`, `rejected`, `failed` included — back to `delayed`; the webhook path allows only `queued`/`sent`/`delayed` to move. Aligned to the webhook rule, and a redelivered delay notice now skips the log update entirely (event-row pre-check). Test added (delay on a complaint log stays `complaint`).

### 7. [BUG - MEDIUM] SQS redeliveries re-applied their log update — FIXED
**File:** `lib/phoenix_kit/modules/emails/sqs_processor.ex` (`update_log_and_create_event/7`)

The log update ran before the event-row dedup, with a regression guard only for bounces: a redelivered complaint moved a hard-bounced log back to `complaint` and drifted `complained_at`; a redelivered reject took a delivered log back to `rejected`. All four types routed here are single-occurrence (one row per (log, type)), so the row's existence is now the gate — the same rule the webhook path enforces by creating the event row first. The one exception is preserved: a hard bounce after a soft one still upgrades the log and blocklists (test locks it), and the unique index remains the atomic backstop for two pollers racing the pre-check. Tests added for redelivery drift, reject re-application, and the hard-after-soft upgrade.

### 8. [IMPROVEMENT - MEDIUM] The webhook transaction did not roll back on a returned error — FIXED
**File:** `lib/phoenix_kit/modules/emails/emails.ex` (`record_event_for_log/2`, `process_event_for_log/2`)

The comment promised the transaction exists so a failed log update cannot leave the event row behind (which would make the SNS retry read as a replay); the code ignored `update_log_status_from_event/2`'s result, so a returned `{:error, changeset}` committed the row anyway. Now rolls back on `{:error, _}`, and `process_event_for_log/2` handles the transaction's `{:error, reason}` return (the old `{:ok, result} =` match would have raised `MatchError`).

### 9. [BUG - HIGH, design] The polling-chain resurrector and the event queues were not declared — FIXED
**Files:** `lib/phoenix_kit/modules/emails/emails.ex` (`oban_crons/0`, new `oban_queues/0`), install task, both worker moduledocs, README, AGENTS.md, CHANGELOG

The self-scheduling polling chain dies whenever `should_poll?()` reads false at perform time — including a transient settings error, because core's `get_boolean_setting/2` rescues every error into the default (`false`). The package's own `EventTrackerReconcileWorker` moduledoc calls its cron "the only trigger that can resurrect a chain that died" — but this release added `oban_crons/0` declaring **only** `RetentionWorker`, and no `oban_queues/0` at all, so `mix phoenix_kit.install`/`update` never wrote the reconcile entry, the archival entry, or the four event queues; the install task still told hosts to hand-paste them. On the new 3.14.1 floor both are now declared: crons for `RetentionWorker`, `EventTrackerReconcileWorker` (`*/2 * * * *`) and `ArchiveWorker` (hourly); queues `sqs_polling`, `brevo_polling`, `event_tracker_reconcile`, `email_archival` (limit 1 each). **The send queue `:emails` is deliberately NOT declared** — `Queue.runnable?/0` gates queueing on the host declaring it itself, and an update must not flip that opt-in.

⚠ **Host-visible:** `mix phoenix_kit.update` now also writes those cron entries and queues when missing (existing limits/schedules are never changed; `queues: false` nodes are left alone). If that is not wanted in 0.11.0, revert the `oban_crons/0`/`oban_queues/0` hunk and the doc updates before publishing.

### 10. [BUG - MEDIUM] "Sync Status" processed and deleted notices while SES event processing was off — FIXED
**Files:** `lib/phoenix_kit/modules/emails/emails.ex` (`sync_email_status/1`), `lib/phoenix_kit/modules/emails/web/details.ex`

The webhook refuses notices while `email_ses_events` is off; the manual sync did not — it applied status changes and deleted the queue messages while event rows were skipped, so the notices were gone for good. The sync now refuses with `{:error, :ses_events_disabled}`. The same change replaces the two English-sentence error returns with atoms (`:email_system_disabled`, `:aws_credentials_not_configured`), which fixes a related dead-code finding: the details page's error-flash branches matched literal sentences the context never returned, so every error fell through to the generic message. The page now maps the atoms to gettext messages. Tests added.

### 11. [BUG - MEDIUM] No CSV formula-injection guard in the S3 archive CSV — FIXED
**File:** `lib/phoenix_kit/modules/emails/archiver.ex` (`csv_escape/1`)

The download exports sanitize cells starting with `= + - @` (tab/CR) against spreadsheet formula execution; the archive CSV — carrying the same attacker-influenceable `to`/`subject` columns — did RFC-4180 quoting only. The archiver now applies the same sanitize before quoting. Tests added for the archiver **and** for the download exports (the sanitize control previously had no test anywhere).

### 12. [IMPROVEMENT - MEDIUM] The opt-in deletion switches read through the 5-minute settings cache — FIXED
**File:** `lib/phoenix_kit/modules/emails/emails.ex` (`auto_cleanup_enabled?/0`, `auto_body_removal_enabled?/0`)

Core reads its own automatic-deletion switch uncached (`Settings.prune_enabled?/1`: "a switch just turned off holds at once"); these gates decide whether the nightly worker deletes data, so on a multi-node host a switch turned off could keep deleting on other nodes for up to the cache TTL. Both now read through `Settings.prune_enabled?/1` — uncached and fail-closed (an unreachable database reads as off), the safe direction for a deletion switch.

### 13. [BUG - MEDIUM] Pagination dropped the `message_tag` filter — FIXED
**File:** `lib/phoenix_kit/modules/emails/web/emails.html.heex`

The pagination params map omitted `message_tag` while the filter is read, applied, and preserved by the sort links and the export URL — clicking page 2 silently showed unfiltered logs. Added to the params map. Verified by inspection against core's pagination component (page URLs are built only from the given params); no test (the map is inline in the template).

### 14. [NITPICK] Small defects — FIXED
- `metrics.html.heex`: the export dropdown `<ul>` lacked `data-pk-blur` (every other choice dropdown has it) — added.
- `details.html.heex`: `map_size(@email_log.message_tags)` unguarded on a nullable column (the list template guards with `is_map`) — guarded.
- `status.ex`: `today_counts`'s rescue logged under the queue's name ("Queue status: today's counts unavailable") — relabeled.
- `interceptor.ex`: the `enrich_send_opts/1` comment claimed core does not pass `:integration_uuid` in opts — core 3.14.1's `deliver_via_integration/3` does (`Keyword.put`), and the default path deliberately deletes it; the comment now describes both paths accurately (same staleness class as the first reviewer's AGENTS.md finding, which this copy survived).
- `test/phoenix_kit_emails_test.exs`: `Provider.maybe_enqueue/2` — the optional callback core gates the **entire** send queue on via `function_exported?/3` — was pinned by no test; added (with `queues_integration_sends?/0`). Deleting that one-line delegate would have silently reverted every send to inline with zero test failures.

## Investigated and disproven

### [BUG - HIGH, claimed] "`sent_at` is NULL for every send that did not succeed, so retention/archival/metrics never touch those rows" — DISPROVEN
**Claimed by:** the retention area review, with a coherent code-level chain (EmailLogData carries no `sent_at`; the changeset only sets `queued_at`; the failure paths never write `sent_at`).

**Disproven against the live database:** the column is `"sent_at" timestamp with time zone DEFAULT now() NOT NULL` in the migrations column catalog (unchanged since the catalog was introduced) and in `expected_schema.ex`'s repair SQL. A debug test proved it: a log created without `sent_at` returns a struct with `sent_at: nil`, but the reloaded row carries `sent_at = now()` — the database fills the default at INSERT, and the NOT NULL constraint makes NULL rows impossible. The `sent_at < cutoff` predicates therefore do match failed/rejected/queued rows, aged by their insertion time. All changes made on this premise (coalesce predicates, two tests, a CHANGELOG bullet) were reverted; the changeset doc now documents where the default actually lives. Residual risk, noted not fixed: a host database drifted from some hypothetical ancient nullable-`sent_at` schema would still hold NULLs, but no such version exists in this repo's history and `mix phoenix_kit.doctor`/`repair` declares `NOT NULL DEFAULT now()` as the expected state.

**Lesson recorded:** findings about data must be verified against the database schema, not only the Elixir layer.

## Open observations (not fixed, with reasons)

- **First reviewer's open #1 (body removal can run ahead of S3 archival):** confirmed with more evidence — `compress_old_bodies` has no `archived_at` hold-back (cleanup has `maybe_require_archived`), and `RetentionWorker` runs cleanup then body removal in one tick. Still a decision for the maintainer; the switch is opt-in and does what its label says.
- **First reviewer's open #2 (a webhook notice arriving before the send returns is answered 200 and lost):** confirmed by three independent reads — `{:error, :email_log_not_found}` maps to `{:ok, :log_not_found}` → 200, and `aws_message_id` is stamped only after the send returns. The SQS path deliberately keeps such messages; answering 503 for the webhook would make SNS retry every notice for mail this site did not log.
- **Bare `Task.async` + `Task.yield` in the settings LiveView** (`settings_sections/email_tracking.ex`, cleanup/body-removal buttons): pre-existing (the release changed the result matching inside the handlers, not the task pattern), but it violates the repo's "Oban workers, never bare Tasks" convention, blocks the LiveView for up to 60 s, and a raise inside the task kills the LiveView (the error-flash branches are unreachable). Recommended: `start_async`/`handle_async`. Not rewritten here — that is a handler redesign, not a review fix.
- **Manual sync receives with the full 300 s visibility timeout** (`emails.ex`), hiding non-matching messages from the background poller for up to 5 minutes per sync click. Recommended: short visibility for searches or reset non-matches.
- **`fetch_sqs_events_for_message/2` is public and deletes before processing** (no in-package caller today); **`same_notice?/2` defaults to "same"** when neither side carries `feedbackId`/`timestamp`; **the topic check before signature verification** is a 403 body oracle for configured topic ARNs; **the blocklist export is uncapped** (the logs export has the 50 000 cap); **`get_template_stats` mixes bases** (delivered status-based, opened/clicked timestamp-based — open rate can exceed 100 %); **`check_limits/1` no-ops on multi-recipient lists** and the per-user reduced limits are write-only (dormant API, no caller by design); **the Amazon SES panel's owner scope (`:system`) disagrees with the poller's (`:any`)** — a product call, with the guard comment misdescribing the code; **blocklist import splits on `\n` before NimbleCSV**, so an exported cell with an embedded newline does not round-trip (low likelihood; per-line parsing was deliberate for broken-quoting tolerance); **`update_after_send/2` rewrites `sent_at`** even when keeping a past-send status; remaining **non-gettext user-facing strings** in `details.ex`/`web/emails.ex` outside the ones this review touched.

## Checks

- **Full suite: 1 128 tests + 12 doctests, 0 failures** (1 107 before this review; 21 regression tests added), on core 3.14.1 with the real test database.
- **`mix precommit` passes end to end** (exit 0): compile `--warnings-as-errors`, `deps.unlock --check-unused`, `hex.audit`, `format --check-formatted`, `credo --strict` (70 checks, no issues), dialyzer (clean), docs `--warnings-as-errors`. Two credo findings raised by the first version of the sync-gate fix (cyclomatic complexity, a single-condition `cond`) were resolved by extracting `sync_refusal/0`, `do_sync_email_status/1` and `process_sync_event/1`; two ex_doc warnings (references to the hidden callback implementations `oban_queues/0`) were resolved by using the `c:PhoenixKit.Module…` callback reference form, matching `retention_worker.ex`.
- **Gettext:** `mix gettext.extract` + `merge` run; five new msgids. The et/ru translations for them are **best-effort machine translations by this reviewer — the maintainer should review them** before publishing. One new string was rewritten during the review to reuse the queue page's existing msgid ("Email system is disabled") instead of creating a fuzzy duplicate.
- Not checked: live AWS or Brevo, and the pages in a browser.

## Verdict

**Approved with fixes** — the prepared 0.11.0 had no release blocker, and the fourteen real defects found by this review (items 1–14) are now fixed with regression tests and a green gate. Item 9 changes what `mix phoenix_kit.update` writes on hosts and is flagged for an explicit maintainer decision before publishing; the et/ru translations need a native review. The first reviewer's two open observations remain open by design, with the additional evidence above.
