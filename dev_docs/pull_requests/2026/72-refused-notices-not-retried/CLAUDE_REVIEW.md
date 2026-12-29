# PR #72: Stop notices the database refuses from raising or being retried as a passing failure

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/72
- **Reviewed at:** `5dbf1c4`, 2026-12-29
- **Verdict:** good to merge, no blocking finding.

A value the database can never take is answered 400, everything passing still 503. The foreign key now has
the name core gives it.

## Findings

None.

## Verification

The four PRs are one stack (#73 contains #70, #71 and #72), so they were tested as #73 merged locally
with `main`: 1,261 tests and 12 doctests, 0 failures, and `mix precommit` passes. The counts with the fix
described in the review of #73 are there. Not tested one by one, and nothing was tried in a browser or
against real SES, SNS, SQS or S3.
