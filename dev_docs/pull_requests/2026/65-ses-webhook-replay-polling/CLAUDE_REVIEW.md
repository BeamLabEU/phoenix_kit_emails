# Code Review: PR #65 — Fix the SNS webhook, bounce replay detection and SQS polling for Amazon SES

**Reviewed:** 2026-12-26
**Reviewer:** Claude (claude-opus-5-6)
**PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/65
**Author:** mdon
**Head SHA:** 484d9ffb2481700f7a0d29736af0e50593f4090b
**Status:** Open

## Summary

65 commits. The SNS webhook reads real SNS posts, verifies their signature and
accepts only the site's own topics. A hard bounce after a soft one is no longer
taken for a replay. Core's Default Integration is polled. A late notice no longer
rewrites a log's status. Exports, the blocklist import and the bounce figures are
repaired, the queue page loses its Retry, retention gets an opt-in nightly worker,
and a queued send keeps the connection it was made through.

The whole `lib/` diff was read against its surrounding code and the locked core
(3.13.0). Three defects were found, all in code this PR adds or changes. They are
fixed in the commit that adds this file, each with a test that fails on the PR's
head.

## Issues Found

### 1. [BUG - HIGH] A database outage drops outgoing mail and reports it as queued — FIXED
**File:** `lib/phoenix_kit/modules/emails/queue.ex` (`after_unclear_insert`)

When `Oban.insert/1` raises, the queue looks the job up, and when the lookup fails
too it answers `{:queued, ref}`. With the database down both fail, always. Every
message offered to the queue then was neither queued nor sent, and its caller got
`{:ok, %{queued: true}}`. Before the PR it went out inline.

An insert that never got a connection raises
`DBConnection.ConnectionError{reason: :queue_timeout}`, and that attempt wrote
nothing. If the lookup also fails, that case is now sent inline. A lost reply
(`reason: :error`) keeps the PR's no-duplicate rule. The lookup still runs first,
because Oban retries the insert itself and an earlier attempt may have committed;
if one did and the lookup cannot say so, a duplicate remains possible. That is far
rarer than an outage.
**Confidence:** 95/100

### 2. [BUG - MEDIUM] The 503 retry of a half-recorded webhook notice was treated as a replay — FIXED
**File:** `lib/phoenix_kit/modules/emails/emails.ex` (`process_event_for_log`)

The webhook now answers a database error with 503 so that SNS sends the notice
again. The event row is written before the log is updated. If the update failed,
the retry found the event, answered "duplicate", and the log kept its old status;
for a hard bounce or complaint the recipient was never blocklisted. The two writes
are now one transaction (`Event.create_event/1` already uses a savepoint inside
one).
**Confidence:** 95/100

### 3. [BUG - MEDIUM] Newsletter counters stop when SES events are off — FIXED
**File:** `lib/phoenix_kit/modules/emails/sqs_processor.ex` (`new_event?`)

Broadcast counters now move only when an event row is stored. `Emails.create_event/1`
stores none, for any provider, while `email_ses_events` is off, but the Brevo
poller does not need that setting. A site using only Brevo with it off would have
stopped counting deliveries, opens and bounces. With no rows stored, the log's own
`delivered_at` / `opened_at` / `bounced_at` now decides whether a notice is the
first, so repeats still do not count twice.
**Confidence:** 90/100

### 4. [NITPICK] The webhook's soft-to-hard upgrade overwrote `bounced_at` — FIXED
**File:** `lib/phoenix_kit/modules/emails/emails.ex` (`maybe_upgrade_to_hard_bounce`)

Every other bounce path keeps the first bounce's time. It now goes through
`Log.bounce_changes/2` like them.

### 5. [NITPICK] The blocklist import does not read quoted CSV cells — not fixed
**File:** `lib/phoenix_kit/modules/emails/web/blocklist.ex` (`split_csv_line`)

Lines are split on every comma, so an exported entry whose reason contains a comma
is skipped on import. The page now reports skipped lines, and the module's own
reasons have no commas. NimbleCSV is already a dependency if this is taken up.

### 6. [OBSERVATION] The blocklist write itself is still best-effort — not fixed
**File:** `lib/phoenix_kit/modules/emails/sqs_processor.ex` (`blocklist_recipient`)

It runs after the event is recorded and only logs a failure, so an error in exactly
that write is not retried. This predates the PR; changing it means deciding whether
a blocklist failure should fail the whole notice.

### 7. [OBSERVATION] Upgrade: the webhook needs a topic ARN
A site that used the webhook without a topic in settings gets 403s until one is
entered, and SNS does not retry a 403. The settings panel warns about it. It belongs
in the release's CHANGELOG entry, next to the 50,000-row export cap and the change
to which mail ignores the sampling rate.

## What Was Done Well

- The topic is checked before the signature, so a foreign message never triggers a
  certificate fetch, and the certificate URL rule closes the cache-growth path.
- The replay window widens only for a verified signature.
- Both automatic deletions are off by default and in bounded batches; cleanup
  pauses when archival has no bucket.
- The legacy global queue is never handed to the Default Integration, so an upgrade
  does not change which keys poll it.
- The webhook tests post what SNS really sends, signed, through `Plug.Parsers`.

## Checks

- Full test suite: 1101 tests and 12 doctests, 0 failures (run as four partitions).
- Every `mix precommit` step passes: compile with warnings as errors, unused deps,
  `hex.audit`, format, credo, dialyzer, docs.
- The three new regression tests fail against the PR's `lib/` and pass with the fixes.

Not checked: live AWS or Brevo, the pages in a browser, and the wording of the et/ru
translations.

## Verdict

Approved with fixes — findings 1–4 are fixed; 5–7 do not block the merge.
