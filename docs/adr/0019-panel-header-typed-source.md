# ADR-0019: The panel header has one typed source, check status included

## Status
Accepted (2026-12-14)

## Context
The review panel opens with a header. FR-031 and AS-024 say what it must show: the target's identity, the author with the base branch or the merge information, the check status, the checkout state, and the divergence warning and the "commits since your last look" line only when they apply. That header must cover six target kinds (open, merged and closed PRs, a commit, a branch review, a catch-up). Each kind has different facts to show, and only some of them have checks, a checkout or a reviewed head.

Check status is the one fact lookout has not otherwise needed. GitHub reports it in more than one way: check runs (Actions), legacy commit statuses, and a rollup that combines both. The rollup's state enum has more members than the panel can usefully show. A rollup can also belong to a commit other than the PR's current head, for example just after a push. lookout has to choose where it reads checks, how often, and which closed set they reduce to.

Without a single header type, every caller would build line 2 from target fields itself: `panel.render`, the goldens, the catch-up view. A merged PR would then risk showing a checkout, or a commit review a checks part. The panel goldens would also have no single place that lists every state the header can be in.

## Options Considered

1. **One PR-detail GraphQL field, a closed `ChecksState`, and a `PanelHeader` ADT with one `Byline` variant per target kind**
   - Pros: Checks come in the same request that already reads the PR, so there is no extra process or round trip. The four-state set is easy to test. The `Byline` union makes illegal combinations (a checkout on a merged PR, checks on a commit) impossible to represent. Goldens cover each variant once.
   - Cons: One rollup state hides which check failed. The header only changes on open and `R`.

2. **`gh pr checks` as a second call**
   - Pros: Per-check detail, and gh's own interpretation of states.
   - Cons: A second process on every open and refresh. A text output format, not JSON, so it needs a second parser at the trust boundary (ADR-0008). It adds latency against the tab's open budget (ADR-0016).

3. **List each check run in the panel**
   - Pros: The user sees which check failed without leaving Neovim.
   - Cons: The spec asks for one status. A long list pushes the files section down. Check runs and statuses have different schemas, so this means two sub-queries plus paging.

4. **Poll checks while the tab is open**
   - Pros: A pending status turns green without a keypress.
   - Cons: Background traffic that no keypress asked for, against NFR-004's spirit and the rate-limit gate (ADR-0013). It needs timers bound to the tab's lifetime. `R` already re-reads the PR.

5. **Build line 2 from target fields inside `panel.render`, with no header type**
   - Pros: One module fewer to change.
   - Cons: Per-kind rules (who has checks, who has a checkout, when the reviewed line appears) end up as conditionals spread through rendering code, with no type that encodes them.

## Decision
**Checks are read from `statusCheckRollup` on the PR-detail query and reduced to a closed `ChecksState`. `review_core.header` projects a Review to a `PanelHeader`, whose `Byline` has one variant per target kind, and `panel.render` is the only code that draws it.**

- **Query.** `LookoutPrDetail` in `lua/lookout/core/gh_query.lua` asks for `commits(last: 1) { nodes { commit { oid statusCheckRollup { state } } } }`. It is issued when a tab opens and on `R` (`refresh` in `lua/lookout/orchestrator/review.lua` re-resolves the PR through `orchestrator/targets.lua`, unless the Session answered `rate_limited`). Nothing polls.
- **Parse.** `lookout.ChecksState` is `"passing" | "failing" | "pending" | "none"` (`lua/lookout/types/target.lua`), carried on `PrCore.checks`. `checks(node, head)` in `lua/lookout/core/gh_parse.lua` maps `SUCCESS` to `passing`, `FAILURE` and `ERROR` to `failing`, and `PENDING` and `EXPECTED` to `pending`. A null rollup is `none`. A rollup whose commit `oid` is not `headRefOid` is `pending`, because the head's checks are not reported yet. Any other state is `none`, and it is reported as a dropped `checks` record through the gh binding's `on_dropped` to the ring log (ADR-0012). It is never shown as text.
- **Header type.** `lua/lookout/types/review.lua` declares `PanelHeader { identity, byline }` and the `Byline` union. `OpenPrByline`, `MergedPrByline` and `ClosedPrByline` share `PrBylineCommon { author, base, checks }`. Only `open_pr` carries `checkout` (`snapshot`, or `checked_out { private, local_only, pr_only }`) and the optional `reviewed` Baseline. `merged_pr` carries `merged_by`/`merged_at`, and `closed_pr` carries `closed_by`/`closed_at`. `commit`, `branch` and `since_last_look` have no checks field at all (ADR-0027).
- **Projection.** `M.header(r, ctx)` in `lua/lookout/core/review.lua` dispatches on a per-kind table (`KINDS[kind].identity`, `.byline`). The open PR's `reviewed` is set iff `Review.reviewed.ref` is `behind` (ADR-0020). The orchestrator builds the `PanelModel.header` with it before every draw.
- **Rendering.** `lua/lookout/core/panel.lua` draws line 2 with one function per variant. A PR line reads `<author> → <base> · <checks> · <tail>`, where `<tail>` is the checkout for an open PR, `merged by <who> · <age>`, or `closed without merging by <who> · <age>`. A null actor reads `unknown`. The checks part is `✓ checks`, `✗ checks` or `● checks`, highlighted `LookoutChecksPass`, `LookoutChecksFail` or `LookoutChecksPending`. `none` has no part and no highlight. Only an open PR gets the optional `⚠ local +N / PR +M` line (when checked out and diverged) and the `↻ N commits since your last look [i]` line. `lua/lookout/wiring/review.lua` defines the three groups as defaults (linked to `DiagnosticOk`, `DiagnosticError` and `DiagnosticWarn`), again on ColorScheme, so a user's definition is kept.
- **Tests.** `tests/core/gh_parse_spec.lua` maps every rollup state. `tests/core/review_spec.lua` checks `header` for every `Byline` variant and `ChecksState`. `tests/core/panel_spec.lua` holds the line-2 goldens and highlight spans. `tests/acceptance/review_panel_spec.lua` drives AS-024/FR-031 through the production path, including a rollup on a non-head commit and `R` turning `PENDING` into `SUCCESS`.

## Consequences

**Positive:**
- Check status costs no extra request: it is one field on the query that opens the tab.
- Every header state is a value of one type. Goldens enumerate the `Byline` variants and `ChecksState` values, and a target kind cannot show a part it has no data for.
- An unexpected rollup state never breaks the panel. It degrades to no checks part and leaves a trace in the log.
- The reduction is conservative: a stale rollup reads `pending`, never a stale green.

**Negative:**
- One status per PR. To find which check failed, the user opens the PR in the browser (`gx` on the header).
- Checks are as fresh as the last open or `R`. A pending status does not update by itself, and while the rate-limit gate is closed `R` does not re-read the PR.
- `commits(last: 1)` assumes GitHub's last commit is the head. When it is not, the header reads `pending` until the next refresh.
- **Departures from the plan.**
  - The plan said merged and closed PRs show the merge or close line "instead". As built, they keep `<author> → <base> · <checks>` and the merge or close part replaces only the checkout.
  - The plan listed the commit byline as short SHA, subject and author on line 2. As built, the subject is on the identity line (`<short> <subject>`) and line 2 reads `commit <short> · <author>`. The `commit` variant still carries `subject`, which the panel does not draw.
  - `header` keeps the plan's `ctx: { now }` parameter but does not read it. Ages are computed by `panel.render` from `PanelModel.now`, so the header stays independent of the clock.
  - "Logged" in the plan became a `dropped` record on the parse result, which the gh adapter's `on_dropped` passes to the ring log.
