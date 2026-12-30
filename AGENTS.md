# AGENTS.md

This file provides guidance to AI agents working with code in this repository.

## Project Overview

PhoenixKit Emails — an Elixir module for email tracking, analytics, templates, and AWS SES/SNS/SQS integration, built as a pluggable module for the PhoenixKit framework. Provides admin LiveViews for managing email logs, templates, metrics, queue, and blocklist. Implements the `PhoenixKit.Email.Provider` behaviour (the template callbacks are gone in core 3.0) for unified email provider integration.

## Commands

```bash
mix deps.get                # Install dependencies
mix test                    # Run all tests
mix test test/file_test.exs # Run single test file
mix test test/file_test.exs:42  # Run specific test by line
mix format                  # Format code
mix credo --strict          # Lint / code quality (strict mode)
mix dialyzer                # Static type checking
mix docs                    # Generate documentation
mix precommit               # compile + unused-deps + hex.audit + format + credo --strict + dialyzer + docs --warnings-as-errors
mix quality                 # format + credo --strict + dialyzer
mix quality.ci              # format --check-formatted + credo --strict + dialyzer
```

## Architecture

This is a **library** (not a standalone Phoenix app) that provides email tracking as a PhoenixKit plugin module.

### Core Schemas (all use UUIDv7 primary keys)

- **Log** — email log record with status, recipient, subject, body, headers, provider info
- **Event** — delivery/bounce/complaint/open/click events from AWS SES
- **Template** — the retired database template row, read-only (the export task and `TemplateExport.active_template/1`)
- **EmailLogData** — structured email data for log entries

### Provider Integration

`Provider` implements `PhoenixKit.Email.Provider` (the template callbacks are gone in core 3.0) — the unified email provider interface. Delegates to `Interceptor` (before/after send hooks) and `Templates` (template rendering). Registered on startup via `ApplicationIntegration.register()` which sets `:email_provider` in the application env.

### Contexts

- **Emails** (main module) — system config, log CRUD, event management, analytics/metrics, maintenance
- **Templates** — the `send_email/4` facade (billing calls it), plus the legacy shipped defaults and a read-only dump of the legacy table for `mix phoenix_kit_emails.templates.export`
- **Interceptor** — before-send logging, after-send status updates
- **Metrics** — engagement metrics, campaign stats, provider performance
- **Archiver** — cleanup old logs, compress bodies, S3 archival
- **RateLimiter** — the recipient blocklist core checks on every send (`check_blocklist/1`). `check_limits/1` (per-recipient, per-sender and global hourly limits) has no caller in core or this package: nothing enforces those limits

### SQS Pipeline

AWS SES events flow through SQS:

1. **SQSPollingJob** (Oban worker) — the sole SQS poller; long-polls the queue and self-schedules
2. **SQSProcessor** — parses and processes SQS messages into Event records
3. **SQSPollingManager** — manages Oban polling lifecycle (enable/disable/status), wired to the admin UI toggle

The `Supervisor` kicks off Oban polling at boot conditionally based on settings (`email_enabled`, `email_ses_events`, `sqs_polling_enabled`, and queue URL presence); polling can also be toggled at runtime via `SQSPollingManager` without a restart.

The module declares its Oban needs through core's callbacks: `oban_queues/0` (`sqs_polling`, `brevo_polling`, `event_tracker_reconcile`, `email_archival` — written by `mix phoenix_kit.install`/`update` when missing, existing limits never changed) and `oban_crons/0` (`RetentionWorker` nightly, `EventTrackerReconcileWorker` every 2 min as the chain resurrector, `ArchiveWorker` hourly). The send queue `:emails` is deliberately NOT declared — `Queue.runnable?/0` gates queueing on the host declaring it itself.

### Outgoing Send Queue

Core offers every outgoing message to `Provider.maybe_enqueue/2` (optional `PhoenixKit.Email.Provider` callback) right after interception, on both delivery paths:

1. **Queue** — decides inline-vs-queued and serializes the `Swoosh.Email` into JSON job args. Every decline is `:continue` ("send it now"), never an error. Never queues when the system is off, `email_queue_enabled` is off, the host declared no `:emails` Oban queue (`runnable?/0`), the caller passed `queue: false`, the message has attachments, or it is authentication mail (unless `email_queue_auth_mail`)
2. **SendJob** — Oban worker (`queue: :emails`, `max_attempts: 5`) that rebuilds the email and re-sends it with `skip_queue: true` + `already_intercepted: true`, so tracking is not duplicated and the job is not offered back to its own queue. Delivery is at-least-once
3. **Status** — one snapshot (`summary/0`) of what the module is actually doing, rendered as the system-status card in the Email Tracking settings section

A message queued from `Mailer.deliver_via_integration/3` keeps its connection: `Queue` keeps the `:integration_uuid` core passes, and `SendJob` re-sends through `deliver_via_integration/3` on that uuid with no fallback to the default (a deleted connection cancels the job and fails the log row). `Provider.queues_integration_sends?/0` tells core this package does so. Every core this package accepts (3.14.1 and later) passes the uuid and checks that function first; a caller that must send inline passes `queue: false`. An `Oban.insert/1` that raised or exited is answered `:continue` (inline send) only when the job is certainly not written (looked up by the `"ref"` in its args).

### How It Works

1. Parent app adds this as a dependency in `mix.exs`
2. PhoenixKit scans `.beam` files at startup and auto-discovers modules (zero config)
3. `admin_tabs/0` callback registers admin pages; PhoenixKit generates routes at compile time
4. `route_module/0` provides additional public routes (webhook + export) via `Web.Routes`
5. Settings are persisted via `PhoenixKit.Settings` API (DB-backed in parent app)
6. Permissions are declared via `permission_metadata/0` and checked via `Scope.has_module_access?/2`

### Web Layer

- **Admin** (7 LiveViews): Metrics (dashboard), Emails (list), Details (single email), Queue, Blocklist, Settings, EmailTracking
- **Public** (2 Controllers): `WebhookController` (AWS SNS webhook), `ExportController` (CSV/JSON export)
- **Routes**: `route_module/0` provides public routes (webhook + export); admin routes auto-generated from `admin_tabs/0`
- **Paths**: Centralized path helpers in `Paths` module — always use these instead of hardcoding URLs

### Settings Keys

All stored via PhoenixKit Settings with module `"email_system"`:

- `email_enabled` — enable/disable the entire system
- `email_save_body` — save full email body vs preview only
- `email_save_headers` — save email headers
- `email_ses_events` — enable AWS SES event processing
- `email_retention_days` — days to keep emails (default: 90)
- `aws_ses_configuration_set` — AWS SES configuration set name
- `email_compress_body` — remove the stored body after N days
- `email_auto_cleanup_enabled` — nightly retention cleanup by `RetentionWorker` (default: **false**)
- `email_auto_body_removal_enabled` — nightly stored-body removal by `RetentionWorker`, only while `email_save_body` is on (default: **false**)
- `email_archive_to_s3` — enable S3 archival
- `email_s3_bucket` — S3 bucket archives are written to
- `email_s3_integration` — Integrations connection that signs archive uploads (unset = ExAws env/instance-role chain)
- `email_sampling_rate` — percentage of emails to fully log
- `email_create_placeholder_logs` — create placeholder logs for orphaned events
- `sqs_polling_enabled` — enable SQS polling
- `sqs_polling_interval_ms` — polling interval
- `email_queue_enabled` — hand outgoing mail to the `:emails` Oban queue (default: **true**, but inert unless the host declared the queue)
- `email_queue_auth_mail` — queue authentication mail too (default: false)

### File Layout

```
lib/
├── mix/tasks/phoenix_kit_emails.install.ex  # Install mix task
└── phoenix_kit/modules/emails/
    ├── emails.ex                    # Main module (PhoenixKit.Module behaviour)
    ├── application_integration.ex   # Provider registration on startup
    ├── aws_integrations.ex          # Shared active-AWS-account resolution
    ├── aws_request.ex               # SQS requests via core's AWS.Request when core has it
    ├── provider.ex                  # PhoenixKit.Email.Provider implementation
    ├── log.ex                       # Log Ecto schema
    ├── event.ex                     # Event Ecto schema
    ├── template.ex                  # Legacy template row (read-only)
    ├── email_log_data.ex            # EmailLogData struct
    ├── templates.ex                 # send_email/4 + legacy defaults/rows for the export
    ├── interceptor.ex               # Before/after send hooks
    ├── queue.ex                     # Send-queue decision (maybe_enqueue/2) + settings
    ├── send_job.ex                  # Oban worker that delivers one queued message
    ├── status.ex                    # Runtime status snapshot for the settings card
    ├── metrics.ex                   # Analytics and engagement metrics
    ├── archiver.ex                  # Cleanup, compression, S3 archival
    ├── archive_worker.ex            # Hourly Oban cron that calls the archiver
    ├── retention_worker.ex          # Nightly opt-in cleanup/body removal (oban_crons/0)
    ├── rate_limiter.ex              # Recipient blocklist (+ unapplied check_limits/1)
    ├── sqs_processor.ex             # SQS message parsing/processing
    ├── sqs_polling_job.ex           # Oban-based SQS polling
    ├── sqs_polling_manager.ex       # Oban polling lifecycle
    ├── supervisor.ex                # OTP Supervisor for SQS pipeline
    ├── table_columns.ex             # Column definitions for admin tables
    ├── paths.ex                     # Centralized URL path helpers
    ├── utils.ex                     # Shared utilities
    └── web/
        ├── routes.ex                # Public route generation
        ├── webhook_controller.ex    # AWS SNS webhook handler
        ├── export_controller.ex     # CSV/JSON export
        ├── metrics.ex               # Dashboard LiveView
        ├── emails.ex                # Emails list LiveView
        ├── details.ex               # Email details LiveView
        ├── queue.ex                 # Queue LiveView
        ├── blocklist.ex             # Blocklist LiveView
        ├── settings.ex              # Settings LiveView
        └── email_tracking.ex        # Email tracking LiveView
```

## Critical Conventions

- **Module key** must be consistent across all callbacks: `"email_system"`
- **UUIDv7 primary keys** — all schemas use `@primary_key {:uuid, UUIDv7, autogenerate: true}` and `uuid_generate_v7()` in migrations (never `gen_random_uuid()`)
- **Automatic deletion is opt-in** — anything that deletes or strips data on a schedule runs only behind its own switch, default `false` on every install and on upgrade (`RetentionWorker`); a retention period alone deletes nothing
- **Oban workers** — SQS polling uses Oban workers; never spawn bare Tasks for async event processing
- **Centralized paths via `Paths` module** — never hardcode URLs or route paths in LiveViews or controllers; use `Paths` helpers or `PhoenixKit.Utils.Routes.path/1` for cross-module links
- **Admin routes from `admin_tabs/0`** — all admin navigation is auto-generated by PhoenixKit Dashboard from the tabs returned by `admin_tabs/0`; do not manually add admin routes elsewhere. See `phoenix_kit/guides/custom-admin-pages.md` for the authoritative reference (including why parent apps must never hand-register plugin LiveView routes)
- **Public routes from `route_module/0`** — the single public entry point is `Web.Routes`; `route_module/0` returns this module so PhoenixKit registers public routes automatically
- **LiveViews use `PhoenixKitWeb` `:live_view`** — this module uses `use PhoenixKitWeb, :live_view` for correct admin layout integration (sidebar/header)
- **Navigation paths**: always use `PhoenixKit.Utils.Routes.path/1`, never relative paths
- **`enabled?/0`**: must rescue errors and return `false` as fallback (DB may not be available)
- **Provider registration is automatic** — `ApplicationIntegration.register()` is called during `Supervisor.init/1`; the host app does not need to configure the provider manually
- **Settings via PhoenixKit Settings** — all config is stored in the PhoenixKit settings system, not in application env; use `Emails.get_config/0` and related functions
- **LiveView assigns** available in admin pages: `@phoenix_kit_current_scope`, `@current_locale`, `@url_path`

## Content-Security-Policy

The admin pages must work under a host policy that allows inline code by nonce only (core: `guides/content-security-policy.md`). `test/csp_inline_tags_test.exs` enforces it.

- **No inline event handlers** (`onclick=` …): no nonce covers an attribute. Use a `phx-` binding or a `Phoenix.LiveView.JS` command. A daisyUI dropdown that closes after a choice takes core's `data-pk-blur` on its `<ul>` (a listener in `phoenix_kit.js` since core 3.10.0, below this package's floor). A wrapper that keeps a click away from a clickable row takes `phx-click={%Phoenix.LiveView.JS{}}`: never `event.stopPropagation()`, which also hides the click from LiveView.
- **An inline `<script>` / `<style>` on a page needs the nonce** from `PhoenixKitWeb.CSP.nonce/1` (in core since 3.10.0, below this package's floor). There is none today, and the module ships no JavaScript.
- **E-mail bodies are exempt** (`templates.ex`): a message is not a page. Never put a nonce into one.

## Tailwind CSS Scanning

This module implements `css_sources/0` returning `[:phoenix_kit_emails]` so PhoenixKit's installer adds the correct `@source` directive to the parent's `app.css`. Without this, Tailwind purges CSS classes unique to this module's templates.

## Versioning & Releases

### Tagging & GitHub releases

Tags use **bare version numbers** (no `v` prefix):

```bash
git tag 0.1.1
git push origin 0.1.1
```

GitHub releases are created with `gh release create` using the tag as the release name. The title format is `<version> - <date>`, and the body comes from the corresponding `CHANGELOG.md` section:

```bash
gh release create 0.1.1 \
  --title "0.1.1 - 2026-03-28" \
  --notes "$(changelog body for this version)"
```

### Full release checklist

1. Update version in `mix.exs`
2. Add changelog entry in `CHANGELOG.md`
3. Run `mix precommit` — ensure zero warnings/errors before proceeding
4. Commit all changes: `"Bump version to x.y.z"`
5. Push to main and **verify the push succeeded** before tagging
6. Create and push git tag: `git tag x.y.z && git push origin x.y.z`
7. Create GitHub release: `gh release create x.y.z --title "x.y.z - YYYY-MM-DD" --notes "..."`

**IMPORTANT:** Never tag or create a release before all changes are committed and pushed. Tags are immutable pointers — tagging before pushing means the release points to the wrong commit.

## Testing

### Structure

```
test/
├── test_helper.exs                          # ExUnit setup
├── phoenix_kit_emails_test.exs              # Unit tests (behaviour compliance)
└── phoenix_kit_emails_integration_test.exs  # Integration tests
```

### Running tests

```bash
mix test                                        # All tests
mix test test/phoenix_kit_emails_test.exs       # Unit tests only
mix test test/phoenix_kit_emails_integration_test.exs  # Integration tests only
```

## Pull Requests

### Commit Message Rules

Start with action verbs: `Add`, `Update`, `Fix`, `Remove`, `Merge`.

### PR Reviews

- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

### Review file format

```markdown
# Code Review: PR #<number> — <title>

**Reviewed:** <date>
**Reviewer:** Claude (claude-opus-4-6)
**PR:** <GitHub URL>
**Author:** <name> (<GitHub login>)
**Head SHA:** <commit SHA>
**Status:** <Merged | Open>

## Summary
<What the PR does>

## Issues Found
### 1. [<SEVERITY>] <title> — <FIXED if resolved>
**File:** <path> lines <range>
<Description, code snippet, fix>
**Confidence:** <score>/100

## What Was Done Well
<Positive observations>

## Verdict
<Approved | Approved with fixes | Needs Work> — <reasoning>
```

Severity levels: `BUG - CRITICAL`, `BUG - HIGH`, `BUG - MEDIUM`, `NITPICK`, `OBSERVATION`

When issues are fixed in follow-up commits, append `— FIXED` to the issue title and update the Verdict section.

Additional files per PR directory:
- `README.md` — PR summary (what, why, files changed)
- `FOLLOW_UP.md` — post-merge issues, discovered bugs
- `CONTEXT.md` — alternatives considered, trade-offs

## External Dependencies

- **PhoenixKit** (`>= 3.14.1 and < 4.0.0`) — Module behaviour, Settings API, shared components, RepoHelper, Utils (Date, UUID, Routes), Users.Auth.User, Users.Roles
- **Phoenix LiveView** (`~> 1.1`) — Admin LiveViews
- **Oban** (`~> 2.20`) — Background job processing (SQS polling)
- **ExAws** (`~> 2.4`) + SQS/SNS/STS/S3 — AWS integration
- **NimbleCSV** (`~> 1.2`) — CSV export
- **No Jason requirement:** our own code uses the built-in `JSON`. ExAws still uses Jason by default; `swoosh` and `req` bring it
- **Saxy** (`~> 1.5`) + **SweetXml** (`~> 0.7`) — XML parsing for AWS responses
- **ex_doc** (`~> 0.39`, dev only) — Documentation generation
- **credo** (`~> 1.7`, dev/test) — Static analysis
- **dialyxir** (`~> 1.4`, dev/test) — Type checking
