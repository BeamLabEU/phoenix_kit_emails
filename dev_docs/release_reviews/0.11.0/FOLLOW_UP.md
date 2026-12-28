# Follow-up: 0.11.0 reviews

Checked by Claude (claude-opus-5-6), 2026-12-28, against `2a3c78a`.

## VIBE_REVIEW.md

The `lib/` changes of its items 1–14 were read against the locked core (3.14.1).

- **Item 7 brought in a regression — FIXED.** On the SQS path, a hard bounce after a soft one
  updated the status but no longer the reason: the log read `hard_bounced` with the text of the
  soft bounce. A failed update was also answered as processed, so the queue message would have
  been deleted. This case now takes the ordinary update path again, with the reason and the
  error result; other repeats are still skipped. The existing test checks the text now and
  failed before the fix.
- **Item 9 reverses a recorded decision — ACCEPTED by the maintainer (2026-12-28): the entry
  stays for now, and the CHANGELOG says uploads may start.**
  `dev_docs/plans/2026-12-26-design-decisions.md` (E2) kept `ArchiveWorker` out of
  `oban_crons/0`, because declaring it starts uploads on hosts whose crontab never had it:
  those with S3 archival on and a bucket set. Item 9 declares it. The `RetentionWorker` and
  `EventTrackerReconcileWorker` entries and the queues do not conflict with that decision.
- The other items: no objection.

## CLAUDE_REVIEW.md

Findings 6 (body removal ahead of archival) and 7 (early webhook notice) are still open.
