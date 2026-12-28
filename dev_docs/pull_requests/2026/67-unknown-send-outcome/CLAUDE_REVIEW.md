# PR #67: Fix a message of unknown outcome being sent again

- **Author:** timujinne
- **Reviewed at:** `bc6a85987`, 2026-12-28, merged locally with `main` and #66
- **Verdict:** good to merge, no blocking finding.

`SendOutcome.classify/1` is asked by both the job and the inline path, lists the shapes that may have
been delivered, and leaves every other reason on retry. The choice is right for this package: a wrong
cancel loses a message, a wrong retry sends it twice. HTTP error structs are matched by name, so an
older Finch still compiles.

## Behaviour to know about

- **A connection that breaks off once the SMTP session is open is no longer retried**, also when it broke
  before the body was sent, because gen_smtp does not tell the two apart. Such a message is not sent
  again automatically; its row reads `delayed` with the reason.
- That row stays `delayed`: it has no provider message id for a later notice to find it by.
- A dropped or timed-out HTTP request is mostly still retried, as the PR says.

## Findings

None in the PR. The log lines and job results it moved still carried the raw reason; see the review of
#66 for the fix, which is on top of both.

## Not checked

A real provider.
