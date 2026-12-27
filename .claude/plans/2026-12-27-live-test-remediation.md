# What the first use on the real GitHub found (2026-12-27)

- **Branch:** `fix/live-test-findings`, base `feat/lookout-v1` at `4b95317`.
- **How it was tested:** lookout alone in a clean Neovim, driven by keys, on a private test repository with one merged and two open PRs: overlay, peek, blame, review, comments, suggestions, submission, replies, pushes under drafts, interdiff, private checkout, branch review, catch-up, notes and the health check. The suite uses a stand-in for `gh` that accepts any variable, so it could not see the first defect.
- **Also fixed here:** the points of issue #6 that lose or repeat something the user wrote.

| Found by | Defect | Repair and invariant |
| --- | --- | --- |
| live | a comment on a whole file makes GitHub refuse the whole review | it goes into the review body (ADR-0033); an `InlineThread` is always on lines |
| live | closing an empty composer stores a draft, and GitHub refuses a review holding an empty comment | a draft that says nothing is not kept (`drafts.is_blank`) |
| live | a draft written before a push is posted in the body at its old line, though the panel shows the new one | a submission takes each draft on the lines it stands on now (`drafts.follow`) |
| live | posted comments show as threads only after `R` | the threads are read again once a review is posted |
| live | the two side-by-side windows fold different lines and do not line up | both fold the render's unchanged runs (`file_pane.base_folds`) |
| live | the thread peek stays on screen after leaving its window | it closes on `WinLeave` |
| live, #6 | a closed PR's private checkout is removed with the ignored files in it, a `.env` for one | it is kept and the health check lists it (`WorktreeState`) |
| #6 | an outdated suggestion turned into a file comment loses the lines it proposed | they are quoted after the original code |
| #6 | a failed save is not said when the tab closed meanwhile | it is said |
| #6 | a stored unsent reply that cannot be read is erased with only a log line | it is announced like a draft or a note |
| #6 | a review that GitHub answered but lookout could not read counts as not posted, so it can be sent twice | `submit.match` answers `unsure`, and nothing is sent |
| #6 | sending again after a change of a draft or of the head repeats the old text beside the new | the record holds the typed body; the drafts' sections are made anew |

## Not tested on the real GitHub

Approve and Request changes, and how another author's PR looks: they need a PR by someone else, and the test account had no second author.

## Validation

- Each new case fails on `4b95317` and passes here.
- The whole suite on nightly and on 0.10.4, and the type check.
- Every row marked "live" was tried again on the test repository, and the posted review read back from GitHub's API.
