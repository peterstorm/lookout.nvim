# ADR-0024: One ReviewState per tab owns the review document

## Status
Accepted (2026-12-14). Text corrected 2026-12-24: the runtime makes the stale check (ADR-0028).

## Context
A review tab shows one review document: drafts, viewed marks, local notes, refused replies and submission records, all stored in one JSON file per review (ADR-0004). Two orchestrators work on that document. Review draws the panel and its viewed marks. Comments places drafts, draws signs, keeps refused replies and runs the submission (ADR-0005). Both need the current document, and both change it.

When each orchestrator loads and saves its own copy, the copies drift apart. A reload on `FocusGained` or `R` can refresh one holder and leave the other stale. Two holders also save with different merge bases, so the item-level merge reports wrong conflicts or misses real ones, and the lost-edit notice (NFR-023) misfires. Submission makes this worse: a claim or settle answers a new document that drafts and records must both reflect at once.

Store answers are asynchronous (ADR-0002). An answer can arrive after the tab closed or its token went stale, and it must not be drawn (NFR-006). Edits made while a save is in flight must not be lost or saved out of order. The decision was seeded as AD-24 in `.claude/plans/2026-12-11-lookout-nvim.md`.

## Options Considered

1. **One ReviewState per tab, the only writer of the document** (chosen)
   - Pros: one held document and one merge base per tab. Every subscriber sees the same last document. Store calls for review documents sit in one file, which a matrix test can check. Review and Comments need no `StorePort`.
   - Cons: a third object in the Review/Comments relation. Comments depends on what Review hands it on open. Every change must be expressed as a `DocChange`.

2. **Review owns the document and pushes it to Comments through a fourth published function**
   - Pros: no new module.
   - Cons: two holders remain. Comments still saves its own edits against its own base, and a push that arrives late leaves it stale.

3. **Separate files per orchestrator** (viewed marks in one file, drafts and records in another)
   - Pros: each orchestrator owns its file outright.
   - Cons: a posted submission must remove the sent drafts and tombstone the record in one atomic write (ADR-0005). No single rename covers two files.

## Decision
**`orchestrator/review_state.lua` holds one tab's typed `Loaded` document and thread list, and is the only caller of the store's `load`, `save`, `claim_submission` and `settle_submission` for review documents.**

- **Creation and hand-off.** Review builds the state on open through `ReviewDeps.states(key, token)`. `wiring/review.lua` supplies it as `review_state.new(key, { store, rev_id, now }, token)`. Review loads it before the panel, then puts it in the `ReviewHandle` (`types/review.lua`) that `on_open` subscribers get. Comments reaches it as `handle.state` (`comments.attach`). Neither `orchestrator/review.lua` nor `orchestrator/comments.lua` holds a `StorePort`.
- **Changes.** The document changes only through `state:apply(changes: DocChange[], cb)`. `DocChange` (`types/store.lua`) is a closed union of `put_*` and `delete_*` for `draft`, `viewed`, `note` and `refused`. The pure `core/review_doc.apply` applies it, stamped with the ports' `now` and one fresh `rev_id` per change. The result is held and fanned out at once, before it is saved against the base, so a key pressed while the disk is still busy acts on what the tab shows. Claims and settles go through `state:claim_submission` and `state:settle_submission`. The store evaluates them on the fresh file under the lock (pure `review_doc.claim`/`settle`), and the state adopts the document they answer.
- **Viewed marks** exist only in this document. Review's `<Space>` produces a `DocChange`, and the panel reads marks from the held document.
- **Threads.** Comments is the only caller of `state:set_threads`. It sets the list it reads from GitHub on open, on a `reloaded` fan-out (so on `R`) and after a failed resolve toggle. It also sets a locally updated list after a posted reply and after a successful resolve toggle.
- **One merge base per tab.** The base is the document last loaded, saved, or answered by a claim or settle. Store operations queue, one at a time per tab, so a second `apply` waits for the first save and builds on its answer. A save sends every edit made by its turn; edits made while it runs are laid over its answer as unsaved edits are over a reload's.
- **Failed saves.** A failed save (a held lock, a readonly file) keeps the applied document in memory, and the next `apply` saves it again. A claim saves it first and answers that save's failure when it fails: the store checks a claim against the file, which lacks those edits, so the claim would lose as if another session had changed the drafts. A reload, claim or settle that arrives over such unsaved edits merges them onto the fresh document through `store_merge.merge`, keeping mine where both sides changed an item. Conflicting items keep the old base (a local `rebase` in `review_state.lua`), so the next save meets the conflict again and reports it, and the other session gets its lost-edit notice.
- **Readonly documents.** ReviewState writes a readonly document like any other. `shell/store.lua` re-reads the file under its lock and refuses the write, naming the file and the reason. Only the store knows the file, so its refusal is the one callers get. The edit stays visible in memory, as after any failed save.
- **Fan-out.** `state:subscribe(fn(doc, why))` returns an unsubscribe function. `why` is one of `loaded | edited | saved | reloaded | threads` (`lookout.ReviewStateWhy`): `edited` is an apply before its save, `saved` a claim's or settle's document, or a save's when another session's changes came with it. There are three subscribers. Review re-renders the panel on every fan-out. Comments redraws signs on every fan-out and reads threads again on `reloaded`. `wiring/review.lua` subscribes on `on_open` and, after checking `h.current()`, fires the tab's review-changed User event. `state:reload` is the only reload path.
- **Staleness.** Store operations run in effect flows, so a closed tab does not end them. The fan-out is a view flow on the tab's `lookout.Token` (ADR-0028). Once the token is stale or `close()` has run, nothing is fanned out, but the caller is still answered. A caller that draws awaits the answer in a view flow of its own, which ends there. Calls made after `close` are refused with `local_failed` and never reach the store, `apply_owed` excepted. Calls queued before `close` still run, so an edit the user made is stored.
- **Defects.** A subscriber that raises during fan-out answers the running operation's caller `local_failed` once, and then the error surfaces. The queue keeps running.
- **Refused replies** end when a retry posts or the user discards them with `:q!` in the reply area. Comments applies `delete_refused` in both cases. GitHub may answer a reply after its tab closed. The text of one that did not post is stored all the same, and the text kept earlier for one that did is dropped, through `state:apply_owed`: `apply`, which a closed ReviewState still takes. Nothing is drawn, and one line says that the reply did not post and that its text is kept (FR-051 of the v1 spec). Only the answer to a reply may use it. A submission needs nothing of the kind, because its live record is on disk before it is sent (ADR-0005).

Enforcement: `tests/matrix/store_writes_spec.lua` checks that store `load`/`save`/`claim_submission`/`settle_submission` calls appear only in `review_state.lua`, and that `lookout.StorePort` is a field type only in `lookout.ReviewStatePorts`. The history cache has its own `HistoryStorePort`. `tests/matrix/stale_work_spec.lua` delays the store answer and checks that no subscriber is called. `tests/orchestrator/review_state_spec.lua` property-tests random apply, reload, other-session and failed-save sequences: every subscriber's last document must be the held one.

## Consequences

**Positive:**
- A reload, an apply or a settle reaches Review and Comments as the same document in the same fan-out, so neither can show a stale panel or stale signs.
- One base per tab keeps the store's item-level merge and lost-edit detection exact (ADR-0004).
- The submission's claim and settle adopt the store's answer in one place, which keeps ADR-0005's compare-and-swap reasoning local.
- Review and Comments have no write path to the file. Their tests run against a ReviewState, not a store.

**Negative:**
- Comments depends on Review's `on_open` and the `ReviewHandle`. Comments cannot open a document on its own (ADR-0001).
- Every fan-out redraws all subscribers, even when only one section changed.
- Keeping unsaved edits across a reload, claim or settle puts merge and rebase logic in `review_state.lua` as well as in the store's save path.
- A subscriber defect fails the caller of whichever operation was running, though that caller's own store call did not fail.
