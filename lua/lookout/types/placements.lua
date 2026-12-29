---@meta
-- CT-1 Placements per review tab (plan 2026-12-19-deepen-placement-async, AD-1; FR-020 to FR-026): where a
-- tab's stored drafts and notes stand on the content it loaded, one owner per tab, read by Review's panel,
-- Comments' signs and the note copy (`y`). Declarations only: no file requires this module, and
-- implementation files never redeclare these names.
--
-- Names used here and declared elsewhere: lookout.Token, lookout.NotifyFn (types/errors.lua); lookout.Sha,
-- lookout.RepoPath, lookout.ObjectStore (types/overlay.lua); lookout.PlacedDraft, lookout.PlacedNote
-- (types/comments.lua); lookout.ReviewState (types/store.lua). lookout.ItemDrift (types/mapping.lua) is what
-- an item is placed through.

-- The span ---------------------------------------------------------------------------------------------------

---What a review's diffs run between: the old side at `base`, and the new side at a commit or in a working tree.
---Every read of it names `need`. Built only by core/review_span.
---@alias lookout.ReviewSpan lookout.CommitsReviewSpan | lookout.WorktreeReviewSpan

---@class lookout.CommitsReviewSpan
---@field kind "commits"
---@field need lookout.ObjectNeed
---@field base lookout.Sha
---@field head lookout.Sha

---@class lookout.WorktreeReviewSpan
---@field kind "worktree"
---@field need lookout.ObjectNeed
---@field base lookout.Sha
---@field head nil       a git read given it reads the working tree
---@field root string

---What the tab's items are placed against: the whole target's span, never a narrowed or interdiff view's.
---A closed union, so a span with both a head and a root, or with neither, cannot be written.
---  pr:       a pull request, from its merge base (`base`) to its head. `pr.base_oid` is the PR's recorded
---            base, which the merge base of a LEFT draft's commit is found with.
---  commits:  a commit or since-last-look review. No PR, so no base a LEFT draft was diffed against.
---  worktree: a branch review, from `base` to the working tree at `root`. No head, so no line item written
---            at a commit is placed on it.
---@alias lookout.PlacementSpan
---| lookout.PrSpan
---| lookout.CommitsSpan
---| { kind: "worktree", base: lookout.Sha, root: string }

---@class lookout.PrSpan
---@field kind "pr"
---@field base lookout.Sha
---@field head lookout.Sha
---@field pr { number: integer, base_oid: lookout.Sha }

---@class lookout.CommitsSpan
---@field kind "commits"
---@field base lookout.Sha
---@field head lookout.Sha

-- Placed items -----------------------------------------------------------------------------------------------

---The document's live drafts and notes, each where it stands on the loaded span. An item the span cannot
---place (a line item written at a commit, on a worktree span), or whose item drift is still being read, is
---left out. One whose item drift could not be read is outdated with cause "unreadable".
---@class lookout.PlacedItems
---@field drafts lookout.PlacedDraft[]
---@field notes lookout.PlacedNote[]

-- Placements (orchestrator/placements.lua) -------------------------------------------------------------------

---@class lookout.PlacementsDeps
---@field objects lookout.ObjectStore
---@field state lookout.ReviewState                           the document is read from state:loaded() at each call
---@field token lookout.Token                                 the tab's: false once it closed, and then nothing is answered or said
---@field notify lookout.NotifyFn                             the combined warning (FR-021), at WARN
---@field log fun(line: string)                               the Session's log: given each defect, with its traceback
---@field content_of fun(path: lookout.RepoPath): string[]?   the working-tree content the tab has for a file; nil: none

---One review tab's placements. Each item drift (side, commit, path) is read at most once per loaded span,
---and callers wanting one being read share that read (FR-022). One that cannot be read stays unreadable for
---the span, its items outdated, and is said in one line per path and commit (FR-021, FR-023).
---loaded(span): the tab loaded (or loaded again) its whole target: no item drift of the new span is read
---  yet, and an answer still out for an earlier span is dropped (FR-026). Narrowing and widening never call it.
---placed(cb): the document's items placed, cb called once, after the item drifts they need are read; before
---  the first `loaded`, after it. A call waiting while the span is replaced is answered for the new span.
---  Never called for a tab that closed.
---remember(): keeps the range each working-tree lines note has now, unless one is kept already, so a note a
---  relocation then moves is marked moved. Called before a relocation is applied.
---forget_unreadable(): the next placement reads each unreadable item drift again, and may say it again (R,
---  FocusGained). Item drifts already read, or being read, stay.
---@class lookout.Placements
---@field loaded fun(self: lookout.Placements, span: lookout.PlacementSpan)
---@field placed fun(self: lookout.Placements, cb: fun(p: lookout.PlacedItems))
---@field remember fun(self: lookout.Placements)
---@field forget_unreadable fun(self: lookout.Placements)

---require("lookout.orchestrator.placements"): Review builds one per tab when it opens, and hands it to
---Comments in the ReviewHandle.
---@class lookout.PlacementsModule
---@field new fun(deps: lookout.PlacementsDeps): lookout.Placements
