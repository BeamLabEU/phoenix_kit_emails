# Code Review: PR #64 — Send SQS requests through core's AWS.Request so polling works in every SES region

**Reviewed:** 2026-12-05
**Reviewer:** Claude (claude-fable-5-2)
**PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/64
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** d585109cec418b06bdddc80a229ef0f0a4dbe15f
**Status:** Open

## Summary

ExAws 2.8.3 looks the SQS endpoint up in its own region table and raises for
regions the table lacks (`ap-southeast-5`, `eu-south-2` and others), so the
poller cannot work there. Core PR BeamLabEU/phoenix_kit#1088 adds
`PhoenixKit.AWS.Request.config/2`, which builds the regional endpoint itself.

This PR adds `PhoenixKit.Modules.Emails.AwsRequest.request/2` and routes the
package's five SQS calls through it (two in `sqs_polling_job.ex`, three in
`emails.ex`). When core has `config/2`, the helper builds the config with it
and calls `ExAws.Operation.perform/2`. When core does not, it calls
`ExAws.request/2` as before. Core raises `ArgumentError` for a malformed
region; the helper turns that one case into `{:error, {:invalid_region,
region}}` so the polling cycle logs it and goes on.

No blocking finding. The code does what the description says, and every
claim checked below held. The one thing to decide is merge order, because the
core PR it is written against is still open.

## Issues Found

### 1. [OBSERVATION] The new path cannot run against any released core yet — FIXED (order followed)

**File:** `test/phoenix_kit/modules/emails/sqs_regions_test.exs`, `aws_request_test.exs`

Core #1088 is open (head `f5d4794`), so no Hex release has
`PhoenixKit.AWS.Request`. Against the locked core 3.10.0, 19 of the 26 new
tests skip, including all of `sqs_regions_test.exs`: only the fallback and the
stub-core cases run. The repository has no CI workflow, so nothing will run
those 19 on its own schedule either.

Merging now is safe. The fallback is `ExAws.request/2`, and that function is
exactly `ExAws.Operation.perform(op, ExAws.Config.new(op.service, overrides))`
(`deps/ex_aws/lib/ex_aws.ex:72`), so a host on a released core behaves as on
`main`. But it ships a path nobody can exercise, written against an API that
can still change in review. It already changed once: `request/3` with a
service became `request/2`.

**Suggested order:** merge core #1088 first, re-run the two new test files
against the merged core commit (`PHOENIX_KIT_PATH`), then merge this. Once a
core release with the module is in `mix.lock`, the 19 tests run without help.

**Resolution:** core #1088 merged into core `main` on 2026-12-05 (follow-up
fixes in 396e130c4); no Hex release has the module yet, so this PR still
carries the fallback. The two new test files were re-run against the core
checkout (`PHOENIX_KIT_PATH=/workspace/phoenix_kit`): 25 tests, 0 failures, none
skipped (26 before, minus the cache test removed by fix 3). Full suite against
the same core: 12 doctests, 953 tests, 0 failures.

**Confidence:** 90/100

### 2. [NITPICK] Two feature checks guard a core that never shipped — FIXED

**File:** `lib/phoenix_kit/modules/emails/aws_request.ex` lines 73-92 (`effective_region/3`, `malformed_region?/1`)

`effective_region/3` checks at run time whether core has
`configured_region/2`, and `malformed_region?/1` whether it has
`PhoenixKit.AWS.Region.valid?/1`. In core #1088 all three functions arrive in
the same commit as `config/2`, so the only cores with `config/2` and without
the other two are unpublished heads of that PR. The two fallback branches
(`Keyword.get(aws_config, :region)` and "nothing is malformed") have no test,
and `OldShapeCore` with its test covers an intermediate head only.

Once core #1088 is merged, call both directly after `config/2` is detected.
That removes two branches, two cache keys and the `Module.concat/1`
indirection. The author's own review raised this as M2 and left it; I agree
with it and would do it before the merge, not after.

**Resolution:** done. `core_config/3`'s rescue now calls
`core_request.configured_region/2` and `PhoenixKit.AWS.Region.valid?/1`
directly once `config/2` is detected (both arrived in core with `config/2`),
and the `available?/3` feature checks around them are gone. The
`Module.concat/1` stays only to call `Region.valid?/1` on a variable module,
so the compiler and dialyzer stay quiet against a released core without the
module.

**Confidence:** 80/100

### 3. [NITPICK] The `persistent_term` cache buys nothing measurable — FIXED

**File:** `lib/phoenix_kit/modules/emails/aws_request.ex` lines 94-110 (`available?/3`)

`available?/3` remembers each answer per node. The check it saves is
`Code.ensure_loaded?/1` and `function_exported?/3`, once per SQS request (one
receive and one delete per message), next to a 20-second long poll. The cache costs a compound
key, a helper, and the "kept per module, in either order" test that exists
only to protect that key. Calling the two functions directly would be shorter
and would need no test. Optional.

**Resolution:** done. `core_config?/1` is now
`Code.ensure_loaded?(core_request) and function_exported?(core_request, :config, 2)`
and the cache, its helper and the cache-only test are removed.

**Confidence:** 70/100

### 4. [NITPICK] Test hygiene — FIXED

- `@access_key "AKIAFAKEFAKEFAKEFAKE"` (both new files) and
  `"AKIAAPPAPPAPPAPPAPPP"` have the exact shape of a real AWS key ID (`AKIA`
  plus 16 characters), which is what secret scanners match. Every other test
  here uses a short placeholder (`AKIATEST`, `AKIA_LEGACY`, `AKIAONE`).
- The stub cores are `PhoenixKit.Modules.Emails.Test.*`; the other support
  modules are `PhoenixKitEmails.Test.*`.
- The snapshot-and-restore of the `:ex_aws` environment is written three
  times.
- Two tests about an app-level region sit under
  `describe "the detection of a core's config/2"`, which they do not test.

The first three are N2 to N4 of the author's review.

**Resolution:** all four done. The fake keys are now `AKIATEST` / `AKIAAPP`
(the short placeholders the rest of the suite uses); the stub cores are
`PhoenixKitEmails.Test.*` like the other support modules; the snapshot-and-
restore of `:ex_aws` is one `PhoenixKitEmails.Test.ExAwsEnv.preserve/0` used
in all three places; the two app-level-region tests moved out of "the
detection of a core's config/2" into "a region named only by the app's config".

**Confidence:** 90/100

### 5. [NITPICK] `AGENTS.md` does not list `aws_request.ex` — FIXED

The File Layout block already misses other files (`aws_integrations.ex`, the
Brevo modules), so this is one more line in an existing gap. Fixed for
`aws_request.ex` and the adjacent `aws_integrations.ex`; the Brevo modules stay
unlisted.

## Checked

- **The five call sites.** After the change, the only `ExAws.request/2` left
  in `lib/` outside the helper is the archiver's S3 upload
  (`archiver.ex:633`), which the description declares out of scope.
- **The error tuple is handled everywhere.** All five sites take
  `{:invalid_region, region}` in their generic `{:error, _}` clause. In the
  poller it also passes through `warn_if_permission_refused/2` without a
  match error.
- **The rescue is needed, not decorative.** On `main` a malformed region
  gives an error tuple, because ExAws builds no host for it. Core #1088 raises
  for it instead. Without the rescue, `SQSPollingJob.perform/1` would crash
  before `schedule_next_poll/1`. The rescue keeps `main`'s behaviour under the
  new core.
- **The poller still obeys its own rule:** `perform/1` returns `:ok` and
  schedules exactly one next poll when a region is malformed. A test asserts
  both.
- **The credential change is a fix.** Probed with a recorded HTTP client that
  also answers the instance-metadata endpoints, and
  `config :ex_aws, security_token: [{:system, …}, :instance_role]`: on the
  fallback (which is `main`), a request with a connection's own long-term key
  also carries the instance role's session token, a pair AWS refuses. On the
  core path the same request carries the key and no token. The probe is not
  committed.
- **Gate, against Hex core 3.10.0** (PR merged onto `main` 26f081a locally):
  `mix precommit` passes. That is `compile --force --warnings-as-errors`,
  `deps.unlock --check-unused`, `hex.audit`, `format --check-formatted`,
  `credo --strict` (no issues), `dialyzer` (2 skipped, the configured Gettext
  filter) and `docs --warnings-as-errors`. This covers the dialyzer and docs
  runs the author's review lists as not re-run.
- **Tests, against Hex core 3.10.0:** 12 doctests, 954 tests, 0 failures,
  19 skipped.
- **Tests, against core #1088 at `f5d4794`** (`PHOENIX_KIT_PATH`, separate
  build): 12 doctests, 954 tests, 0 failures, none skipped. The two new files
  alone: 26 tests, 0 failures.
- **Merge.** The branch is one lock-only commit behind `main` and merges
  without conflict.

## Not checked

- Any request to real AWS.
- Dialyzer against the path core.
- The retry time for a well-shaped region that does not exist (about 6.5 s
  per call by the author's measurement). Read only: in
  `fetch_sqs_events_for_message/2` an error ends the loop after the first
  batch, so the "sync now" lookup waits once, not once per batch.

## Observations (no change requested)

- **A permanently malformed region logs three error lines per cycle** at the
  normal polling interval, like any lasting AWS error and like `main`.
  Returning `:misconfigured` for it would use the existing backoff, but
  `run_cycle/2` backs the whole chain off for one account, so healthy accounts
  would be polled less often too. Not clearly better.
- **Nothing forces a joint release.** A host on the new core with the current
  emails release keeps calling `ExAws.request/2` and behaves as today. The
  fix for the missing regions needs both; neither breaks without the other.

## What Was Done Well

- Only the config step sits inside the rescue. Signing, the HTTP client and
  response parsing raise as they always did, with their stacktrace.
- The error tuple carries the region and nothing else. Core's exception
  message is never copied into it, and the tests refute both the key and the
  secret in results and in captured logs.
- Each of the five call sites is asserted through the recorded HTTP client by
  host and by signing scope, for a region ExAws lacks and one it knows.
- The fallback keeps the core floor at 3.5.0, so no host is forced to move
  core to receive an unrelated emails release.

## Verdict

Approved. No bug found; the five nitpicks are optional, and finding 1 is
about order: merge core #1088 first, re-run the two new test files against
it, then merge this. Nothing was changed on `main` by this review.

**Follow-up (2026-12-05):** core #1088 merged first, as advised. All five
nitpicks are applied on the PR branch (findings 2-5 above, finding 1 by the
re-run recorded there). Gate on the branch against Hex core 3.10.0:
`mix precommit` passes; full suite 12 doctests, 953 tests, 0 failures,
18 skipped. Against the core checkout with #1088 (`PHOENIX_KIT_PATH`): the
two new files 25 tests, 0 failures, none skipped; full suite 12 doctests,
953 tests, 0 failures. Ready to merge.
