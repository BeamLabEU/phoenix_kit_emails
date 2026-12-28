# PR #68: Fix the S3 integration choice never reaching the server

- **Author:** timujinne
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/68
- **Reviewed at:** `fdd796404`, 2026-12-28, merged locally with `main` and #69
- **Status:** Open
- **Verdict:** good to merge, no finding.

The LiveView client refuses a `phx-change` from a field outside a form, so the choice was never saved.
The select now has a form of its own.

## Checked

- `@id` is there for the form's id: `update/2` assigns everything the parent passes.
- The section has no other form around it, so nothing is nested.
- The handler already read `s3_integration` first, so the new payload needs no other change.
- It was the only such field: every other `phx-change` in `lib/` is on a form. The fields of this section
  that have no form use `phx-blur`, which works without one.
- The new test counts the forms open around each `phx-change` field, so it also catches the next one
  added to this section.

## Not checked

A live browser. The review on the PR reports the event arriving in one, with the default option only.
