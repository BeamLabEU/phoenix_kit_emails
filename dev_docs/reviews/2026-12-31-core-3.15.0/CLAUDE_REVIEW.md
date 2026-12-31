# Review: the module on core 3.15.0

- **Date:** 2026-12-31
- **Reviewer:** Claude (claude-opus-5-6)
- **Scope:** PRs #66 to #74, merged since 0.11.0 and each reviewed on core 3.14.1, checked again for what core
  3.15.0 changed. PRs #75 and #76 have their own reviews.
- **Verdict:** no regression from the merged PRs. One bug and one leftover, both older than them, are fixed.

## Findings

### 1. BUG - MEDIUM: two cron jobs could not be queued on an older Oban schema - FIXED in `4ff68e3`

`ArchiveWorker` and `RetentionWorker` declared `unique: [states: :incomplete]`. That group includes
`:suspended`, a state the database has only from Oban schema 14. Below it the insert fails with `invalid input
value for enum oban_job_state: "suspended"`, so archival and the nightly cleanup never run. Core 3.15.0 fixed
the same bug in its own workers (`704fbd99b`). Both now list their states, and
`oban_unique_states_test.exs` holds every unique worker of the module to that.

### 2. IMPROVEMENT - MEDIUM: `AwsRequest` still carried a path for cores without `PhoenixKit.AWS.Request` - FIXED in `4ff68e3`

Core has had that module since 3.11.0. The fallback to `ExAws.request/2`, the calls through module names built
at run time, and the three stand-in cores in `test/support` are removed. A malformed region is still answered
`{:error, {:invalid_region, region}}`, and other errors still reach the caller unchanged.

### 3. NITPICK: `comeonin` was unused in `mix.lock` - FIXED in `4ff68e3`

Left by the move to `bcrypt_elixir` 4. It failed `mix precommit`.

## Checked and correct

- **New `:throw` failures.** Core now answers a throw in an adapter with `{:delivery_exception, :throw}`.
  `SendOutcome` and `SendErrorMessage` match any `{:delivery_exception, _}`, so the send is recorded as of
  unknown outcome and is not repeated.
- **Unique polling jobs.** The SQS and Brevo jobs, their managers and `EventTrackerReconciler` already list
  states without `:suspended`.
- **`expected_schema.ex`.** It carries its own copy of the substitution that core's generator now delegates.
  Core documents the results as the same, so the file was not generated again.

## Not checked

Nothing was tried in a browser: the dialogs, the search field and the pager of PR #76 were only rendered in
tests.
