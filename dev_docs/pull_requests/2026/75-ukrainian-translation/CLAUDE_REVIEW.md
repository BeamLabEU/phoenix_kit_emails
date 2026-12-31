# PR #75: Add Ukrainian (uk) translation

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/75
- **Reviewed at:** `98e202a`, 2026-12-31 (open)
- **Reviewer:** Claude (claude-opus-5-6)
- **Verdict:** good to merge, no finding.

Adds the `uk` catalogue (578 entries), a test that holds it to `default.pot`, and `uk` in the send error
message tests. No code under `lib/` changes.

## Checked and correct

- The catalogue still matches `default.pot` after PR #76 changed it: `mix gettext.extract --merge` reports 0
  new, 0 removed and 0 fuzzy messages for `uk`. Only source references moved.
- `uk_locale_test.exs` covers the msgid set, empty and fuzzy entries, the placeholders of every plural form
  and the three plural forms.

The wording was not reviewed again: the PR has two rounds of review of the translation itself.
