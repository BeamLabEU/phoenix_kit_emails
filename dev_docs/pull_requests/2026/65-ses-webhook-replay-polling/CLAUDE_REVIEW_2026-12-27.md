# Second review of PR #65, before the merge

- **Reviewed:** 2026-12-27, head `e980db764`, merged on `0bea155`
- **Verdict:** merge, with the fix below. The first review is `CLAUDE_REVIEW.md`.

The `lib/` diff was read again together with phoenix_kit `main` (the mailer's send
deadline and explicit-connection queueing of phoenix_kit #1124, which this PR is the
other half of) and phoenix_kit_newsletters #47.

## Findings

### BUG - MEDIUM: a hard bounce after a soft one was new on every repeat (fixed)

`SQSProcessor.with_blocklisting/2` compares a notice with the log's stored event of its
type, and only one is stored per log and type. After a soft bounce the stored one stays
the soft one, so the hard notice never matched: each redelivery blocklisted the address
again. The Brevo poller re-reads yesterday and today on every cycle, so an address an
admin had taken off the blocklist came back at the next poll, with the entry's reason
and expiry overwritten.

What identifies the later notice (`feedbackId`, `timestamp`, `bounceType`) is now noted
on the kept row (`Event.add_later_notice/3`) and compared too. A further hard bounce is
still new. The tests in `event_replay_test.exs` cover the SQS and webhook paths and
failed before the fix.

## Checked, no change

- The webhook's event row and log update share a transaction; a duplicate insert uses a
  savepoint there, so it does not abort it.
- `queues_integration_sends?/0` lets core queue sends made on a chosen connection.
  Newsletters and Inbox pass `skip_queue: true`, so their results are still the
  provider's own.
- Core tags its account mail `authentication` / `password_recovery`, so that mail stays
  logged at any sampling rate.
- The nightly retention worker does nothing until one of its two switches is on.

## Left as they are

- With `email_ses_events` off no event rows are stored, so a Brevo re-read cannot be
  told from a new notice and blocklists again. That is how it was before this PR.
- An adapter that raises on its own configuration also reads as
  `{:delivery_exception, _}`: the job is cancelled as "outcome unknown" though nothing
  left. Core cannot tell the two apart, and not sending twice is the safer side.

## For the CHANGELOG

- The SNS webhook accepts only configured topics: set the topic ARN or it answers 403.
- The sampling rate now applies to mail from a `noreply@` address.
- The queue page's Retry is gone; the logs export is capped at 50,000 rows.
- Two switches for nightly deletion, both off; run `mix phoenix_kit.update` for the cron
  entry.

## Tests

1,105 tests and 12 doctests, 0 failures, on phoenix_kit 3.13.0 and on its `main`. Compile
with warnings as errors, format, credo, gettext and dialyzer pass.
