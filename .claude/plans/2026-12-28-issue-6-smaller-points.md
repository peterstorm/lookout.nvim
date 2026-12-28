# Issue #6, part 5: the smaller points (2026-12-28)

- **Branch:** `fix/issue-6-smaller`, on top of part 4 (#12).
- **Scope:** the group "Smaller" of issue #6.

| Defect | Repair and invariant |
| --- | --- |
| `kept_of` in `init.lua` is annotated `string[]` | it is `lookout.KeptCheckout[]` |
| `requests_viewer` reads a field no query asks for | only `reviewRequests` decides; the fixtures hold what the query asks for |
| a lost ref lock is recognised by git's English words, which git translates | git runs with `LANGUAGE=C`, gettext's own variable: messages untranslated, the text's locale untouched |
| a run answered after the kill grace leaves its pipes open | they are closed with the answer, also when a process git left behind still holds them |
| `base_lines` drops the error of its second read | that error is the answer: the first may be no more than an absent file |
| an item another session edited twice is reported as replaced | `older_revs`: an item names the revs it knowingly replaced, not only the last. A rev replaced blind is in none of them, so a real loss is still told |
| saving flushes to disk synchronously | the file is written, flushed and renamed off the main loop |

What the last one needed:

- **Turns.** A save now takes time, so the calls on one review file take turns in this Neovim, a load included.
- **The edit first.** `ReviewState:apply` holds and shows an edit at once and saves it on its turn. Before, a second key pressed during a slow save would have acted on the state before the first.
- **The lock is freed off the main loop**, so a prompt in this Neovim never blocks another one's save.
- **Quitting waits** (`VimLeavePre`, at most 10 s). Without it, an edit made just before `:qa` was lost: seen in a real Neovim with a 400 ms flush.
- **Closing the tab at once** (`q` right after `<Space>` or a saved draft) still records the last-reviewed head, and a save that failed is still said. Both come through the await's `dispose`, so the save queue stays the only effect flow a tab starts (FR-032).
- A defect in a claim or settle answers `local_failed` and surfaces, where the store used to raise into its caller.

## Not covered

- Reading a review file, and creating its directory and lock file, are still done on the main loop: none of them waits for a flush.
- The design points of issue #6.

## Validation

- Each defect with a visible effect has cases that fail on part 4's code and pass here (the annotation has none).
- The whole suite on nightly and on 0.10.4, and the type check.
- By hand: a real git in German, and a real Neovim quitting right after an edit.
