# PR #71: Keep exception texts and message contents out of the sync, webhook, import and archive reports

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/71
- **Reviewed at:** `51d2f61`, 2026-12-29
- **Verdict:** good to merge, no blocking finding.

The details page now matches on four atoms with no catch-all. I checked that these are all the errors
`sync_email_status/1` can return, so the page cannot crash on one.

## Findings

### 1. For the release notes

`sync_email_status/1` answered a sentence when it raised and now answers `{:error, :sync_failed}`. A host
that shows the answer needs its own text for it.

## Verification

The four PRs are one stack (#73 contains #70, #71 and #72), so they were tested as #73 merged locally
with `main`: 1,261 tests and 12 doctests, 0 failures, and `mix precommit` passes. The counts with the fix
described in the review of #73 are there. Not tested one by one, and nothing was tried in a browser or
against real SES, SNS, SQS or S3.
