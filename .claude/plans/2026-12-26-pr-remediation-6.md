# PR #5 remediation, sixth Fix Round (2026-12-26)

- **Branch:** `refactor/deepen-placement-async`, PR https://github.com/peterstorm/lookout.nvim/pull/5, base `feat/lookout-v1`. Earlier rounds: `2026-12-26-pr-remediation.md`, `-2.md` to `-5.md`.
- **Reviewed commit:** `1f961de`, the fifth round's fixes. **Scope:** `lua/lookout/orchestrator/checkouts.lua` and `lua/lookout/shell/file_pane.lua`, one slice of kind `code`.
- **Review run:** `.claude/reviews/review-and-fix-runs/pr5-fix5`. 1 surviving critical, 0 refuted, 9 advisories, all deferred in `pr5-fix5-disp`.
- **The user asked for this round:** fix the critical and the unsaved-edits advisory, and file the other minor findings as an issue. No further review, by the user's decision.

| Finding | Defect | Repair and invariant |
| --- | --- | --- |
| `code-reviewer-1` (critical) | after the user closed the split's head window, `tab.pane` answers the old base window; `show_file` closes it with the old split and then draws in it | `group.half-closed-split`: what is left of a split without its head window is no pane; it goes before the pane's window is chosen |
| `code-reviewer`, `checkouts.lua` (advisory) | a closed PR's checkout is removed although a file in it has unsaved edits in Neovim, and `:w` can no longer write it | a checkout is removed only when this Neovim has nothing left to write there; asked last, right before the removal |

- The engine attributes the critical to the fifth round, whose line it names. It is older: `origin/feat/lookout-v1` fails the same way. The third round's review had it as an advisory, deferred.
- Unsaved edits in another Neovim are not seen.
- Historical RED: the new cases of `file_pane_spec`, `checkouts_spec`, `buffers_spec`, `health_spec` and `review_wiring_spec` failed on the reviewed code.

## Validation

The whole suite on the installed Neovim, on 0.10.4 and with a second seed, the type check, `helper change-check`, and CI.

The first CI run failed one new case on all three Linux jobs. CI runs every spec in one Neovim; the local runs gave each spec file its own. `history_wiring_spec` replaced fugitive's `FugitiveGitDir` and then deleted it, while the autocommands of the fugitive an earlier spec had loaded still called it, so the new case's `:write` raised. The stand-in now lives in `vim.fn` alone. Users could not meet this: fugitive never deletes that function.
