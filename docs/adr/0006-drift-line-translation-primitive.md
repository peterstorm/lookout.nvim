# ADR-0006: Drift is the single line-translation primitive

## Status
Accepted (2026-12-14). Amended 2026-12-24 (plan 2026-12-19-deepen-placement-async): a drift also answers its changes, and every hunk derivation reads them. The placement rule built on the drift is ADR-0031 (`0031-one-placement-rule-and-the-item-drift.md`).

## Context
lookout keeps asking one question in many places: these lines were at range R in one version of a file, so where are they in another version? The overlay asks it for every PR hunk, from the merge base to the buffer the user is editing (FR-002). Drafts ask it when the PR head moves (FR-053). Branch-review notes ask it as the working tree changes (FR-064, FR-107). `gF` asks it to jump from a head line to the working-tree line, and the branch-review and inline renderers ask it to pair the lines of a change.

The answers have to agree. A draft must never be placed silently on code it was not written about (FR-053), and an overlay mark must not claim "exact" for lines that were edited locally. SC-001 states the laws as a seeded property suite. With no drift, every hunk maps exact. Mapped ranges stay inside the buffer and keep their order. An untouched hunk maps exact. Relocating through change A and then change B gives the same answer as relocating through A and B combined. If two mechanisms answer the question, each needs these laws proved separately, and the two drift apart on edge cases: insertions inside a range, deletions at the top, repeated lines.

The answer also has to be computable without the editor. Orchestrators and the core are tested headless under `nvim -l` (ADR-0009), and drafts and notes outlive the session that wrote them (ADR-0004). Any approach that depends on live buffer state cannot relocate a draft that was stored last week against a head that arrived today.

## Options Considered

1. **One pure diff of two line lists, with one translation function (chosen)**
   - Pros: one arithmetic and one set of property laws for the overlay and for comments. Pure, so it runs under `nvim -l` and anywhere a stored snapshot meets new lines. It works across sessions and head changes, because both sides are just line lists.
   - Cons: every translation pays for a diff, and the caller has to hold both line lists. A histogram diff is a heuristic, so on repeated lines a "moved" answer can differ from what a human would say.

2. **Separate overlay mapping and anchor mapping**
   - Pros: each can be tuned to its own consumer, for example looser matching for overlay marks.
   - Cons: two answers to one question, which drift apart. SC-001's composition law would have to be proved twice, and a draft and the overlay mark on the same lines could disagree about whether those lines changed.

3. **Extmark-tracked anchors**
   - Pros: Neovim moves the mark as the user types, at no diff cost.
   - Cons: extmarks live only in a loaded buffer. They do not survive a restart, a head change fetched from GitHub, or a file that is not open, which covers most of FR-053 and FR-107. They also need editor state to test, and they move silently onto rewritten code, which is the failure FR-053 forbids.

## Decision
**`lua/lookout/core/drift.lua` computes a line-index diff of two line lists, and every line translation in lookout goes through `drift.translate_range` (or `translate_line`, its one-line form). It answers `same | moved | changed | gone`, and an anchor with any changed or deleted line is outdated, never placed on different code. Every derivation of hunks from two versions of lines reads the same drift, through `drift.changes`.**

- **The diff.** `drift.compute(old, new)` calls `vim.text.diff` (or `vim.diff` on Neovim 0.10, looked up per call) with `result_type = "indices"` and `algorithm = "histogram"`. A line's own `"\n"` is escaped so it cannot split the line. `core/drift.lua` is the only file that reaches either diff function.
- **The type.** `lookout.Drift` (`lua/lookout/types/mapping.lua`, CT-1) is opaque. Its only public facts are `old_len` and `new_len`. It is built only by `compute`, `identity` and `compose`, and read only through `translate_range`, `translate_line` and `changes`. The hunk list is private (`lookout.drift.Repr`).
- **The answer.** `lookout.Translation` is a union. `same` and `moved` carry the range where every line is unchanged and still contiguous. `changed` carries the new lines now in its place, used when a line was edited or deleted, or lines were inserted between two of its lines. `gone` carries `near`, the line the deleted lines followed. A boundary inside a hunk widens outward, and an insertion exactly at a range's edge lies outside it.
- **Composition.** `compose(a, b)` is a then b, not the minimal diff of the two ends. A gap where a inserted lines that b removed stays as a scar, so a range across it stays `changed`. This is what makes SC-001's composition law hold.
- **The changes.** `drift.changes(d)` answers the drift's changes in order, each a fresh `{ old_before, old_count, new_before, new_count }`, with at least one unchanged line between two. A scar (both counts 0) is left out.
- **The hunks.** `hunks.from_lines(base, head)` (`core/hunks.lua`) builds one `lookout.PrHunk` per change, numbered as `git diff -U0` does, with its old and new lines. `orchestrator/branch_review.lua` (`diff`) and the peek in `orchestrator/overlay.lua` take their hunks from it. `core/inline.lua` needs no `PrHunk` and reads `drift.changes` itself. Adding `from_lines` alone was rejected: the inline view and the overlay would have kept derivations of their own.
- **Consumers map the answer and never re-derive it.**
  - `core/mapping.lua` (`map_hunk`): `same` and `moved` map to `exact`, `changed` and `gone` map to `nearby` (clamped into the buffer), and a pure addition maps to `insert` after the line its predecessor translates to.
  - `core/placement.lua` (`relocate`): `same` maps to `anchored`, `moved` to `drifted`, and anything else to `outdated`. The relocation is computed, never stored.
  - A line draft, or a line note written at a commit, is placed by that module's `relocation`, on its `lookout.ItemDrift`: `head`, `drift` or `unreadable`. An unreadable drift is outdated too.
  - A branch review's working-tree note does not go through `relocation`. `worktree_relocations`, in the same module, moves its stored range with its code, and every move is a `relocate`. `place_worktree_note` then compares the content at that range with the note's code; the note is outdated when they differ.
  - `core/compose.lua` (`on_file`) uses `translate_range` to carry a compose request from the lines shown to the file's lines, and refuses one whose lines changed.
  - `core/inline.lua` is the only caller of `translate_line`: `line_in` for `gF` and the pane's cursor, `translate` for the pane's marks on a real file that moved on from the version reviewed.
- **Enforcement.** `tests/acceptance/mapping_spec.lua` (CT-1) holds the SC-001 laws as seeded properties, with the edit script as the oracle instead of the drift. `tests/core/drift_spec.lua` covers the module. `tests/matrix/drift_translation_spec.lua` runs shared edit scripts through the owners, mapping, placement, the inline view, branch review, the overlay and `gF`. Its catch-alls allow only `core/drift.lua` to reach `vim.text.diff` or `vim.diff` and to build a change record, only `core/inline.lua` to call `translate_line`, and only `core/hunks.lua` to build a hunk record (`core/relay_item.lua` is exempt: a root commit's diff has one version of the file). `tests/core/hunks_spec.lua` checks `from_lines` against the three loops it replaced.

## Consequences

**Positive:**
- The overlay, drafts, notes written at a commit and `gF` cannot disagree about whether lines changed, because they consume one answer. The branch review's diff, the inline view and the overlay's peek share one derivation of hunks.
- FR-053 is structural. `placement.relocate` has no path from `changed` or `gone` to a placed range, and a working-tree note stands on loaded content only where that content holds its code. Neither is put on different code.
- The three loops that rebuilt hunks from line translations are deleted: `hunks` in `orchestrator/branch_review.lua`, and `changes` in `core/inline.lua` and in `orchestrator/overlay.lua`. Deriving hunks no longer scans the hunk list once per line.
- Relocation works across sessions and head changes. A stored snapshot and the current lines are enough, and no editor state is involved.
- Everything is pure and testable under `nvim -l`. The property suite and the core specs need no buffers.

**Negative:**
- Every relocation costs a full-file diff. The overlay caches one drift per merge base within a placement pass, but an edit pause recomputes it. This sits inside the NFR-002 budget (ADR-0016 contracts), but large files pay more than extmarks would.
- Histogram diffing is a heuristic. On files of repeated lines (`end`, `}`), `moved` against `changed` can differ from human judgment. The laws hold whatever the algorithm, but the exact ranges are whatever the diff picks.
- Departures from the original plan (2026-12-11-lookout-nvim):
  - Drift became the one *diff* in lookout, not only the one translator.
  - `drift.word_spans`, which inline uses for word-level highlights, is an export outside the frozen `lookout.DriftModule` surface.
  - `compose` exists for the SC-001 law, but no production code calls it. Each caller computes one drift, straight from the old lines to the lines now.
  - The plan lists viewed marks as a relocation consumer. As built, a branch-review viewed mark names a blob and takes no translation, which the matrix header records.
- `changes` makes `Drift` less opaque: a consumer could compute a translation from the changes by hand. Only the matrix's catch-alls guard against a second derivation, and they match source text.
- `changes` leaves scars out, so on a composed drift a range across a scar translates as `changed` although no change is listed there. `compute` makes no scars, and production code composes no drifts.
