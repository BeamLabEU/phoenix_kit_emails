# PR #73: Fix values too long for their columns and early notices being lost

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/73
- **Reviewed at:** `3c40727`, 2026-12-29
- **Verdict:** good to merge, with the fix below.

An email with a long subject is logged again, and a notice that comes before the email has its provider id
is recorded or asked for again. The header is trusted only on a notice with a verified signature.

## Findings

### 1. BUG - MEDIUM: an early notice could take a delivered email back to "sent" - FIXED in `c93e1cb`

`as_sent/1` wrote "sent" from the row as it was read at the start. SES sends the Send and the Delivery
notice of a mail close together. When both arrive before the id is stored, the Delivery notice can move
the row to "delivered" while the Send notice is at work, which then wrote "sent" over it. The email stayed
"sent" although its delivery was recorded.

The status is now decided on the stored row, under its lock. The new test in `webhook_sns_post_test.exs`
fails without the fix.

### 2. For the release notes

- `RateLimiter.add_to_blocklist/3` can answer `{:error, :too_long}`.
- `Emails.process_webhook_event/2` can answer `{:error, :too_early}`: try again later.
- The header is found only if SES is set to include the original headers in its notices.

### 3. Left for a follow-up, named in the PRs

- The queue path does not look for the header.
- The SQS and Brevo polling paths still write inspected errors to the log, and one line names the
  recipient's address.

## Verification

The four PRs are one stack (#73 contains #70, #71 and #72), so they were tested as #73 merged locally
with `main`: 1,261 tests and 12 doctests, 0 failures, and `mix precommit` passes.
The same again with the fix above and its test: 1,262 tests, 0 failures, `mix precommit` passes. Not tested one by one, and nothing was tried in a browser or
against real SES, SNS, SQS or S3.
