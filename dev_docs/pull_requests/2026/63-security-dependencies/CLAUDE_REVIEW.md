# Code Review: PR #63 — Update db_connection to 2.10.3 and mdex to 0.15.0 (security advisories)

**Reviewed:** 2026-12-05
**Reviewer:** Claude (claude-fable-5-2)
**PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/63
**Author:** Tymofii Shapovalov (timujinne)
**Head SHA:** 5acffbff4328cdc20c72f263dd126fa551346f3e
**Status:** Merged (13ba783), unreleased

## Summary

A lock-only update in two commits: `db_connection` 2.10.2 → 2.10.3
(EEF-CVE-2026-133555), and `mdex` 0.14.8 → 0.15.0 with `mdex_native`
0.3.3 → 0.3.5. `mix.exs` is untouched.

`main` had already taken the same three entries in `e80f505`, so the merge
commit changes no file (`git diff 13ba783^1 13ba783` is empty). The PR's
effect on the tree is nil; what it adds is the record of why those versions
were raised.

## Issues Found

None.

## Checked

- **The PR's own diff** is six lines of `mix.lock` and nothing else.
- **MDEx 0.15 removes the `~m` sigil.** This package has no MDEx call and no
  `~m` in `lib/` or `test/`. The two locked dependencies that use MDEx (`leaf`,
  `phoenix_kit`) have no `~m` or `sigil_m` in their sources either.
- **The lock has moved on since.** `26f081a` raised `mdex` to 0.15.1 and
  `mdex_native` to 0.3.6; `db_connection` is still 2.10.3. Both advisories
  stay covered.
- **`mix hex.audit`** on current `main` with PR #64 merged in: "No retired or
  security advisory packages found".
- **The CHANGELOG** has the entry under Unreleased → Security.

Codex's review of this PR fixed an unrelated teardown race in
`code_review_integration_test.exs`; see `CODEX_REVIEW.md`.

## Verdict

Approved. Nothing to fix.
