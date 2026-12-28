# Issue #6, part 6: the design points (2026-12-28)

- **Branch:** `refactor/issue-6-design-points`, on `main` after part 5 (#13).
- **Scope:** the nine points under "Design points not in #2" of issue #6.

| Point | What owns it now |
| --- | --- |
| review tab state | `core/review_loaded`: one union for what is loaded. `orchestrator/review_loads`: which load wins (ADR-0034) |
| `Span` | `lookout.ReviewSpan`, `commits` or `worktree`, built only by `core/review_span`; `placement_span.of` is total |
| pins | the ObjectStore's `pin` answers a lease, which its holder lets go of once |
| open PRs | `Checkouts:cleanup_closed` reads them from the Session's index, as `release` does |
| pane record | `shell/file_pane` alone, which answers where a comment key acts (`place`) |
| `async.answering` | gone: an effect flow answers its caller with what it returns |
| rules outside core | `overlay_buffer`, `review_pages`, `checkout_mode`, `private_checkouts`, `actor`, and moves into `inline`, `threads`, `review_doc` and `target` (ADR-0030's table) |
| `refs/lookout` layout | `core/refs`, over the root in `core/path` |
| `ReviewDeps.branch`, `.interdiff` | required |

## Behaviour that changed

- A commit's or an interdiff's files answered after `R` found a pushed head that cannot be read are dropped. They raised.
- A comment key pressed in the panel acts in the pane. It took the tab's first window showing the file, which could be one the user opened.
- Cleaning up private checkouts goes by the open PRs as they are when its turn comes, and does nothing without a good index.
- An effect flow that returns no Result answers its caller `local_failed`.

## Not covered

- The helpers of `review.lua` and the test helpers: issues #2 and #3.

## Validation

- Each moved rule has its core spec; the case that raised fails on the code before it.
- The whole suite on nightly and on 0.10.4, one mixed run in one process, and the type check.
