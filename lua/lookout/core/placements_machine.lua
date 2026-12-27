-- LC-2: one review tab's item-drift reads, waiting placed calls and warnings as a typed reducer (AD-1,
-- FR-021 to FR-023, FR-025). Pure: a step names its effects as data (reads to start, callers to answer,
-- warnings to say) and the orchestrator performs exactly those. The shapes are declared in
-- types/placements_machine.lua.
--
--   transition(holder, event)   load, ask, forget_unreadable, answer
--   placed(holder, doc, ...)    the document's items, placed through what the Holder has read
--
-- Read once: a read is started only for a key with no entry, so an ask joins a read that is out and uses one
-- that answered. Only `load` replaces the span, with a new generation and nothing read; an answer for an
-- earlier generation is stale and changes nothing. `load` itself reads only for the calls it carries over:
-- nothing is read until a placement asks.
--
-- A caller is ready once every key it was planned with is read or unreadable; with no keys, or only refused
-- ones, that is the step that plans it, the first load included. A step that leaves the Holder unloaded
-- readies nobody. forget_unreadable can take a key away from a call still waiting on another: the next step
-- with a document plans that call again, so it is answered with the key read afresh, never left waiting for
-- an entry nothing will write.
--
-- Warned once until the next `load` or `forget_unreadable`, which clear the warned pairs: after a step with a
-- document, a (path, commit) is warned when none of its keys is being read and a live line item's key is
-- unreadable. So LEFT and RIGHT failing one after the other is one warning counting both, and a pair whose
-- items are gone stays unmarked, to be warned when an item uses it again.

local first_ranges = require("lookout.core.first_ranges")
local placement = require("lookout.core.placement")
local placement_span = require("lookout.core.placement_span")

local M = {}
---@cast M lookout.placements.MachineModule

---@type lookout.placements.Holder
M.EMPTY = { kind = "unloaded", unplanned = {} }

---Parts as one id. Neither a sha nor a repository path holds a NUL, so no two lists of parts share one.
---@param ... string
---@return string
local function id_of(...)
  return table.concat({ ... }, "\0")
end

---@param key lookout.placements.Key
---@return string
local function key_id(key)
  return id_of(key.side, key.commit, key.path)
end

---A step whose holder leaves the orchestrator nothing to do.
---@param holder lookout.placements.Holder
---@return lookout.placements.TakenStep
local function quiet(holder)
  return { ok = true, holder = holder, effects = { start = {}, ready = {}, warn = {} } }
end

---@param h lookout.placements.Loaded
---@param changes { reads: table<string, lookout.placements.Entry>?, warned: table<string, true>?, waiters: lookout.placements.Waiter[]? }
---@return lookout.placements.Loaded
local function with(h, changes)
  return {
    kind = "loaded",
    generation = h.generation,
    span = h.span,
    reads = changes.reads or h.reads,
    warned = changes.warned or h.warned,
    waiters = changes.waiters or h.waiters,
  }
end

-- After an event ---------------------------------------------------------------------------------------------

---`h` with `callers` waiting too, and the reads to start for them. A waiter with a forgotten key is planned
---again with them.
---@param h lookout.placements.Loaded
---@param callers lookout.placements.Caller[]
---@param doc lookout.ReviewDoc
---@return lookout.placements.Loaded
---@return lookout.placements.ReadPlan[]
local function planned(h, callers, doc)
  ---@param w lookout.placements.Waiter
  local function forgotten(w)
    return vim.iter(w.keys):any(function(id)
      return h.reads[id] == nil
    end)
  end
  if #callers == 0 and not vim.iter(h.waiters):any(forgotten) then
    return h, {}
  end
  local reads = vim.tbl_extend("force", {}, h.reads) ---@type table<string, lookout.placements.Entry>
  local keys, start = {}, {} ---@type string[], lookout.placements.ReadPlan[]
  for _, plan in ipairs(placement_span.reads_needed(h.span, doc)) do
    local id = key_id(plan.key)
    keys[#keys + 1] = id
    if reads[id] == nil then
      if plan.kind == "refused" then
        reads[id] = { key = plan.key, read = { kind = "unreadable", error = plan.error } }
      else
        reads[id] = { key = plan.key, read = { kind = "reading" } }
        start[#start + 1] = plan
      end
    end
  end
  local waiters = {} ---@type lookout.placements.Waiter[]
  for _, w in ipairs(h.waiters) do
    waiters[#waiters + 1] = forgotten(w) and { caller = w.caller, keys = keys } or w
  end
  for _, caller in ipairs(callers) do
    waiters[#waiters + 1] = { caller = caller, keys = keys }
  end
  return with(h, { reads = reads, waiters = waiters }), start
end

---`h` without the waiters whose every key is settled, and their callers. Every key has an entry (`planned`).
---@param h lookout.placements.Loaded
---@return lookout.placements.Loaded
---@return lookout.placements.Caller[]
local function readied(h)
  local waiters, ready = {}, {} ---@type lookout.placements.Waiter[], lookout.placements.Caller[]
  for _, w in ipairs(h.waiters) do
    local waiting = vim.iter(w.keys):any(function(id)
      return h.reads[id].read.kind == "reading"
    end)
    if waiting then
      waiters[#waiters + 1] = w
    else
      ready[#ready + 1] = w.caller
    end
  end
  return with(h, { waiters = waiters }), ready
end

---`h` with the pairs to warn now marked, and their warnings, by path and commit.
---@param h lookout.placements.Loaded
---@param doc lookout.ReviewDoc
---@return lookout.placements.Loaded
---@return lookout.placements.Warning[]
local function warned(h, doc)
  local held = vim.tbl_extend("force", {}, h.warned) ---@type table<string, true>  pairs not to warn now
  local left = {} ---@type table<string, lookout.Error>  pairs whose LEFT key is unreadable
  for _, entry in pairs(h.reads) do
    local pair, read = id_of(entry.key.path, entry.key.commit), entry.read
    if read.kind == "reading" then
      held[pair] = true
    elseif read.kind == "unreadable" and entry.key.side == "LEFT" then
      left[pair] = read.error
    end
  end

  local found = {} ---@type table<string, lookout.placements.Warning>
  for count, section in pairs({ drafts = doc.drafts, notes = doc.notes }) do
    for _, item in pairs(section) do
      local need = not item.deleted and placement_span.need_for(h.span, item.value) or nil
      local entry = need and need.kind == "keyed" and h.reads[key_id(need.key)] or nil
      if entry and entry.read.kind == "unreadable" then
        local key = entry.key
        local pair = id_of(key.path, key.commit)
        if not held[pair] then
          local w = found[pair]
            or { path = key.path, commit = key.commit, drafts = 0, notes = 0, error = left[pair] or entry.read.error }
          w[count] = w[count] + 1
          found[pair] = w
        end
      end
    end
  end

  local marked, warn = vim.tbl_extend("force", {}, h.warned), {} ---@type table<string, true>, lookout.placements.Warning[]
  for pair, w in vim.spairs(found) do
    marked[pair], warn[#warn + 1] = true, w
  end
  return with(h, { warned = marked }), warn
end

---The step to `h` once `callers` are planned: what to start, whom to answer, what to warn.
---@param h lookout.placements.Loaded
---@param callers lookout.placements.Caller[]
---@param doc lookout.ReviewDoc
---@return lookout.placements.TakenStep
local function advance(h, callers, doc)
  local after, start = planned(h, callers, doc)
  local ready, warn
  after, ready = readied(after)
  after, warn = warned(after, doc)
  return { ok = true, holder = after, effects = { start = start, ready = ready, warn = warn } }
end

-- Events -----------------------------------------------------------------------------------------------------

---The callers `h` holds, in the order they asked.
---@param h lookout.placements.Holder
---@return lookout.placements.Caller[]
local function callers_of(h)
  if h.kind == "unloaded" then
    return h.unplanned
  end
  return vim.tbl_map(function(w)
    return w.caller
  end, h.waiters)
end

---@param h lookout.placements.Holder
---@param e lookout.placements.LoadEvent
---@return lookout.placements.TakenStep
local function on_load(h, e)
  local generation = h.kind == "loaded" and h.generation + 1 or 1
  local fresh = { kind = "loaded", generation = generation, span = e.span, reads = {}, warned = {}, waiters = {} }
  return advance(fresh, callers_of(h), e.doc)
end

---@param h lookout.placements.Holder
---@param e lookout.placements.AskEvent
---@return lookout.placements.TakenStep
local function on_ask(h, e)
  if h.kind == "unloaded" then
    return quiet({ kind = "unloaded", unplanned = vim.list_extend(vim.list_slice(h.unplanned), { e.caller }) })
  end
  return advance(h, { e.caller }, e.doc)
end

---@param h lookout.placements.Holder
---@return lookout.placements.TakenStep
local function on_forget(h)
  if h.kind == "unloaded" then
    return quiet(h)
  end
  local reads = {} ---@type table<string, lookout.placements.Entry>
  for id, entry in pairs(h.reads) do
    reads[id] = entry.read.kind ~= "unreadable" and entry or nil
  end
  return quiet(with(h, { reads = reads, warned = {} }))
end

---@param h lookout.placements.Holder
---@param e lookout.placements.AnswerEvent
---@return lookout.placements.Step
local function on_answer(h, e)
  if h.kind == "loaded" and e.generation < h.generation then
    return { ok = true, stale = true, holder = h }
  end
  local id = key_id(e.key)
  local entry = h.kind == "loaded" and e.generation == h.generation and h.reads[id] or nil
  if h.kind == "unloaded" or not entry or entry.read.kind ~= "reading" then
    return { ok = false, illegal = { from = h.kind, event = "answer" } }
  end
  local r = e.result
  local read = r.ok and { kind = "read", drift = r.value } or { kind = "unreadable", error = r.error }
  local reads = vim.tbl_extend("force", h.reads, { [id] = { key = entry.key, read = read } })
  return advance(with(h, { reads = reads }), {}, e.doc)
end

---One LC-2 step; the Holder given is never changed. An event the Holder cannot take is an illegal step, not
---an error: the orchestrator raises on it, as only a defect (a read answering twice) makes one.
---@param h lookout.placements.Holder
---@param e lookout.placements.Event
---@return lookout.placements.Step
function M.transition(h, e)
  local kind = e.kind
  if e.kind == "load" then
    return on_load(h, e)
  elseif e.kind == "ask" then
    return on_ask(h, e)
  elseif e.kind == "forget_unreadable" then
    return on_forget(h)
  elseif e.kind == "answer" then
    return on_answer(h, e)
  end
  return { ok = false, illegal = { from = h.kind, event = kind } }
end

-- Placing ----------------------------------------------------------------------------------------------------

---What a line item is placed through, as its need and the reads say. nil for a working-tree note, which is
---placed by its content instead, and for an item left out: it has no place on the span, or its item drift is
---not read yet.
---@param reads table<string, lookout.placements.Entry>
---@param need lookout.placements.ItemNeed
---@return lookout.ItemDrift?
local function drift_for(reads, need)
  if need.kind == "head" then
    return { kind = "head" }
  end
  local entry = need.kind == "keyed" and reads[key_id(need.key)] or nil
  if entry and entry.read.kind == "read" then
    return { kind = "drift", drift = entry.read.drift }
  elseif entry and entry.read.kind == "unreadable" then
    return { kind = "unreadable" }
  end
  return nil
end

---The document's live drafts and notes that can be placed now, where core/placement stands them: a list of
---each, in id order.
---@param h lookout.placements.Loaded  a caller is ready only once a span is loaded
---@param doc lookout.ReviewDoc
---@param first lookout.FirstRanges
---@param content_of fun(path: lookout.RepoPath): string[]?  the working-tree content the tab has for a file
---@return lookout.PlacedItems
function M.placed(h, doc, first, content_of)
  assert(h.kind == "loaded", "placed needs a loaded Holder")
  local ready, drifts = {}, {} ---@type lookout.Draft[], table<string, lookout.ItemDrift>
  for _, item in vim.spairs(doc.drafts) do
    local d = not item.deleted and item.value or nil
    if d and d.kind == "file" then
      ready[#ready + 1] = d
    elseif d then
      local at = drift_for(h.reads, placement_span.need_for(h.span, d))
      if at then
        ready[#ready + 1], drifts[id_of(d.side, d.commit, d.path)] = d, at
      end
    end
  end
  local drafts = placement.place_drafts(ready, function(side, commit, path)
    return drifts[id_of(side, commit, path)]
  end)

  local notes = {} ---@type lookout.PlacedNote[]
  for _, item in vim.spairs(doc.notes) do
    local n = not item.deleted and item.value or nil
    if n and n.kind == "file" then
      notes[#notes + 1] = placement.place_file_note(n)
    elseif n and n.kind == "lines" then
      local need = placement_span.need_for(h.span, n)
      local at = drift_for(h.reads, need)
      if need.kind == "worktree_note" then
        notes[#notes + 1] = placement.place_worktree_note(n, content_of(n.path), first_ranges.of(first, n))
      elseif at then
        notes[#notes + 1] = placement.place_line_note(n, at)
      end
    end
  end
  return { drafts = drafts, notes = notes }
end

return M
