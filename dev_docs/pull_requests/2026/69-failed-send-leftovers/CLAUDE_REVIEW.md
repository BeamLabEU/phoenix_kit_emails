# PR #69: Fix what a failed send still leaves in job errors, the server log and the failed event

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/69
- **Reviewed at:** `4d3dc08fd`, 2026-12-28, merged locally with `main` and #68
- **Status:** Open
- **Verdict:** good to merge, no blocking finding.

The job re-raises `SendJob.Raised` with a masked message and a stacktrace without arguments, a deleted
row is no longer printed, and a long reason no longer loses the `failed` event. Retries are unchanged:
Oban still sees a raise. Masking runs before the text is cut, both in the job error and in the event, so
a cut cannot leave half of a credential unrecognised.

## Findings

### 1. BUG - MEDIUM: a NUL byte in a reason stops the log row from closing (older than the PR) — FIXED on `main`

`SendErrorMessage.readable/1` let a NUL through, because it is valid UTF-8. Postgres refuses it in `text`
and `jsonb`, so `Interceptor.update_after_failure/2` raised `Postgrex.Error` (reproduced) and the row
stayed `queued`. With this PR the same text also reaches Oban's `errors` through `plain_line/1`.

`readable/1` now writes `?` for it, which covers both. The fix is in the commit that adds this review. It
applies cleanly together with this PR, so the PR needs no change for it.

### 2. NITPICK: `plain_line/1` calls core's hidden `mask_address/1` without a rescue

`log_line/2` has one for the same reason. If core drops the function, the job still fails and retries, but
its error names the missing function instead of the cause. Left to the author: `plain_line/1`
exists only in the PR.

### 3. IMPROVEMENT - MEDIUM: the before-send `rescue` in `Interceptor` still inspects the error

It writes the inspected exception and a stacktrace with arguments into logger metadata. The default
console format hides metadata, a JSON formatter or an error tracker does not. The PR names the first half
as left alone; the stacktrace is the same leak this PR closes in the job. Older than the PR, left for a
follow-up.

### 4. Known limits, stated in the PR

- An `exit` or `throw` out of `perform/1` passes the `rescue`, so on the last attempt the row stays
  `queued`. Core turns an adapter's raise or exit into an error, so a send does not normally get there.
- `user_agent` and `link_url` of an event can still be longer than their columns.
- An error tracker groups these failures under `SendJob.Raised`.

## Not checked

A real provider, or a host application.
