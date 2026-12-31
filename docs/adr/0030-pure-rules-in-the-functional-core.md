# ADR-0030: Pure rules live in the functional core, and their edge tests are replaced

## Status
Accepted (2026-12-24)

## Context
`tests/core/purity_spec.lua` keeps I/O out of `lua/lookout/core/`. Nothing kept pure rules out of the edge. In v1, many rules that only read text or data were local functions of the shell, wiring and orchestrator modules that used them:

- `shell/git.lua` parsed git's output.
- `shell/gh.lua` decided whether a mutation had posted, been refused or ended unknown.
- `shell/store.lua` read a writer's saved revs and replaced those another session's save had overtaken.
- `wiring/integrations.lua` built relay diffs and found the thread under a selection.
- `wiring/history.lua` decided whether a blame belonged to another repository.
- `orchestrator/review.lua` chose a working tree's files.

A local function can only be tested through its module's port. A parser case needed a real repository, a classification case a stand-in `gh` process, and a relay case a buffer. Such tests are slow to run and awkward to write for malformed input, which is what these rules exist to handle.

Moving the rules carries two risks. Behaviour must stay identical to v1 (FR-001), and the suite may take at most 110% of its former wall time (NFR-003), so testing each rule both at the edge and in the core is not free. The decision was seeded as AD-2 in `.claude/plans/2026-12-19-deepen-placement-async.md`.

## Options Considered

1. **Move every rule that decides from text or data, and replace its edge tests** (chosen)
   - Pros: one answer to "where does this rule live". Cases are plain strings and tables, so malformed input is cheap to cover and to generate. Each rule has one production copy and one home for its tests.
   - Cons: a large move across the git, gh and store adapters at once. Deleting edge tests removes a safety net, so equality with v1 has to be shown another way.

2. **Move only the rules the refactor's task named**
   - Pros: a smaller change.
   - Cons: other pure readers stay at the edge, testable only through processes. The boundary would follow a task list rather than a principle.

3. **Move the rules and keep the edge tests beside the new core tests**
   - Pros: nothing is deleted, so the old tests vouch for the move.
   - Cons: each rule is tested twice, and changing it means changing both. The process-bound tests keep their cost, against NFR-003.

## Decision
**A rule that decides from text or data lives in `lua/lookout/core/`. The edge runs the effect and hands the result to the rule. A moved rule is tested only in its core spec.**

### Where the rules are

| Core module | Rules it gained | Edge that calls it |
|---|---|---|
| `git_parse` (new) | the readers of git's output (diff sections are `hunks`') and of the exits that are themselves an answer, and the wording of every failing exit | `shell/git.lua` |
| `gh_mutation` | how a mutation ended: `ending`, `rejection`, `refusal`, `posted_review`, `posted_comment`; what a thread mutation answers: `thread_outcome`, `unknown`, `THREAD` | `shell/gh.lua` |
| `gh_json` (new) | how gh's JSON is read: `decode`, `at`, `list`, `is_name`, `one_line` | `shell/gh.lua`, and in core |
| `gh_run` (new) | what a gh run says of itself: `failure`, `rate_limit`, `logged_in_as`, and why an answer holds no data | `shell/gh.lua`, `core/gh_parse.lua`, `core/gh_mutation.lua` |
| `gh_parse` | `thread_comment` | `core/gh_mutation.lua` |
| `time` | `parse_utc_lenient`, for a posted review's `submittedAt`; `ago` | through `gh_mutation`; `orchestrator/{overlay,review}.lua` and `core/panel.lua` |
| `store_parse` | `parse_saved` | `shell/store.lua` |
| `store_merge` | `overlay`, `winners`, `SECTIONS` | `shell/store.lua` |
| `relay_item` | `relay_side`, `unified`, `relay_diff`, `all_added` | `wiring/integrations.lua` |
| `threads` | `shown_threads`, `thread_at`, `thread_selection`; the threads after an answer and the text of a reply the document keeps: `with_reply`, `with_resolved`, `after_reply`, `forget_refused`; what a thread's floats say: `heading`, `reply_title`, `peek`, `reply_area` | `wiring/integrations.lua`; `orchestrator/comments.lua`; `shell/thread_view.lua` |
| `review_doc` | which items are live: `live`, `live_value`, `live_record` | `orchestrator/comments.lua` |
| `review_loaded` (new) | what a review tab has read of its target, and what each step makes of it (ADR-0034) | `orchestrator/review.lua` |
| `review_pages` (new) | the page `gx` opens: `of_pane`, `of_panel`, `at_tip`, `at_tip_line` | `orchestrator/review_links.lua` |
| `checkout_mode` (new) | which checkout an open PR is reviewed in: `private_root`, `private`, `users`, `mode` | `orchestrator/review_checkout.lua` |
| `target` | `is_pr`, `side_commits`, `tip`, `diff_key` | `wiring/integrations.lua`, `orchestrator/review.lua` |
| `history` | `foreign_blame`, `join_prs` | `wiring/history.lua`, `shell/store.lua` |
| `review` | `worktree_candidates`, `worktree_file`, `worktree_merge`; `with_target`, `rebuilt`, `with_view`, `at_head`, `opening`, `opening_at` | `orchestrator/review_reads.lua`; `orchestrator/review.lua` |
| `review_files` (new) | a view's file list: `counts`, `by_path`, `changed_since`, `entries`, `with_threads`, `find` | `orchestrator/{review,review_reads,review_links}.lua` |
| `pane_file` (new) | what the pane shows of a file, and its next change: `of`, `rerendered`, `next_stop` | `orchestrator/review.lua` |
| `pr_line` (new) | a PR in one line, wherever one is listed: `title`, `entry`, `whole` | `orchestrator/review_pick.lua`, `core/overlay_buffer.lua` |
| `panel` | `description`, `file_row` | `orchestrator/review.lua` |
| `target_kind` (new) | the kinds of target, and `total`, which every table over them goes through | in core |
| `key_clashes` (new) | where two settings map one key: `problems`, `sequence` | in core |
| `review_keys` | whose keys a buffer several tabs show has: `claim_of`, `claim_followed` | `shell/review_keys.lua` |
| `hunks` | `buffer_diff`, a branch review's file against its merge base | `orchestrator/{branch_review,review_reads}.lua` |
| `inline` | `translate`, `line_in`, `base_hunks`, `base_folds` | `shell/file_pane.lua`, `orchestrator/review.lua` |
| `overlay_buffer` (new) | one buffer's overlay: which PRs to ask about, what their answers draw and what a failed one tells, the peek, the picker's entries, what is known | `orchestrator/overlay.lua` |
| `actor` (new) | how a GitHub actor is named: `name` | `orchestrator/review.lua`, and in core |
| `review_span` (new) | what a review's diffs run between: `of_pr`, `of_target`, `of_commit`, `of_reviewed` | `orchestrator/review_reads.lua` |
| `private_checkouts` (new) | where private checkouts are and which PR each is of: `root`, `common_of`, `dir`, `among` | `orchestrator/checkouts.lua`, `core/gitcmd.lua` |
| `content` (new) | `of_buffer`, `text` | `orchestrator/review.lua` |
| `compose` (new) | where a comment may be written: `origin`, `refusal`, `on_file`, `unanchored` | `orchestrator/comments.lua` |
| `drafts`, `notes` | which item a key resumes, and a note's start, save and rebase (`resume`, `start`, `as_draft`, `follow`); what a composer keeps and what a submission takes (`drafts.is_blank`, `drafts.follow`) | `orchestrator/comments.lua` |
| `peek_card` (new) | what a peek or a blame answer shows, where its keys lead, which PR is next, the float's size: `of_peek`, `of_blame`, `step`, `frame` | `shell/peek.lua` |
| `submit_summary` (new) | the submit view's lines, the event chosen in it, the body as typed: `lines`, `choose`, `next_choice`, `body_of`, `editor_title` | `shell/submit_view.lua` |
| `log` | `rows`, what `:Lookout log` shows; the shell gives it a time as local text | `shell/log_view.lua` |
| `text` | `clean`, outside text as one line; `range`, how every place names its lines, and `short_sha`, how it names a commit; `key_hints` and `key_title`, how a float names its keys | everywhere |
| `number` (new) | `is_integer`, what a whole number is in a value from outside | `shell/gh.lua`, and in core |
| `submit` | `record_of`, `match`, `replacement` (ADR-0005) | `orchestrator/comments_submission.lua` |

The same rule covers placement (`core/placement.lua`, ADR-0031, `0031-one-placement-rule-and-the-item-drift.md`) and hunk derivation (`drift.changes` and `hunks.from_lines`, ADR-0006).

### What stays at the edge

- **Effects, and what only they can tell.** `shell/git.lua` still knows that a command timed out, which commits to probe for and where a work tree is. It also judges the exits that decide what it does next or carry no output to read: those of `fetch`, `locate`, `worktree_add`, `worktree_remove`, `delete_ref` and `update_ref`.
- **Real paths.** `shell/fugitive.lua` resolves the blamed git directory and answers `lookout.BlameDir{raw, real}`. `foreign_blame` compares `real` and quotes `raw`, so a symlinked repository gets v1's message.
- **Reads a rule asks for.** `worktree_file` gets a loaded buffer's diff as a function and calls it only when the buffer differs from the file on disk. The orchestrator does the reads and hashing between the three `review` functions.
- **Neovim helpers the purity scan refuses.** `git_parse.version` takes `vim.version.parse` as an argument.

### Two timestamp readers
The plan expected `time.parse_utc` to replace the `epoch` function in `shell/gh.lua` if the two agreed on every input. They do not: `epoch` also read a fraction with no digits (`:00.Z`) or no point (`:00123Z`). `parse_utc_lenient` keeps those two spellings for a posted review's `submittedAt` only; a reply's `createdAt` goes through `parse_utc`, as every other comment's does. It drops the fraction and calls `parse_utc`, which alone holds the date rule.

### How the tests moved

- **Replace, don't layer (FR-009).** A moved rule's cases are plain-string or plain-table tests in `tests/core/`. The edge specs keep tests of effects: processes, timeouts, locks, files and refs.
- **Oracles.** Where the spec asks for the same result as before the move, the former code is kept inside the test file only, and a property compares it with the core on generated input. `time_spec`, `store_merge_spec` and `hunks_spec` hold such oracles. `gh_mutation_spec` restates the rules of `ending` and `posted_review` since they were corrected. `submit_spec` holds a reference model of `replacement` and `record_of`: the former steps restated to give the new answers, not copied.
- **The scan.** `tests/architecture/core_tests_spec.lua` reads the specs' tokens and enforces three things:
  - Each spec in `MOVED_RULE_SPECS` requires only `lookout.core.*`, `core.support.*` and a short list of pure helpers. It reaches no process, buffer or temporary file, directly or through a name that would hide one. A listed spec that is missing fails.
  - The helpers those specs may require meet the same rules, except that `support.display` may read a window's config.
  - Specs in `tests/shell`, `tests/orchestrator` and `tests/wiring` require none of the listed core modules, except those `EDGE_INPUTS` names per file, which build inputs.

A change that moves a rule into another core module adds that module's spec to `MOVED_RULE_SPECS`.

## Consequences

**Positive:**
- Malformed git output, odd GitHub answers and corrupt saved revs are tested as literals, with no process or editor state to arrange.
- The adapters are shorter and read as effects: run the command, hand the output to the core, answer the caller.
- The oracles show equality with v1 on generated input without a second production copy.
- A process or buffer in a moved rule's spec fails the suite and does not depend on review to be noticed.

**Negative:**
- Nothing detects a pure rule newly written at the edge. The purity scan reads only the core, and the test scan only its listed specs, so review has to catch it.
- `MOVED_RULE_SPECS` and `EDGE_INPUTS` are kept by hand. The scan compares requires, not behaviour: an edge test that repeats a rule's cases through a port, without requiring the core module, passes.
- Only five specs hold an oracle or a reference model. The other moved rules, git's parsers included, rely on their core cases to show that v1's behaviour was kept.
- The oracles copy or restate retired code. An intended change to one of those rules must also change or delete its oracle.
- Core specs feed git's and GitHub's output as literals. A change in what git really prints is caught only by the edge specs that still run it.
- Some core functions carry an edge's shape in their signature: `worktree_file` takes a diff function and `version` a parser.
