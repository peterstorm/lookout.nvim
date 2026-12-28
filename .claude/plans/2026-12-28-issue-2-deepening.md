# Issue #2: the deepening pass (2026-12-28)

- **Branch:** `refactor/issue-2-deepening`, on `main` after #15.
- **Scope:** the architecture advisories of issue #2. Decisions: ADR-0035, and the table in ADR-0030.

| Advisory about | What owns it now |
| --- | --- |
| `review.lua`: five jobs in one closure | the tabs stay; seven parts: `review_{reads,checkout,loads,record,edits,links,pick}` |
| `comments.lua`: the LC-1 driver | `comments_submission`, behind `press` and `confirm`; its reads in `comments_reads` |
| `interdiff.lua`: a pass-through | deleted; `review_reads.since` |
| the reviewed head recorded from two places | `review_record`, the only caller of `Reviewed` for a tab |
| `init.lua`: directories, registry, seam | `shell/git_dirs`, `setup/{sessions,review_seam,registration}` |
| the review seam failing at run time | `setup` raises when a provider is missing |
| three scans for the tab's owner | `review_seam.of_tab` |
| a table per target kind in eight modules | `core/target_kind.total`; a table that misses a kind raises at load |
| key clashes in three mechanisms | `core/key_clashes` |
| `gh_parse`: parsing and failures | `gh_json`, `gh_run` |
| `branch_review`'s pure half | `core/hunks.buffer_diff`; the rest went in ADR-0031 |
| `OpenPrByline.reviewed` optional | it is the review's own `ref` |
| help and log view; thread and submit view | `shell/list_float`, `shell/float_pair` |
| `peek.lua`'s cards; the submit view's text | `core/peek_card`, `core/submit_summary` |
| `process.lua`'s spawner, reached by `debug` | `process.new` takes it |
| the gitcmd header parsed by its test | where `--` stands is the spec's data |
| whose keys a shared buffer has | `core/review_keys.claim_of`, `claim_followed` |

## Settled before this branch

The claim decision (`review_doc.claim`), the placement rule and the draft drift (ADR-0029, ADR-0031), the DECODERS table,
git's and gh's output parsers, the store's saved revs, the working tree's files and the relay rules (ADR-0030), and the
module stubs in `history_wiring_spec` (#3).

## Left on purpose

- `ReviewView.interdiff` holds a copy of the baseline (ADR-0027): the view is whole without the review, and `with_ref`
  moves both.
- `comments_submission`, `comments_reads`, `review_links` and `review_pick` are tested through their owners.

## Behaviour that changed

- `setup` raises when no wiring module provides Review's parts or the catch-up.
- A key-clash message names every pair of settings that meet, and the buffers where they do.
- `:Review pick` puts my PRs first by GitHub's own flag, not by comparing logins.
