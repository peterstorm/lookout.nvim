# ADR-0035: A large module is an owner and its parts

## Status
Accepted (2026-12-28). Amends [ADR-0001](0001-context-sliced-orchestrators-over-session.md) (module graph, composition root) and [ADR-0025](0025-targets-reviewed-outside-review.md) (the interdiff).

## Context
ADR-0001 bounds how many ports an orchestrator has, not how much it does. Three modules had grown past what one reader can hold: `orchestrator/review.lua` (about 2000 lines), `orchestrator/comments.lua` (about 1200) and `init.lua` (about 790).

Size was the symptom. The cost was in what each file mixed:

- **Review** held the tabs, and also read git for five kinds of view, chose a checkout, recorded the reviewed head in two functions that agreed by convention, queued edits, opened links and ran the picker. Each needed a whole tab in its tests.
- **Comments** held drafts, threads and notes, and also drove the submission (LC-1). Its state was two fields of the tab that any function in the file could write.
- **`init.lua`** found git directories on disk, kept the Session registry and held the seam between the wiring modules. That seam failed at a key press when a provider was missing.
- **`orchestrator/interdiff.lua`** was the opposite case: a module, a port and a type over one diff with a guard for an empty list.

## Options Considered

1. **An owner and its parts (chosen)**
   - Pros: The owner keeps the state and its order. Each part has a few entry points, its own state if any, and tests without a tab. A part is private, so its interface can change with its owner.
   - Cons: More files. A static rule has to keep a part private.

2. **More collaborators, passed in through `ReviewDeps` and `CommentsPorts`**
   - Pros: One way to split, the one ADR-0025 chose.
   - Cons: Each would be a seam with one implementation and no fake. Every world in the tests would build them.

3. **Leave the files and move only pure rules to core (ADR-0030)**
   - Pros: No new edges in the module graph.
   - Cons: What is left in Review and Comments is mostly effects in order, which core cannot take.

## Decision
**A module that does several jobs is split into an owner and parts. Only the owner requires a part, a part requires no orchestrator, and what a part keeps nobody else reads.**

A collaborator (ADR-0025) is different: it is passed in, because a test replaces it or several tabs share it. A part is required, because nothing else would ever stand in its place.

**Review** (`orchestrator/review.lua`) keeps the tabs, what draws them, and the order of loads.

| Part | What it does |
| --- | --- |
| `review_reads` | what a tab reads of its target: the span, the files, a commit's or the interdiff's, the lines, an edit's |
| `review_checkout` | the checkout an open PR is reviewed in |
| `review_loads` | which load is the latest (ADR-0034) |
| `review_record` | the reviewed head, read and recorded. The only caller of `Reviewed` for a tab (ADR-0020) |
| `review_edits` | a branch review's edits, one after another |
| `review_links` | `gx` and `gF` |
| `review_pick` | `:Review pick` |

**Comments** (`orchestrator/comments.lua`) keeps drafts, threads, notes and signs.

| Part | What it does |
| --- | --- |
| `comments_submission` | LC-1 for one tab, behind `press` and `confirm`. It alone holds the running state and the typed body (ADR-0005) |
| `comments_reads` | the lines a comment is written on, and those GitHub can place one at |

**The composition root** (`init.lua`) keeps `setup`, the order of the wiring modules and the commands.

| Part | What it does |
| --- | --- |
| `setup/sessions` | the Session registry (ADR-0032), over `shell/git_dirs`, which finds the directories |
| `setup/review_seam` | the seam between the wiring modules. It also answers which Review a tab is of, which three wiring modules each used to work out |
| `setup/registration` | registrations are made while attaching, once per name |

`setup` raises when no wiring module provides Review's parts or the catch-up. Before, that was raised at the first key that needed it.

**The interdiff is not a module.** `review_reads.since` is the diff, beside Review's other reads. `ReviewDeps.interdiff` and the `lookout.Interdiff` type are gone.

**Tests.** `tests/architecture/dependency_spec.lua` lists every owner's parts and refuses any other edge. `tests/acceptance/flow_kinds_spec.lua` holds each part to its kind: `review_record` and `review_edits` start view flows; the parts that read or send start none and run in their caller's. `review_reads`, `review_checkout`, `review_record` and `review_edits` have their own specs.

## Consequences

**Positive:**
- Review is about 1170 lines and Comments about 730. `init.lua` is about 470.
- Every kind of review work records the head by one rule, in one module.
- No code outside `comments_submission` can move a tab's LC-1 state.
- A missing provider in the wiring fails at startup.

**Negative:**
- Review is still the largest module. What is left is one job, but a reader needs `review_loads` and `core/review_loaded` beside it.
- `comments_submission`, `comments_reads`, `review_links` and `review_pick` are tested through their owners. `press` and `confirm` are one line away from Comments' `submit` and `confirm`, so a second spec would repeat the first.
- The list of parts is kept by hand in `dependency_spec`.
