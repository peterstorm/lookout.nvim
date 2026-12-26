---@meta
-- LC-2, the Placements holder: the shapes of core/placements_machine.lua and of the plans
-- core/placement_span.lua makes for it (plan 2026-12-19-deepen-placement-async, AD-1; FR-021 to FR-023,
-- FR-025). Declarations only: no file requires this module, and implementation files never redeclare these
-- names.
--
-- Names used here and declared elsewhere: lookout.PlacementSpan, lookout.PrSpan, lookout.CommitsSpan,
-- lookout.PlacedItems (types/placements.lua); lookout.Side (types/comments.lua); lookout.Sha,
-- lookout.RepoPath, lookout.ObjectNeed (types/overlay.lua); lookout.Drift (types/mapping.lua);
-- lookout.Error, lookout.Result (types/errors.lua); lookout.ReviewDoc (types/store.lua);
-- lookout.FirstRanges (core/first_ranges.lua).

-- What an item needs, and how it is read (core/placement_span) -----------------------------------------------

---One item drift: `path`'s file on `side`, from the content at `commit` to the loaded one. Built only by
---core/placement_span, so another module gets one only inside a `keyed` need or a plan.
---@class lookout.placements.Key
---@field side lookout.Side
---@field commit lookout.Sha
---@field path lookout.RepoPath

---The spans with a head: only they have item drifts, so only they are planned.
---@alias lookout.placements.HeadSpan lookout.PrSpan | lookout.CommitsSpan

---What placing one draft or note on a span takes.
---  file:          a file item: nothing
---  head:          a line item written at the span's head, on either side: its own lines stand
---  worktree_note: a working-tree lines note: the content the tab has for its file
---  unplaceable:   a line item written at a commit, on a worktree span: left out
---  keyed:         a line item written at another commit: its item drift
---@alias lookout.placements.ItemNeed
---| { kind: "file" }
---| { kind: "head" }
---| { kind: "worktree_note" }
---| { kind: "unplaceable" }
---| { kind: "keyed", key: lookout.placements.Key }

---How one key is read, from `key.commit` at `key.path`.
---  show:       the drift from the file at key.commit to the one at `to`, the span's head
---  merge_base: the drift from the file at the merge base of `base_oid` and key.commit to the one at `to`,
---              the span's base; each base has it at the path it was renamed or copied from, if it was, by
---              key.commit and by `head`
---  refused:    never read: the key is unreadable, for `error`
---@alias lookout.placements.Plan lookout.placements.ShowPlan | lookout.placements.MergeBasePlan | lookout.placements.RefusedPlan

---A plan that is read: every Plan but `refused`.
---@alias lookout.placements.ReadPlan lookout.placements.ShowPlan | lookout.placements.MergeBasePlan

---@class lookout.placements.ShowPlan
---@field kind "show"
---@field key lookout.placements.Key
---@field to lookout.Sha
---@field need lookout.ObjectNeed

---@class lookout.placements.MergeBasePlan
---@field kind "merge_base"
---@field key lookout.placements.Key
---@field base_oid lookout.Sha   the PR's base
---@field to lookout.Sha
---@field head lookout.Sha       the span's head
---@field need lookout.ObjectNeed

---@class lookout.placements.RefusedPlan
---@field kind "refused"
---@field key lookout.placements.Key
---@field error lookout.Error

-- The Holder -------------------------------------------------------------------------------------------------

---Where a key's read is. A key with no entry was not read yet, or was forgotten.
---@alias lookout.placements.Read
---| { kind: "reading" }
---| { kind: "read", drift: lookout.Drift }
---| { kind: "unreadable", error: lookout.Error }

---@class lookout.placements.Entry
---@field key lookout.placements.Key
---@field read lookout.placements.Read

---Who is answered when a placed call is ready. Opaque: the machine stores, carries and returns it, and never
---reads a field of it or calls it.
---@class lookout.placements.Caller

---A call planned over the span: its caller, and the ids of the keys its placement needs.
---@class lookout.placements.Waiter
---@field caller lookout.placements.Caller
---@field keys string[]

---Before the first span: the calls waiting for one. None is ready, as none is planned yet: the load plans them
---all, and readies those with nothing left to read.
---@class lookout.placements.Unloaded
---@field kind "unloaded"
---@field unplanned lookout.placements.Caller[]

---@class lookout.placements.Loaded
---@field kind "loaded"
---@field generation integer                               1 for the first span, one more for each after it
---@field span lookout.PlacementSpan
---@field reads table<string, lookout.placements.Entry>    by an id the machine derives from the key
---@field warned table<string, true>                       the (path, commit) pairs warned, by an id it derives
---@field waiters lookout.placements.Waiter[]

---@alias lookout.placements.Holder lookout.placements.Unloaded | lookout.placements.Loaded

-- Events and steps -------------------------------------------------------------------------------------------

---The tab loaded a span, the first or one replacing the last.
---@class lookout.placements.LoadEvent
---@field kind "load"
---@field span lookout.PlacementSpan
---@field doc lookout.ReviewDoc

---A placed call.
---@class lookout.placements.AskEvent
---@field kind "ask"
---@field doc lookout.ReviewDoc
---@field caller lookout.placements.Caller

---R, or Neovim regaining focus: unreadable item drifts may be read again.
---@class lookout.placements.ForgetEvent
---@field kind "forget_unreadable"

---The read started for `key` in `generation` answered.
---@class lookout.placements.AnswerEvent
---@field kind "answer"
---@field generation integer
---@field key lookout.placements.Key
---@field result lookout.Result<lookout.Drift>
---@field doc lookout.ReviewDoc

---`doc` is always the document at the moment of the event.
---@alias lookout.placements.Event
---| lookout.placements.LoadEvent
---| lookout.placements.AskEvent
---| lookout.placements.ForgetEvent
---| lookout.placements.AnswerEvent

---@alias lookout.placements.EventKind "load" | "ask" | "forget_unreadable" | "answer"

---The line items of one (path, commit) outdated because an item drift of theirs could not be read (FR-021).
---@class lookout.placements.Warning
---@field path lookout.RepoPath
---@field commit lookout.Sha
---@field drafts integer        the live line drafts whose key is unreadable
---@field notes integer         the live line notes whose key is unreadable; drafts + notes >= 1
---@field error lookout.Error   the LEFT key's error when it is unreadable, else the RIGHT key's

---What the orchestrator does after a step, in this order.
---@class lookout.placements.Effects
---@field start lookout.placements.ReadPlan[]   reads to start
---@field ready lookout.placements.Caller[]     callers to answer now, no longer in the Holder; {} while it stays unloaded
---@field warn lookout.placements.Warning[]     warnings to say

---@class lookout.placements.TakenStep
---@field ok true
---@field stale nil
---@field holder lookout.placements.Holder
---@field effects lookout.placements.Effects

---An answer for a span since replaced: the Holder it was given, and nothing to do.
---@class lookout.placements.StaleStep
---@field ok true
---@field stale true
---@field holder lookout.placements.Holder

---An event the Holder cannot take: an answer to no read that is out.
---@class lookout.placements.IllegalStep
---@field ok false
---@field illegal { from: "unloaded" | "loaded", event: lookout.placements.EventKind }

---@alias lookout.placements.Step
---| lookout.placements.TakenStep
---| lookout.placements.StaleStep
---| lookout.placements.IllegalStep

-- Module signature -------------------------------------------------------------------------------------------

---require("lookout.core.placements_machine"): pure; no Holder, event or document given is ever changed.
---EMPTY: the Holder of a tab that has loaded no span yet.
---transition(h, e): one LC-2 step.
---placed(h, doc, first, content_of): the items that can be placed now; raises for a Holder with no span.
---@class lookout.placements.MachineModule
---@field EMPTY lookout.placements.Holder
---@field transition fun(h: lookout.placements.Holder, e: lookout.placements.Event): lookout.placements.Step
---@field placed fun(h: lookout.placements.Loaded, doc: lookout.ReviewDoc, first: lookout.FirstRanges, content_of: fun(path: lookout.RepoPath): string[]?): lookout.PlacedItems
