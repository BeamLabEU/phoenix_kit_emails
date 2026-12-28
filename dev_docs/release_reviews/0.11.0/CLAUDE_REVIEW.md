# Release review: 0.11.0

**Reviewed:** 2026-12-27
**Reviewer:** Claude (claude-opus-5-6)
**Range:** `0.10.2..299d264` (14 commits, PR #65 among them)
**Status:** Prepared, not published

## Summary

The `lib/` diff since 0.10.2 was read against the surrounding code and the locked core
(3.14.1): sending and the queue, the SNS webhook, bounce replay, SQS polling, retention,
exports and the admin pages. PR #65 has two reviews of its own in
`dev_docs/pull_requests/2026/65-ses-webhook-replay-polling/`; what they settled was not
reopened. No release blocker was found.

## Issues Found

### 1. [BUG - MEDIUM] The blocklist import skipped quoted cells — FIXED
**File:** `lib/phoenix_kit/modules/emails/web/blocklist.ex` (`split_csv_line`)

Lines were split on every comma, so an exported entry whose reason holds a comma did not
import back (left open as finding 5 of the first PR #65 review). NimbleCSV reads the cells
now; a line with broken quoting is skipped and counted. A byte order mark, which
spreadsheet programs add, no longer hides the header. Two tests added.

### 2. [NITPICK] AGENTS.md said core 3.14.1 does not pass the connection — FIXED
A version bump turned a true statement about 3.13.0 into a false one. Core 3.14.1 passes
`:integration_uuid` and checks `queues_integration_sends?/0` (`mailer.ex`,
`deliver_via_integration/3`).

### 3. [NITPICK] Three settings texts named a page that does not exist — FIXED
Core's page is "Emails Transactional", not "Email Sending". Russian and Estonian use the
names core's own catalogue has.

### 4. [NITPICK] The `hammer` requirement was unused — FIXED
Nothing here calls it; core requires it itself, so `mix.lock` does not change. The design
decisions (E7) left this to a release review.

### 5. [NITPICK] A comment in the export controller sat on the wrong function — FIXED

### 6. [OBSERVATION] Nightly body removal runs ahead of S3 archival — open, needs a decision
**File:** `lib/phoenix_kit/modules/emails/log.ex` (`compress_old_bodies/2`)

Rows are archived once older than `email_retention_days` (90 by default), bodies are removed
after `email_compress_body` days (30). With archival and "Remove old stored bodies
automatically" both on, the archive therefore has no bodies. Log cleanup waits for archival;
body removal does not. The switch is opt-in and does what its label says, so the behaviour
was left and the README now says it. The alternative is to hold bodies back until their row
is archived, which makes the 30-day period ineffective while archival is on.

### 7. [OBSERVATION] A webhook notice that arrives before the send returns is lost — open
**File:** `lib/phoenix_kit/modules/emails/web/webhook_controller.ex` (`do_process_email_event`)

The SES message id is stored after the send returns. The SQS poller leaves an unmatched
event on the queue for its next delivery; the webhook answers 200, so SNS does not send it
again and the log misses that event. A hard bounce or complaint still blocklists. Answering
503 instead would make SNS retry every notice for mail this site did not log (sampling, a
shared account), so it was not changed.

## Checks

- 1,107 tests and 12 doctests, 0 failures, on core 3.14.1 (four partitions).
- Every `mix precommit` step passes: compile with warnings as errors, unused deps,
  `hex.audit`, format, credo, dialyzer, docs. The gettext catalogues are up to date.
- Not checked: live AWS or Brevo, and the pages in a browser.

## Verdict

Ready to publish once the second review is done. Finding 6 does not block it.
