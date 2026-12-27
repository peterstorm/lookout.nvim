# Issue #6, part 4: overlay, setup and health (2026-12-27)

- **Branch:** `fix/issue-6-overlay-setup-health`, on top of part 3 (#11).
- **Scope:** the group "Overlay, setup and health" of issue #6.

| Defect | Repair and invariant |
| --- | --- |
| the peek and the picker say "no open PR" while the PRs are loading, or after they could not be read | `Overlay:knowledge(bufnr)` says what is known (`lookout.OverlayKnowledge`), and `core/overlay.nothing_found` words it: "no open PR" is said only of an index that was read, with every PR's changes to the file read |
| a refresh whose index query fails drops the checkout's facts it read, so `HEAD` stays the old one | the facts are taken whenever they were read, whatever the index answered |
| a second `setup` with other options leaves the open review tabs to a wiring that is gone | a wiring module registers what it holds (`deps.on_replace`). All are asked first; one that refuses (text not saved or sent) keeps the running setup whole. Then each closes what it has open |
| a callback that raises stops the ones after it | every loop over registered callbacks calls them through `async.surfacing`: the error surfaces, the next runs |
| after a failed repository choice, `:Review <PR URL>` shows the usage line | with no repository chosen, a PR URL of any repository is that PR, so the command goes on and shows why the choice failed |
| a `.git` or `commondir` pointer that cannot be read is logged as empty or missing | the log names the cause: a read error, an empty file, a blank line, a path that does not resolve, or one that is no directory |
| a defect in the private checkouts is not logged | `CheckoutsPorts.log`: its traceback is in the log |
| `object_missing` does not say why the refetch failed | it carries `cause`, git's own words, on the same line |
| `:checkhealth` garbles keys with Ctrl or Alt, gives a removal command a space breaks, and lets one failed command hide another | keys are read from their raw form, the directory is one shell word, and non-zero exits are told per operation |
| Ctrl-C during a bounded wait is told as a timeout | `shell/wait` answers `done`, `timed_out` or `interrupted`, and each asker words the last |

Found on the way:

- An exit 1 that is an answer (`merge-base --is-ancestor`, a detached `HEAD`, a revision that does not exist) was logged as a failed run, so health named it. Each git command now says which exits are answers (`GitCmd.answers`).
- A peek or a pick in a buffer that was open before `setup` ran never read its PRs. The key enters the buffer now.
- After another `setup`, reads of the old overlay still in flight drew over the new one.

## Not covered

- Seven other flows answer a defect without a log port of their own: `hunk_cache`, `reviewed`, `targets`, `history`, `review_state` and the shell's `git` and `gh`. The error still surfaces with its traceback; it is only absent from `:Lookout log`.
- The remaining groups of issue #6: the smaller points and the design points.

## Validation

- Each defect has cases that fail on part 3's code and pass here.
- The whole suite on nightly and on 0.10.4, and the type check.
