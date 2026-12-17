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
---drift.compute, drift.identity and drift.compose, read only through drift.translate_range and
---drift.translate_line. The fields below are its only public facts; the rest is core/drift.lua's.
---@class lookout.Drift
---@field old_len integer  line count of the old side
---@field new_len integer  line count of the new side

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

-- Anchors (core/anchor.lua) ------------------------------------------------------------------------

---Lines a draft, note or viewed mark is attached to, with the code they held when it was attached.
---Built only by anchor.capture, so #snapshot == range.last - range.first + 1.
---@class lookout.LinesAnchor
---@field range lookout.LineRange
---@field snapshot string[]

---Where an anchor is after a drift. Never stored: recomputed from the anchor and the drift.
---  anchored: same lines, same place; drifted: same lines, moved to range;
---  outdated: any of its lines changed or went (FR-053). An outdated anchor is never re-placed.
---@alias lookout.Relocation lookout.RelocationAnchored | lookout.RelocationDrifted | lookout.RelocationOutdated

---@class lookout.RelocationAnchored
---@field kind "anchored"
---@field range lookout.LineRange

---@class lookout.RelocationDrifted
---@field kind "drifted"
---@field range lookout.LineRange

---@class lookout.RelocationOutdated
---@field kind "outdated"

-- Module surfaces consumers import -----------------------------------------------------------------
-- Every function here is pure. A precondition stated here is a caller bug when broken: the function
-- raises rather than returning a value for an input outside its domain. The raised message names the
-- broken precondition; map_hunk's, capture's and relocate's also name the function itself.

---require("lookout.core.hunks")
---@class lookout.HunksModule
---@field parse fun(diff_text: string): lookout.FileDiff[]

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

---require("lookout.core.mapping")
---map_hunk(h, d): d drifts the merge base (old side) to the buffer (new side), so d.new_len is the
---buffer's line count (>= 1, as in every Neovim buffer). The hunk's old lines lie within d's old side.
---same/moved maps to exact, changed/gone to nearby (clamped into d.new_len), old_count 0 to insert.
---@class lookout.MappingModule
---@field map_hunk fun(h: lookout.PrHunk, d: lookout.Drift): lookout.Mapping

---require("lookout.core.anchor")
---capture(lines, range): the anchor on lines[range.first..range.last]. The range lies within lines.
---relocate(a, d): the anchor's range lies within d's old side. same → anchored, moved → drifted,
---changed/gone → outdated.
---@class lookout.AnchorModule
---@field capture fun(lines: string[], range: lookout.LineRange): lookout.LinesAnchor
---@field relocate fun(a: lookout.LinesAnchor, d: lookout.Drift): lookout.Relocation
