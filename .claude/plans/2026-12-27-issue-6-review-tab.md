# Issue #6, part 2: the review tab (2026-12-27)

- **Branch:** `fix/issue-6-review-tab`, on top of part 1 (#9).
- **Scope:** the group "The review tab" of issue #6.

| Defect | Repair and invariant |
| --- | --- |
| in the base window of a split, `gF`, `gx` and the next `<CR>` take the base's line number for the head's | the press names its buffer; Review translates the base's line once, and `gx` there opens the base's page at the file's path there |
| `gx` in a branch review names a working-tree line at the last commit | the line is translated to the commit's, a rename is followed to its old path, and a file in no commit yet is said to have no page |
| `gF` on a file that is gone from disk opens an empty buffer | the view answers whether there is such a file, and Review says when there is not |
| editing a renamed file in a branch review shows it as all added | `BranchEdit` carries the file's path at the merge base |
| two quick edits of one file can apply in the wrong order | one file's edits are taken one after another; of those waiting only the last. The lines a note was last placed on come from Review, not from a second memory in BranchReview |
| a failed read of the last-reviewed head looks like "never reviewed", and a failed write like a recorded head | `unread` is a state of its own that `cas_old` refuses; `recorded` follows the write's answer; the next review work tries again |
| a reload that fails after `R` leaves the old head's file and data under the new header | everything of the old head goes: the panel is the header, the pane is empty, and the handle, the placements and the pane change target together |
| repeated `<CR>` jumps to a line of the previous view | changes are walked only in the view the file was opened in |
| `:Review worktree` overtaken by `R` ends without a message | the checkout is taken with what `R` brought; a PR found closed is said, and its checkout released |
| a lookout key on a reviewed file in another tab acts on the latest review tab | a buffer's maps are those of the tab it is used in; elsewhere it has none |
| `c`, `S` and `C` say nothing when the pane shows no file | they say so |
| narrowing, or the interdiff, leaves the pane on the whole PR's diff (the maintainer decided: it follows) | every view key ends in `follow_view`: the file the pane is on, as the view has it, else the view's first, else none (`file_in_view`, the first load's rule too). The cursor stays on the same code |

Found on the way:

- `gx` on a file the head deleted opened a page that does not exist. It opens the base's.
- `R` at the same head while a file was being opened went back to the file before it. It reads the one being opened.
- `R` on a pushed head that changes no file left the old head's file in the pane. It empties it.

## Not covered

- The remaining groups of issue #6: the file pane, overlay, setup and health, the smaller points, and the design points.

## Validation

- Each new case fails on part 1's code and passes here.
- The whole suite on nightly and on 0.10.4, and the type check.
