# Code Review: PR #61 — Remove address verification from the module

**Reviewed:** 2026-12-05
**Reviewer:** Claude (claude-fable-5-2)
**PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/61
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** c807dc0aab43c2f29971c4b594c72f73fcbb07f3
**Status:** Merged (026e57a), released in 0.8.0

## Summary

Removes the address verification feature: the `Verification` API and its four
Oban workers, the "Mailbox verification (SMTP)" settings section, the SMTP
runner script with its download route, the two machine-API tools, the word
lists under `priv/email_verification/`, and the `email_verification` queue.
117 files, about 42,000 lines deleted.

The migration chain keeps V4 and V5 as empty versions, so a database stamped
`pke_schema:4` or `pke_schema:5` still reads correctly. No statement creates,
alters or drops a verification table; existing tables and rows stay.

This review is late: the PR merged on 2026-10-29 and shipped in 0.8.0 on
2026-11-11. It was read against the merge diff and against current `main`
(26f081a), which is what hosts run. Codex reviewed it at merge time and fixed
two things (the README upgrade procedure, and row-snapshot assertions in the
preservation test); those are in `CODEX_REVIEW.md` and are not repeated here.

## Issues Found

None.

## Checked

- **No reference to the removed code is left in `lib/`.** A search of current
  `main` for `Verification`, `email_verify`, `runner`, `api_tools` and
  `oban_queues` finds only the migration moduledoc that explains the empty
  versions.
- **The package no longer ships the removed assets.** `priv/` holds `gettext`
  only, `docs/` is gone, and `mix.exs` names neither in `files:` or `extras:`.
- **Gettext is clean.** The `.pot` and the three `.po` files have no obsolete
  (`#~`) and no fuzzy entries.
- **The chain creates nothing for V4/V5.** `up_statements/2` has no
  owned-table step and `@owned_columns` / `@owned_indexes` carry no entry for
  either version. `down_statements/2` writes the marker and the V3 rewrite
  only, so no path drops a verification table.
- **Callbacks.** `oban_queues/0` and `api_tools/0` are gone together with
  their only content, and `settings_sections/0` no longer lists the removed
  component.
- **Test-only leftovers are gone too:** `lazy_html` and its three lock
  entries, the bcrypt cost, the fake resolver and the LiveView test endpoint
  in `config/test.exs`, and the `:external` / `:pwsh` exclusions in
  `test_helper.exs`.
- **Host-facing notes exist where a host reads them.** The 0.8.0 CHANGELOG
  entry names the removed API, workers, queue and settings, and points to the
  README section "Upgrading after address verification was removed".
- **Tests.** The suite on current `main` with PR #64 merged in: 12 doctests,
  954 tests, 0 failures (19 skipped, all from #64). This includes
  `migration_removed_tables_test.exs`.

## Observations (no change requested)

- **Upgraded databases keep six unused tables and the `email_verify_*`
  settings rows.** Nothing reads them and nothing offers to remove them. That
  is the right default, because dropping a host's data is the host's call, and
  both the README and the CHANGELOG say the data stays. A host that wants the
  space back drops the tables by hand.
- **Jobs of the removed workers left in `oban_jobs` fail as unknown workers**
  if the `email_verification` queue is still declared. The README procedure
  covers this (cancel them before updating). There is no code-side guard, and
  none is worth adding for a feature that existed for one release cycle.

## What Was Done Well

- Keeping V4 and V5 as numbered, empty versions avoids renumbering V6 and
  keeps every existing marker meaningful.
- The removal is complete in one PR: code, routes, settings, assets, tests,
  test config and dependencies went together, so nothing half-removed reached
  a release.

## Verdict

Approved. No finding beyond the two Codex already fixed.
