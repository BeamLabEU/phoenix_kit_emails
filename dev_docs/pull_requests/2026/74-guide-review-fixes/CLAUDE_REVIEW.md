# PR #74: Fix guide review findings: hidden body removal, exports, wording

- **Author:** Max Don (mdon)
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/74
- **Reviewed at:** `7473302`, 2026-12-30 (open)
- **Reviewer:** Claude (claude-opus-5-6)
- **Verdict:** good to merge, with the fixes below.

Nightly body removal runs only while bodies are saved, a cut logs export says so in its name and on the
page, the blocklist export follows the page's filters, and several texts are corrected.

## Findings

### 1. BUG - MEDIUM: turning off Save Email Bodies silently stopped the removal of stored bodies - FIXED in `038b47a`

An admin with automatic removal ticked who then stops saving bodies keeps every body already stored, until
its log is deleted. Before the PR they were still removed. Nothing on the page said this had changed, and
the manual button is hidden in the same state. Not deleting is the safe direction, so the rule stays. The
settings page now shows that removal is paused, and until when the bodies stay. README, AGENTS.md and the
module docs name the condition.

### 2. IMPROVEMENT - MEDIUM: the Send Test text promised too much - FIXED in `038b47a`

It said the test goes out "through the same provider and settings as every other email from this site". The
test uses `Mailer.deliver_email/2`, the default setup. Mail sent with `deliver_via_integration/3` uses its
own connection, which the test does not touch. The text now says so (et and ru too).

### 3. IMPROVEMENT - MEDIUM: the export note on the Emails list had no test - FIXED in `038b47a`

Tests now cover the note above the cap, and its absence when filters bring the list under it.

### 4. NITPICK: the blocklist export does not follow the page's sort order - not changed

The file holds the same rows, newest first. A spreadsheet can sort it.

## Checked and correct

- The Emails list and the logs export apply the same filters, so the count in the note matches the file.
- The blocklist page and its export agree on search, reason and status. Export Selected still includes a
  selected expired block, and a bare URL still includes expired blocks.
- Core checks to, cc and bcc against the blocklist without asking whether the module is on.
- `oban_crons/0` declares `ArchiveWorker` hourly, and `mix phoenix_kit.update` adds missing entries. An
  entry the host commented out is not added again.
- `Settings.prune_enabled?/1` is uncached and reads as off when the setting cannot be read.

## Verification

With the fixes: 12 doctests and 1,267 tests, 0 failures, and `mix precommit` passes. The PR alone: 1,264
tests, 0 failures. Nothing was tried in a browser.
