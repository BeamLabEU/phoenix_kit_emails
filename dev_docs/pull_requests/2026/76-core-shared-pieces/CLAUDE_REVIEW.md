# PR #76: Use core's shared pieces: migration reader and components

- **Author:** Max Don (mdon)
- **PR:** https://github.com/BeamLabEU/phoenix_kit_emails/pull/76
- **Reviewed at:** `c8535e6`, 2026-12-31 (open)
- **Reviewer:** Claude (claude-opus-5-6)
- **Verdict:** good to merge on core 3.15.0, with the fixes below.

The migration version is read through core's `ModuleChain`, which raises when the catalog cannot be read
instead of answering 0. Two dialogs, the blocklist search and pager, two empty states and the sort handling
use core's components.

## Findings

### 1. BUG - MEDIUM: the core floor admitted cores this code cannot compile on - FIXED in `4ff68e3`

The PR calls `ModuleChain` and `SortParams`, new in 3.15.0, and left the pin at `>= 3.14.1`. The floor is now
`>= 3.15.0 and < 4.0.0`, in `mix.exs`, `core_pin_conformance_test.exs` and AGENTS.md.

### 2. BUG - MEDIUM: the new version tests never ran - FIXED in `4ff68e3`

They were tagged `needs_unreleased_core` and excluded by default. The tag and the exclusion are gone.

### 3. IMPROVEMENT - MEDIUM: the date range dialog closed with a toggle - FIXED in `4ff68e3`

`on_close` was `toggle_custom_range`. Core's modal can push its close event after Apply has already closed the
dialog on the server, and a toggle would then open it again. Closing is now its own event,
`close_custom_range`, which can arrive twice.

### 4. IMPROVEMENT - MEDIUM: the swapped sort, search and pager had no test - FIXED in `4ff68e3`

Tests now cover the sort toggle, a sort by an unknown or crafted column, the clear button and the pager's
events.

### 5. NITPICK: two empty states were left on the Queue page - FIXED in `4ff68e3`

They were the same markup the PR replaced on the other lists. The content of the two swapped dialogs was also
indented for its old wrapper.

### 6. NITPICK: `down/1` ignores `:version` in a map - not changed

`ModuleChain.prefix!/1` takes a map or a keyword list, while `up/1` and `down/1` read `:version` from a keyword
list only. This is older than the PR, and core's update task passes a keyword list.

## Checked and correct

- The reader keeps the `pke_schema:` marker, and a table with no marker still reads 0.
- `ModuleChain` refuses a prefix with upper case or over 20 bytes. Core's own install refuses the same ones.
- An unknown sort column keeps the current sort. No atom is made from the parameter.
- The clear button sends `filter_search` with an empty term, which the existing handler reads.
- `mix.lock` conflicted with `65b2af6` on main. Main's versions, the newer ones, were kept.
