---@meta lookout.types.mapping
-- CT-1 contract types: PR hunks, drift, overlay mapping and anchor relocation (AD-6, AD-27).
-- Declarations only. Frozen after Wave 1; only an operator Contract Revision changes this file.
-- Implementation files use these names and never redeclare them.

-- Lines --------------------------------------------------------------------------------------------

---A 1-based, inclusive range of lines. Always first <= last; an empty range is not a LineRange.
---@class lookout.LineRange
---@field first integer
---@field last integer

-- PR diffs (core/hunks.lua) ------------------------------------------------------------------------

---One hunk of a PR's unified diff from the merge base (old side) to the PR head (new side).
---Unified-diff numbering: when old_count is 0 (a pure addition), old_start is the old line the added
---lines follow (0 = above the first line); when new_count is 0 (a pure deletion), new_start is the new
---line the deleted lines followed. #old_lines == old_count and #new_lines == new_count.
---@class lookout.PrHunk
---@field old_start integer
---@field old_count integer
---@field new_start integer
---@field new_count integer
---@field old_lines string[]
---@field new_lines string[]

---A changed file's status, as git's raw diff names it: added, modified, deleted, renamed or copied.
---@alias lookout.FileStatus "A" | "M" | "D" | "R" | "C"

---One file of a PR's diff, keyed by status: a renamed or copied file names the path it came from, an
---added, modified or deleted one has no other path. A binary file has no hunks.
---@alias lookout.FileDiff lookout.FileDiffInPlace | lookout.FileDiffFromPath

---@class lookout.FileDiffInPlace
---@field path string
---@field old_path nil
---@field status "A" | "M" | "D"  added | modified | deleted
---@field binary boolean
---@field hunks lookout.PrHunk[]

---@class lookout.FileDiffFromPath
---@field path string
---@field old_path string  the path it was renamed or copied from
---@field status "R" | "C"  renamed | copied
---@field binary boolean
---@field hunks lookout.PrHunk[]

-- Drift (core/drift.lua): the single line-translation primitive (AD-6) ------------------------------

---How the lines of one line list (the old side) became another (the new side). Opaque: built only by
---drift.compute, drift.identity and drift.compose, read only through drift.translate_range,
---drift.translate_line and drift.changes. The fields below are its only public facts; the rest is
---core/drift.lua's.
---@class lookout.Drift
---@field old_len integer  line count of the old side
---@field new_len integer  line count of the new side

---One change of a drift (drift.changes): old lines old_before+1 .. old_before+old_count became new lines
---new_before+1 .. new_before+new_count. One count may be 0, never both: a scar (lines one drift of a
---compose inserted and the next removed) is no change.
---@class lookout.drift.Change
---@field old_before integer
---@field old_count integer
---@field new_before integer
---@field new_count integer

---Where an old-side range is on the new side.
---  same:    every line is unchanged, still contiguous, at the same line numbers
---  moved:   every line is unchanged and still contiguous, at other line numbers
---  changed: a line was edited or deleted, or lines were inserted between two of its lines; range is
---           the new-side lines now in its place
---  gone:    every line was deleted with nothing in their place; near is the new-side line the
---           deleted lines followed (0 = above the first line)
---@alias lookout.Translation lookout.TranslationSame | lookout.TranslationMoved | lookout.TranslationChanged | lookout.TranslationGone

---@class lookout.TranslationSame
---@field kind "same"
---@field range lookout.LineRange

---@class lookout.TranslationMoved
---@field kind "moved"
---@field range lookout.LineRange

---@class lookout.TranslationChanged
---@field kind "changed"
---@field range lookout.LineRange

---@class lookout.TranslationGone
---@field kind "gone"
---@field near integer

---Where one old-side line is on the new side: same/moved, its line now; changed, the first line of
---what replaced it; gone, the new-side line it followed (0 = above the first line).
---@class lookout.LineTranslation
---@field kind "same" | "moved" | "changed" | "gone"
---@field line integer

-- Overlay mapping (core/mapping.lua) ---------------------------------------------------------------

---Where a PR hunk's old lines are in the buffer (FR-002). The three outcomes are distinct:
---  exact:  the PR's lines are unchanged locally; range is where they are now
---  nearby: they were rewritten or deleted locally; range is the replacement region (clamped into
---          the buffer), drawn dimmed
---  insert: the hunk is a pure addition (old_count 0); after is the buffer line it follows
---          (0 = above the first line)
---@alias lookout.Mapping lookout.MappingExact | lookout.MappingNearby | lookout.MappingInsert

---@class lookout.MappingExact
---@field kind "exact"
---@field range lookout.LineRange

---@class lookout.MappingNearby
---@field kind "nearby"
---@field range lookout.LineRange

---@class lookout.MappingInsert
---@field kind "insert"
---@field after integer

-- Placement (core/placement.lua) -------------------------------------------------------------------

---Lines a draft or note is attached to, with the code they held when it was attached.
---#snapshot == range.last - range.first + 1. placement.capture builds a new one so from a file's lines. A
---stored lines note, or a draft with a range, serves as one too; a one-line draft (kind "line") has a
---`line` and no range, and placement.place_line_draft makes its anchor. core/store_parse.lua refuses an item
---whose snapshot does not cover its lines.
---@class lookout.LinesAnchor
---@field range lookout.LineRange
---@field snapshot string[]

---What placing a stored item needs to know about the content it was written on (AD-3, AD-6). Tagged, so
---"written on the loaded content" and "its drift could not be read" can never be confused:
---  head:       written on the loaded content: the stored lines stand (anchored)
---  drift:      the drift from the content its numbers count lines of to the loaded one
---  unreadable: that drift could not be read: a line draft or note is outdated, never placed at its
---              stored lines
---@alias lookout.ItemDrift
---| { kind: "head" }
---| { kind: "drift", drift: lookout.Drift }
---| { kind: "unreadable" }

---Where an anchor is on the loaded content. Never stored: recomputed from the anchor and its item drift.
---  anchored: same lines, same place; drifted: same lines, moved to range;
---  outdated: any of its lines changed or went, or its drift could not be read (FR-053); cause says which. An
---  outdated anchor is never re-placed.
---@alias lookout.Relocation lookout.RelocationAnchored | lookout.RelocationDrifted | lookout.RelocationOutdated

---@class lookout.RelocationAnchored
---@field kind "anchored"
---@field range lookout.LineRange

---@class lookout.RelocationDrifted
---@field kind "drifted"
---@field range lookout.LineRange

---@class lookout.RelocationOutdated
---@field kind "outdated"
---@field cause "changed" | "unreadable"

-- Module surfaces consumers import -----------------------------------------------------------------
-- Every function here is pure. A precondition stated here is a caller bug when broken: the function
-- raises rather than returning a value for an input outside its domain. The raised message names the
-- broken precondition; map_hunk's, capture's, relocate's, place_line_note's (its note's rev) and
-- place_worktree_note's also name the function itself.

---require("lookout.core.hunks")
---from_lines(base, head): the hunks from base to head numbered as git -U0 does (no context lines, each
---side holding exactly its changed lines), one per drift.changes change, in order. Every derivation of
---hunks from two versions of lines goes through drift.changes (FR-011): the branch review's diff and the
---overlay's peek take their PrHunks from here; the inline view (core/inline.lua) needs no PrHunk and
---reads drift.changes itself.
---@class lookout.HunksModule
---@field parse fun(diff_text: string): lookout.FileDiff[]
---@field from_lines fun(base: string[], head: string[]): lookout.PrHunk[]
---@field buffer_diff fun(path: lookout.RepoPath, base: string[]?, lines: string[]): lookout.FileDiff   -- base nil: the merge base lacks the file

---require("lookout.core.drift")
---compose(a, b) is a then b combined (a.new_len == b.old_len), not the minimal diff of a's old side
---and b's new side. An old line survives the composite only when it survives a and its image survives
---b. A gap where a inserted lines that b then removed still counts as changed for any range that
---spans it. So translating through compose(a, b) equals translating through a, then through b.
---@class lookout.DriftModule
---@field compute fun(old: string[], new: string[]): lookout.Drift
---@field identity fun(n: integer): lookout.Drift
---@field compose fun(a: lookout.Drift, b: lookout.Drift): lookout.Drift
---@field translate_range fun(d: lookout.Drift, r: lookout.LineRange): lookout.Translation
---@field translate_line fun(d: lookout.Drift, n: integer): lookout.LineTranslation
---changes(d): the drift's changes in order, at least one kept line between two. An old line outside
---every change translates same or moved to the line the changes before it shift it to; one inside a
---change translates changed or gone.
---@field changes fun(d: lookout.Drift): lookout.drift.Change[]
---@field word_spans fun(old_line: string, new_line: string): lookout.drift.WordSpans

---require("lookout.core.mapping")
---map_hunk(h, d): d drifts the merge base (old side) to the buffer (new side), so d.new_len is the
---buffer's line count (>= 1, as in every Neovim buffer). The hunk's old lines lie within d's old side.
---same/moved maps to exact, changed/gone to nearby (clamped into d.new_len), old_count 0 to insert.
---@class lookout.MappingModule
---@field map_hunk fun(h: lookout.PrHunk, d: lookout.Drift): lookout.Mapping

---require("lookout.core.placement"): the one rule for where a stored draft or note stands on the loaded
---content (FR-010). One entry point per item kind: a line item cannot be placed without its ItemDrift, a
---file item takes none. The items and placed items are types/comments.lua's.
---capture(lines, range): the anchor on lines[range.first..range.last]. The range lies within lines.
---relocate(a, d): the anchor's range lies within d's old side. same → anchored, moved → drifted,
---changed/gone → outdated (changed).
---relocation(a, at): head → its own lines; a drift whose old side holds them → relocate; one whose old side
---lacks them → outdated (changed); unreadable → outdated (unreadable).
---stands_on(at, range): anchored or drifted at exactly `range`; never for an outdated one.
---place_line_draft(d, at): `at` runs from the file d's numbers count (its side at d.commit) to the same
---side's file loaded: the head file's drift for a RIGHT draft; for a LEFT one the base file's, from the base
---d.commit was diffed against to the base the tab loaded (identity when the base did not move).
---place_drafts(drafts, drift_of): each line draft through drift_of(d.side, d.commit, d.path), so a LEFT
---draft never meets a head file's drift; never called for a file draft.
---place_line_note(n, at): a note written at a commit; raises for one on the working tree.
---place_worktree_note(n, now, first): a note on the working tree (raises for one written at a commit), on the
---content the tab has for its file (nil: none, so it stands at its stored range): anchored at `first`, the
---range the tab first saw it at, drifted elsewhere, outdated (changed) once `now` does not hold its code at
---its range.
---worktree_relocations(doc, path, seen, now): a put_note at its new range for each live working-tree lines
---note of path whose code moved, in id order; seen is the content last seen for the file (nil: none).
---@class lookout.PlacementModule
---@field capture fun(lines: string[], range: lookout.LineRange): lookout.LinesAnchor
---@field relocate fun(a: lookout.LinesAnchor, d: lookout.Drift): lookout.Relocation
---@field relocation fun(a: lookout.LinesAnchor, at: lookout.ItemDrift): lookout.Relocation
---@field stands_on fun(at: lookout.Relocation, range: lookout.LineRange): boolean
---@field place_file_draft fun(d: lookout.FileDraft): lookout.PlacedFileDraft
---@field place_line_draft fun(d: lookout.LineDraft, at: lookout.ItemDrift): lookout.PlacedLineDraft
---@field place_drafts fun(drafts: lookout.Draft[], drift_of: fun(side: lookout.Side, commit: lookout.Sha, path: lookout.RepoPath): lookout.ItemDrift): lookout.PlacedDraft[]
---@field place_file_note fun(n: lookout.FileNote): lookout.PlacedNote
---@field place_line_note fun(n: lookout.LinesNote, at: lookout.ItemDrift): lookout.PlacedNote  n.rev.kind == "commit"
---@field place_worktree_note fun(n: lookout.LinesNote, now: string[]?, first: lookout.LineRange): lookout.PlacedNote  n.rev.kind == "worktree"
---@field worktree_relocations fun(doc: lookout.ReviewDoc, path: lookout.RepoPath, seen: string[]?, now: string[]): lookout.DocChange[]
