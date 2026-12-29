# PR #70: Fix long event fields losing an event, and what a failed send still leaves in logs and job errors

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/70
- **Reviewed at:** `94f5988`, 2026-12-29
- **Verdict:** good to merge, no blocking finding.

A long user agent, link or reject reason no longer loses its event, and every read of a link in the
package goes through `Event.with_full_link_urls/1`, the archive and the top-links figure included.

## Findings

### 1. Checked: the new masking patterns on hostile text

The patterns run over text a provider sends. I timed `mask/1` and `log_reason/1` on 20 inputs built to make
a pattern backtrack (unclosed quotes, long runs of separators, repeated key names, 200 KB words). None
took more than 50 ms.

### 2. For the release notes

- An admin now reads "The message could not be prepared for sending (ArgumentError)." The exception's own
  text is no longer kept anywhere, so finding the cause of such a failure is harder. That is the intended
  trade.
- A report that reads the `link_url` column by SQL sees a long link cut to 255 characters.

## Verification

The four PRs are one stack (#73 contains #70, #71 and #72), so they were tested as #73 merged locally
with `main`: 1,261 tests and 12 doctests, 0 failures, and `mix precommit` passes. The counts with the fix
described in the review of #73 are there. Not tested one by one, and nothing was tried in a browser or
against real SES, SNS, SQS or S3.
