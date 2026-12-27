# Issue #6, part 1: comments, threads and submitting (2026-12-27)

- **Branch:** `fix/issue-6-comments-submission`, base `main` at `fb356ca` (v0.1.0).
- **Scope:** the points of issue #6 that can lose, hide or misreport what the user or a reviewer wrote: the groups "Submitting a review" and "Threads", and what was left of "Text or work that can be lost".

| Defect | Repair and invariant |
| --- | --- |
| two reviews with the same text and number of comments are taken for each other: when the second never arrives, its drafts are deleted | the record holds its comments and `submit.match` compares them |
| a review that never arrived is planned for the account it was written as and sent as another | the login is read for every send; `submit.replacement` answers `other_account` and nothing is sent |
| a draft on the base's side goes inline on other code after the PR's base changed | `submit.placeable` holds the base's code and `inline_thread` compares it; the draft goes into the body with its code |
| after a failed save, submitting says that another session changed the drafts | a claim saves the edits first and answers that failure |
| an answer that comes after the tab closed is nowhere | one that did not post is in the log; still nothing is said (FR-034) |
| `submit_unknown` often has no cause | it carries one, and it is said and logged |
| an older read of the threads overwrites a newer one, or a reply posted meanwhile | the read started later stands, and one that a reply or toggle was answered beside is made again |
| comments past the first 100, and threads that cannot be read, are only in the log | the conversation ends with how many are missing and where; unread threads are counted in a warning |
| relay sends the comments shown when the float was entered | it sends those shown at the press |
| `C` converts a draft that still stands on its lines, and says nothing on a note or a file draft | only an outdated draft is converted; the others say why |
| `y` with no notes empties the register | it is left alone, with a message |
| unsaved edits in another Neovim do not keep a private checkout | its swap files are read (`buffers.unsaved_under`) |
| a rescued ref stays when a failed add left its checkout made | the next `create` drops it once the checkout stands on its commit |

## Decisions

- A record of v0.1.0 holds no comments and is matched by their count, as before. v0.1.0 reads a record that has them and ignores them.
- A comment edited on GitHub is compared by its path alone: refusing the match would post the review twice.
- No draft records the base its lines were counted in, so the check is on the code itself, not on the base's commit.

## Not covered

- An edit made in another Neovim less than `'updatetime'` ago, or without a swap file this Neovim can find, is not seen.
- The remaining groups of issue #6: the review tab, the file pane, overlay, setup and health, the smaller points, and the design points.

## Validation

- Each new case fails on `fb356ca` and passes here.
- The whole suite on nightly and on 0.10.4, and the type check.
- The reviews query was run against the real GitHub on the private test repository: a review's comments come back with the text that was sent, suggestion blocks included.
