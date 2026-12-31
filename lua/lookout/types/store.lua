---@meta
-- CT-8 Persistent review state: the review document and its items, the review file on disk, the pure
-- merge, parse and edit modules over it, the StorePort and the per-tab ReviewState (plan: "Store";
-- AD-4, AD-5, AD-24, AD-26, AD-27; FR-100, FR-101; NFR-020, NFR-023). Declarations only: no file
-- requires this module, and implementation files never redeclare these names.
--
-- Names used here and declared by their own contracts: lookout.Result, lookout.Callback, lookout.Token
-- (types/errors.lua, CT-10); lookout.Sha, lookout.RepoPath (types/overlay.lua, CT-2); lookout.GitHubRepo
-- (types/target.lua, CT-4); lookout.Draft, lookout.Note, lookout.RefusedReply, lookout.Thread
-- (types/comments.lua, CT-6); lookout.SubmissionRecord, lookout.SubmissionClaim, lookout.ClaimOutcome,
-- lookout.SubmissionSettle (types/submit.lua, CT-7); lookout.PrRef, lookout.HistoryStorePort
-- (types/history.lua, CT-9).
--
-- What CT-8's acceptance tests observe (tests/acceptance/store_spec.lua) is declared in "Lost edits on
-- screen" and "The review file on disk" below; the rest is the cross-module surface consumers import.
--
-- Deviations from the plan's sketch of store.new's options, each so a second Neovim names the same file
-- and is told apart from this one:
--   * `root` is `common_dir` plus `repo`: the store derives every path from the git common directory and
--     the chosen repository through core/repo.lua (AD-8), so no caller spells a path component.
--   * `writer` is added: who this session is across restarts (setup passes the checkout's toplevel). A
--     writer's saved revs are kept on disk, so a replacement made while this Neovim was closed is reported
--     by its next load (NFR-023's load trigger); a session in another checkout is another writer.
--   * `log` is `on_dropped`: what the parser dropped is not a process run (lookout.LogEntry's shape);
--     setup routes it to the same ring, so `:Lookout log` lists it.
-- store_merge's sketch `merge(base, mine, theirs)` takes the save's clock too (30-day tombstones), and
-- `lost` answers the replacing item with each entry, so describe_lost needs nothing else.

-- Sections and items (AD-4, AD-27) -------------------------------------------------------------------------
--
-- A review document holds five sections, each a table keyed by item id. An item is live (it carries its
-- section's value) or a tombstone (it carries none): a deletion is a tombstone, never an absent key, so a
-- save tells "deleted here" from "never seen here". `rev` is a fresh random id per edit, made by the shell;
-- `prev_rev` the stored rev that edit replaced knowingly (nil: the item's first write); `older_revs` the revs
-- that one had replaced knowingly in turn, so a session that missed several edits made on top of its own
-- still finds its rev; `at` the edit's time in epoch seconds. A live item's key is
-- review_doc.key_of(section, value): the value's id, or a viewed mark's path.

---The closed set of sections every item, merge conflict, lost entry and saved rev is filed under.
---@alias lookout.StoreSection "drafts" | "viewed" | "notes" | "refused" | "submissions"

---What every item carries, live or not.
---@class lookout.ItemStamp
---@field rev string        this edit's revision id
---@field prev_rev string?  the rev this edit replaced knowingly; nil on an item's first write
---@field older_revs string[]?  what the item stored under prev_rev had itself replaced knowingly, newest first, at most 32; nil for none, and always without a prev_rev
---@field at integer        the edit's time, epoch seconds

---A deleted item: no value. Tombstones merge like edits and are dropped by a save 30 days after `at`.
---@class lookout.Tombstone : lookout.ItemStamp
---@field deleted true

---@class lookout.LiveDraftItem : lookout.ItemStamp
---@field deleted false
---@field value lookout.Draft

---@class lookout.LiveViewedItem : lookout.ItemStamp
---@field deleted false
---@field value lookout.Viewed

---@class lookout.LiveNoteItem : lookout.ItemStamp
---@field deleted false
---@field value lookout.Note

---@class lookout.LiveRefusedItem : lookout.ItemStamp
---@field deleted false
---@field value lookout.RefusedReply

---@class lookout.LiveSubmissionItem : lookout.ItemStamp
---@field deleted false
---@field value lookout.SubmissionRecord

---@alias lookout.DraftItem lookout.LiveDraftItem | lookout.Tombstone
---@alias lookout.ViewedItem lookout.LiveViewedItem | lookout.Tombstone
---@alias lookout.NoteItem lookout.LiveNoteItem | lookout.Tombstone
---@alias lookout.RefusedItem lookout.LiveRefusedItem | lookout.Tombstone
---@alias lookout.SubmissionItem lookout.LiveSubmissionItem | lookout.Tombstone

---An item of any section.
---@alias lookout.StoredItem lookout.DraftItem | lookout.ViewedItem | lookout.NoteItem | lookout.RefusedItem | lookout.SubmissionItem

---A viewed mark (FR-035): the file was viewed at this blob. The tab compares `blob` with the reviewed
---head's (lookout.ViewedStatus, types/review.lua). Keyed by `path`.
---@class lookout.Viewed
---@field path lookout.RepoPath
---@field blob lookout.Sha

-- The review document ----------------------------------------------------------------------------------------

---Which review a document belongs to, one file each (FR-107): a PR by number, a commit by SHA, a branch
---review by name, a catch-up by branch and start point. `hash8` is the first 8 hex characters of the
---branch name's SHA-256 (core/sha256.lua), so two names that render alike stay apart. Built only by
---core/repo.lua's review_key and rendered as a file name only by repo.key_string ([A-Za-z0-9._-]).
---@alias lookout.ReviewKey
---| { kind: "pr", n: integer }
---| { kind: "commit", sha: lookout.Sha }
---| { kind: "branch", name: string, hash8: string }
---| { kind: "since", branch: string, hash8: string, from: lookout.Sha }

---One review's durable state (FR-100): drafts, viewed marks, local notes, refused thread replies and
---submission records. Invariants held by every document a consumer receives (core/store_parse.lua drops
---what breaks them, AD-26): every live item's key is review_doc.key_of(section, value); at most one
---submission item is live. The last-reviewed head is no item but the PR's reviewed ref (core/refs), and the
---last-look point the ref refs/lookout/last-look/<branch> (AD-4, AD-20; both in the common directory).
---@class lookout.ReviewDoc
---@field schema 1
---@field key lookout.ReviewKey
---@field drafts table<string, lookout.DraftItem>              keyed by Draft.id
---@field viewed table<lookout.RepoPath, lookout.ViewedItem>   keyed by Viewed.path
---@field notes table<string, lookout.NoteItem>                keyed by Note.id
---@field refused table<string, lookout.RefusedItem>           keyed by RefusedReply.id (the thread's node id)
---@field submissions table<string, lookout.SubmissionItem>    keyed by SubmissionRecord.id

---One edit a tab makes to its document (AD-24), applied by review_doc.apply. A put writes the value under
---its key; a delete writes a tombstone. Submission records change only through claims and settles (AD-5),
---never through a DocChange.
---@alias lookout.DocChange
---| { kind: "put_draft", draft: lookout.Draft }
---| { kind: "delete_draft", id: string }
---| { kind: "put_viewed", viewed: lookout.Viewed }
---| { kind: "delete_viewed", path: lookout.RepoPath }
---| { kind: "put_note", note: lookout.Note }
---| { kind: "delete_note", id: string }
---| { kind: "put_refused", refused: lookout.RefusedReply }
---| { kind: "delete_refused", id: string }

---The time and fresh revision ids an edit is stamped with; the shell makes both, so the edit stays pure.
---@class lookout.DocStamp
---@field now integer        the `at` of every item the call writes
---@field rev_ids string[]   apply gives changes[i] rev_ids[i]; claim and settle are one edit each and use rev_ids[1]

-- Parsing at the trust boundary (AD-26) ----------------------------------------------------------------------

---The part of a stored file a drop names: a review document's section, a saved-revs file's section, or
---the commit-prs cache's `entries`.
---@alias lookout.DroppedSection lookout.StoreSection | "entries"

---What the parser refused, logged and left out; the rest of the file is used. `item`: one item, by its
---id (sanitized to one line); `section`: the whole section was malformed, so no item of it is named. A
---submission record is never dropped alone: a malformed one, or two live ones, make the whole file
---unparseable, so no claim passes over a record it could not read. `reason` is what was wrong, one line:
---e.g. "commit is not a SHA". store_parse.describe_dropped is the one log line for either variant.
---@alias lookout.Dropped
---| { kind: "item", section: lookout.DroppedSection, id: string, reason: string }
---| { kind: "section", section: lookout.DroppedSection, reason: string }

---A review file read as data. `newer`: written by a later lookout (schema > 1), read with schema-1 rules for
---display only.
---@alias lookout.ParsedDoc
---| { kind: "current", doc: lookout.ReviewDoc, dropped: lookout.Dropped[] }
---| { kind: "newer", schema: integer, doc: lookout.ReviewDoc, dropped: lookout.Dropped[] }

---What a tab holds. Every apply, save, claim and settle matches the variant: on `readonly` each answers
---local_failed and writes nothing, so lookout never overwrites a file it could not read whole or that a
---later lookout wrote. An `unparseable` document is review_doc.empty(key).
---@alias lookout.Loaded
---| { kind: "writable", doc: lookout.ReviewDoc }
---| { kind: "readonly", doc: lookout.ReviewDoc, reason: "newer_schema" | "unparseable" }

-- Merging and lost edits (AD-4, NFR-023) -------------------------------------------------------------------------

---An item both sides changed to different content; the later save's (mine) was kept.
---@class lookout.Conflict
---@field section lookout.StoreSection
---@field id string

---section -> item id -> the rev a writer stored: what merge reports in `saved`, what lost reads back.
---@alias lookout.SavedRevs table<lookout.StoreSection, table<string, string>>

---@class lookout.MergeOutcome
---@field doc lookout.ReviewDoc             the document to store
---@field conflicts lookout.Conflict[]      in section order, then by id
---@field saved lookout.SavedRevs           the rev of every item stored from mine; every section present

---An item another session's save replaced without having seen this writer's save of it, with the item now
---stored in its place: all describe_lost needs, and the rev (`item.rev`) the writer adopts so it reports
---the item once.
---@class lookout.LostEntry
---@field section lookout.StoreSection
---@field id string
---@field item lookout.StoredItem

---What a writer takes from the file as stored now, on every load and save (store_merge.adopt).
---@class lookout.Adopted
---@field lost lookout.LostEntry[]   what the stored file replaced blind, to announce once
---@field saved lookout.SavedRevs    the writer's saved revs from now on: overlay(my_saved, winners(lost)), every section present

-- Lost edits on screen (NFR-023) ----------------------------------------------------------------------------------
--
-- The store reports each lost entry once per writer through StoreOpts.on_lost, which setup binds to
-- notify.line: one vim.notify line per item, describe_lost's text, e.g.
--   "lookout: your draft at src/auth.lua:40 was replaced by a later save in another session"
-- (a deleted winner reads "... was deleted by a later save in another session"). The store runs `lost` on
-- every load (a tab opening, after a restart included), on the re-read inside every save, and so on every
-- ReviewState:reload (FocusGained for every open tab, and R). Once an item is reported the writer's saved
-- rev for it becomes the winner's, kept on disk, so no later load, save or reload repeats the line. A
-- session whose save is the later one is told nothing; the writer it overwrote is told on its next load,
-- save or reload.

-- The review file on disk (FR-100, FR-101, NFR-020) ----------------------------------------------------------------
--
--   <git common dir>/lookout/reviews/<repo key>/<review key>.json
-- One file per review, in the common directory, so every worktree of the repository reads and writes the
-- same file. Both keys come from core/repo.lua (key_string of the GitHubRepo and of the ReviewKey), over
-- [A-Za-z0-9._-]. The file is a lookout.ReviewDoc as JSON (vim.json): sections are JSON objects, an empty
-- one `{}`; `prev_rev` is absent or null on an item's first write, `older_revs` when there are none. A lookout
-- from before `older_revs` leaves it out of what it writes; an edit is then only told as replaced too often.
--
-- Its companions, in the same directory:
--   <file>.lock               the lock: shell/store.lua holds flock(LOCK_EX | LOCK_NB) on its descriptor
--                             (LuaJIT ffi on the vim.uv.fs_open fd), retried every 20 ms for up to 2 s, then
--                             the operation answers local_failed{op = "lock"}. The kernel releases it when
--                             the descriptor closes or the process dies (SIGKILL included), so a lock file
--                             with no holder is locked at once; it is never deleted and never broken.
--                             Without ffi every write answers local_failed{op = "lock"}.
--   <file>.<pid>.<rand>.tmp   a write in progress: written, fsynced and renamed over <file> (then the
--                             directory fsynced, best effort), so <file> always holds the previous document
--                             or the new one, whole. A .tmp a killed writer left is never read.
-- Every write runs under the lock on the freshly read and parsed file: save re-reads and merges; claims
-- and settles evaluate on the fresh document (AD-5). A file that is not JSON, has no `schema` or cannot be
-- parsed loads readonly{reason = "unparseable"} with one notification, local_failed{op = "store.load",
-- detail = "<path> is not a lookout review file"}; one with a newer schema loads
-- readonly{reason = "newer_schema"}. Either way every write to it answers local_failed naming the file and
-- leaves it byte for byte as it was. Items the parser dropped are listed by `:Lookout log`, one line each
-- naming the section, the item id and the reason. When a draft or note is among them and the file may be
-- written, one notification names the file (store_parse.describe_unread), said again only after a read found
-- every draft and note readable: the next write leaves the dropped ones out, so the user can copy the file
-- first.
--
--   <git common dir>/lookout/commit-prs/<repo key>.json
-- The commit-to-PR cache (FR-104): { schema: 1, entries: table<Sha, PrRef[]> }, under the same lock and
-- tmp+rename primitives, merged as a union, a commit's stored list and a newer one joined by PR number
-- (core/history.join_prs).

-- Pure module signatures ------------------------------------------------------------------------------------------

---require("lookout.core.store_parse"): JSON decoded with luanil, parsed into typed values (AD-26). Never
---raises, whatever it is given.
---parse_saved(ok, decoded): a writer's saved-revs file (`ok`: whether its bytes decoded; `decoded`: the
---  value, or the decoder's error), never refused whole: each section's string id -> string rev entries,
---  every section present, and everything else reported in the drops and left out.
---@class lookout.StoreParseModule
---@field parse_review_doc fun(decoded: any): lookout.Result<lookout.ParsedDoc>   err: local_failed{op = "store.load"} for no review document
---@field parse_commit_prs fun(decoded: any): lookout.Result<{ entries: table<lookout.Sha, lookout.PrRef[]>, dropped: lookout.Dropped[] }>
---@field parse_saved fun(ok: boolean, decoded: any): lookout.SavedRevs, lookout.Dropped[]
---@field describe_dropped fun(path: string, d: lookout.Dropped): string   the one log line for a drop
---@field describe_unread fun(path: string, dropped: lookout.Dropped[], erased: boolean): string?   the one notification for the drafts and notes a write leaves out (`erased`: has left out); nil for none

---require("lookout.core.review_doc"): the document's edits. Every function returns a new document and
---leaves its input as it was; an edit that changes nothing (the same value again, deleting what is gone)
---keeps the item and its rev.
---claim(doc, c, stamp): the compare-and-swap before a submission (AD-5): `new` wins only with no live
---  record, `replace` only when the live record is `expected_id` (tombstoned in the same edit); either only
---  when every draft of record.draft_revs is live at that rev. A lost claim answers doc unchanged.
---settle(doc, s, stamp): `posted` tombstones the record and each draft of its draft_revs still live at the
---  sent rev; `rejected` the record alone; a record no longer live changes nothing.
---@class lookout.ReviewDocModule
---@field empty fun(key: lookout.ReviewKey): lookout.ReviewDoc
---@field key_of fun(section: lookout.StoreSection, value: table): string
---@field revs_of fun(item: lookout.StoredItem?): string[]   what a write over the item replaces knowingly, newest first: its rev, prev_rev and older_revs
---@field replacing fun(item: lookout.StoredItem, revs: string[]): lookout.StoredItem   the item as the write that replaced `revs`
---@field apply fun(doc: lookout.ReviewDoc, changes: lookout.DocChange[], stamp: lookout.DocStamp): lookout.ReviewDoc
---@field live fun(section: table<string, lookout.StoredItem>): any[]   its live values, by id
---@field live_value fun(section: table<string, lookout.StoredItem>, id: string): any?
---@field live_record fun(doc: lookout.ReviewDoc): lookout.SubmissionRecord?
---@field claim fun(doc: lookout.ReviewDoc, c: lookout.SubmissionClaim, stamp: lookout.DocStamp): lookout.ClaimOutcome
---@field settle fun(doc: lookout.ReviewDoc, s: lookout.SubmissionSettle, stamp: lookout.DocStamp): lookout.ReviewDoc

---require("lookout.core.store_merge"): what a save stores, and which of a writer's saves another session's
---save replaced (AD-4).
---merge(base, mine, theirs, now): per item, only theirs changed → theirs; only mine → mine; both → mine
---  (the later save), a conflict unless both hold the same content; nothing is deleted by absence.
---  Tombstones older than 30 days (now − at) are dropped.
---lost(my_saved, theirs): the items stored under a rev that is neither the one the writer saved nor one
---  naming it in prev_rev or older_revs.
---overlay(saved, more): `saved` with `more`'s entries laid over it (more wins an id both hold), every
---  section present, keys that are no section left out, neither input changed.
---winners(entries): the rev each lost entry's winner is stored under; only the entries' sections present.
---adopt(my_saved, theirs): lost(my_saved, theirs), and overlay(my_saved, winners(lost)) as the writer's
---  saved revs from now on, so each lost item is reported once.
---@class lookout.StoreMergeModule
---@field SECTIONS lookout.StoreSection[]   the five sections, in the order conflicts and lost entries are listed; read only
---@field merge fun(base: lookout.ReviewDoc, mine: lookout.ReviewDoc, theirs: lookout.ReviewDoc, now: integer): lookout.MergeOutcome
---@field lost fun(my_saved: lookout.SavedRevs, theirs: lookout.ReviewDoc): lookout.LostEntry[]
---@field overlay fun(saved: lookout.SavedRevs, more: lookout.SavedRevs): lookout.SavedRevs
---@field winners fun(entries: lookout.LostEntry[]): lookout.SavedRevs
---@field adopt fun(my_saved: lookout.SavedRevs, theirs: lookout.ReviewDoc): lookout.Adopted
---@field describe_lost fun(entry: lookout.LostEntry): string   one line, every interpolated field cleaned (AD-8)

-- The store (shell/store.lua) -------------------------------------------------------------------------------------

---What store.new is built over. setup passes the Session's facts, the real clock and random ids.
---@class lookout.StoreOpts
---@field common_dir string           the git common directory (GitFacts.common_dir), shared by every worktree
---@field repo lookout.GitHubRepo     the chosen repository (RepoChoice.repo): names reviews/<repo key>/ and commit-prs/<repo key>.json
---@field writer string               who this session is across restarts: setup passes the checkout's toplevel (GitFacts.toplevel)
---@field rev_id fun(): string        a fresh random revision id
---@field now fun(): integer          epoch seconds, looked up at call time
---@field on_lost fun(lines: string[])   the edits another session's save replaced: one describe_lost line for each newly lost item (setup: notify.line each)
---@field on_notice fun(line: string)     what the store says of a file it could not read whole, each once (setup: notify.line): a review file that is not this review's document (local_failed, store.load), drafts or notes the parser dropped (describe_unread), a saved-revs file read only in part (local_failed, store.saved_revs)
---@field on_dropped fun(path: string, dropped: lookout.Dropped[])  items the parser left out of a file (setup: the log ring)
---@field log fun(line: string)       the Session's log: given each defect in a call, with its traceback

---Durable review state and the commit-prs cache (AD-4). Every function returns at once, waits for no disk, and
---answers its callback exactly once on the main loop; a lock wait past 2 s, a failed write and a write to a
---readonly file answer local_failed. Calls on one file take turns, in the order made. Callers: orchestrator/review_state.lua (load, save, claim_submission, settle_submission)
---and orchestrator/history.lua (commit_prs_get, commit_prs_put) only.
---  load:  reads and parses the file (review_doc.empty(key) when there is none); lost entries reported.
---  save:  under the lock re-reads, reports lost entries, merges base, mine and theirs, writes the result.
---  claim_submission, settle_submission: review_doc.claim / settle on the fresh file, one write (AD-5).
---@class lookout.StorePort : lookout.HistoryStorePort
---@field load fun(key: lookout.ReviewKey, cb: lookout.Callback<{ loaded: lookout.Loaded, lost: lookout.LostEntry[] }>)
---@field save fun(key: lookout.ReviewKey, base: lookout.ReviewDoc, mine: lookout.ReviewDoc, cb: lookout.Callback<{ doc: lookout.ReviewDoc, conflicts: lookout.Conflict[], lost: lookout.LostEntry[] }>)
---@field claim_submission fun(key: lookout.ReviewKey, claim: lookout.SubmissionClaim, cb: lookout.Callback<lookout.ClaimOutcome>)
---@field settle_submission fun(key: lookout.ReviewKey, s: lookout.SubmissionSettle, cb: lookout.Callback<{ doc: lookout.ReviewDoc }>)

---require("lookout.shell.store")
---@class lookout.StoreModule
---@field new fun(opts: lookout.StoreOpts): lookout.StorePort
---@field finish fun(ms: integer): boolean   runs the event loop until every call is answered, at most `ms`; on VimLeavePre

-- One tab's document (orchestrator/review_state.lua, AD-24) --------------------------------------------------------
--
-- Built by Review on open (ReviewDeps.states) and handed to Comments in the ReviewHandle; it alone holds a
-- StorePort for review documents. An edit is held and shown at once. Store operations queue, one at a time
-- per tab, each against one merge base: the document last loaded, saved, or answered by a claim or settle. After every store answer it
-- calls its token and drops the answer (no fan-out) once the tab is gone. A save that fails (a held lock, a
-- readonly document) keeps the applied document in memory, so the tab still shows the edit and the next
-- apply saves it again. Once closed it refuses every call but apply_owed.

---Why subscribers are called: a load; an apply's edit, before its save ("edited"); the document a claim or
---settle answered, or a save when another session's changes came with it ("saved"); a reload (FocusGained, R);
---new threads.
---@alias lookout.ReviewStateWhy "loaded" | "edited" | "saved" | "reloaded" | "threads"

---@class lookout.ReviewStatePorts
---@field store lookout.StorePort
---@field rev_id fun(): string
---@field now fun(): integer
---@field log fun(line: string)   the Session's log: given each defect in an operation, with its traceback

---require("lookout.orchestrator.review_state")
---@class lookout.ReviewStateModule
---@field new fun(key: lookout.ReviewKey, ports: lookout.ReviewStatePorts, token: lookout.Token): lookout.ReviewState

---@class lookout.ReviewState
---@field load fun(self: lookout.ReviewState, cb: lookout.Callback<lookout.Loaded>)
---@field reload fun(self: lookout.ReviewState, cb: lookout.Callback<lookout.Loaded>)        AD-4 trigger 3: FocusGained, R
---@field loaded fun(self: lookout.ReviewState): lookout.Loaded?   nil until load has answered a Loaded
---@field apply fun(self: lookout.ReviewState, changes: lookout.DocChange[], cb: lookout.Callback<lookout.ReviewDoc>)   review_doc.apply at once, then store.save on its turn; readonly → local_failed; the answer is the document held then, later edits included
---@field apply_owed fun(self: lookout.ReviewState, changes: lookout.DocChange[], cb: lookout.Callback<lookout.ReviewDoc>)   apply, taken after close too: only for what the answer to a reply sent while the tab was open leaves in the document (FR-051)
---@field claim_submission fun(self: lookout.ReviewState, claim: lookout.SubmissionClaim, cb: lookout.Callback<lookout.ClaimOutcome>)
---@field settle_submission fun(self: lookout.ReviewState, s: lookout.SubmissionSettle, cb: lookout.Callback<lookout.ReviewDoc>)
---@field threads fun(self: lookout.ReviewState): lookout.Thread[]
---@field set_threads fun(self: lookout.ReviewState, threads: lookout.Thread[])
---@field subscribe fun(self: lookout.ReviewState, fn: fun(doc: lookout.ReviewDoc, why: lookout.ReviewStateWhy)): fun()   answers unsubscribe
---@field close fun(self: lookout.ReviewState)
