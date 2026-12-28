# PR #66: Fix the test email error to name the cause in words

- **Author:** timujinne
- **Reviewed at:** `eb91d8507`, 2026-12-28, merged locally with `main` and #67
- **Verdict:** good to merge, no blocking finding.

The reason of a failed test send becomes a sentence, an exception is never quoted, and "not sent" is
said only where the request is known not to have left. The masking runs before core's
`describe_delivery_error/1`, so it works on core 3.14.1, which masks addresses only.

## Findings

### BUG - HIGH: only this one screen was covered (fixed after the review)

Not introduced here. Every other place that reports a failed send wrote the raw term: `SendJob` logged
it and returned it to Oban, which keeps it in the job's errors, and `Interceptor.update_after_failure/2`
stored it in the log row and its `failed` event, which the admin pages show and the export carries. A
provider key saved with a trailing line break is quoted whole by the HTTP client, so the key was written
to the database. Reproduced by tests (5 of 6 failed before the fix). All of them now go through
`SendErrorMessage.log_reason/1`, or its new `mask/1` for a provider's own text.

- The job returns the described reason, or the atom when the reason is one. What is retried and what is
  cancelled is decided before that, on the original term.
- `BrevoClient` returned and logged the same refused-key error; it now answers
  `{:error, {:request_failed, cause}}`.
- Two log lines could print a whole message, sign-in links included: a job with malformed arguments
  (now its keys only) and a refused insert, whose changeset holds it (now its errors only).

### IMPROVEMENT - MEDIUM: gaps in `log_reason/1` (fixed)

A `{"api-key", value}` pair and a bare `{:invalid_header_value, name, value}` were not masked. An HTTP
error was reduced to its module name; it now keeps the kind of failure as well.

### NITPICK: a second masking next to core's (left)

Core gets `PhoenixKit.Mailer.Redaction` in the release after 3.14.1. Once that is the floor, `redact/1`
and `scrub/1` here can go.

## Not checked

A real provider and a browser. The Estonian and Russian wording.
