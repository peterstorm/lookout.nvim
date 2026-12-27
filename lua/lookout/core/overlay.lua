-- core/overlay: the overlay model (FR-003, FR-004, FR-012). Pure.
--
-- build turns each touching PR's placed hunks into marks (one per line and PR, on the lines marked_lines
-- gives), regions and one label per region; status turns the LC-2 state into the statusline text, reading the
-- data's age only through index_machine.age_minutes; nothing_found says what finding no PR on a line or in a file
-- means, which is "no open PR changes it" only when every open PR was read. Types: lookout.Overlay and its parts, and
-- lookout.IndexState, in types/overlay.lua; lookout.Mapping in types/mapping.lua.

local index_machine = require("lookout.core.index_machine")
local result = require("lookout.core.result")
local target = require("lookout.core.target")

local M = {}

---One PR hunk placed in the buffer.
---@class lookout.overlay.Hunk
---@field mapping lookout.Mapping  where its old lines are in the buffer (mapping.map_hunk)
---@field added integer            how many lines it adds (its new_count): an addition's label count

---One PR touching the buffer, with its hunks in the buffer's file.
---@class lookout.overlay.Touch
---@field pr lookout.PrSummary
---@field hunks lookout.overlay.Hunk[]

---When one PR marks a line twice, the lower rank wins.
local KIND_RANK = { exact = 1, nearby = 2, insert = 3 }

local function capitalized(s)
  return s:sub(1, 1):upper() .. s:sub(2)
end

---@type table<lookout.OverlayMarkKind, table<lookout.OverlayStyle, lookout.OverlaySignHl>>
local SIGN_HL = {}
for kind in pairs(KIND_RANK) do
  SIGN_HL[kind] = {}
  for _, style in ipairs({ "open", "draft", "mine" }) do
    SIGN_HL[kind][style] = "LookoutOverlay" .. capitalized(kind) .. capitalized(style)
  end
end

---The highlight group a mark's sign is drawn in: derived from its kind and style, never stored.
---@param kind lookout.OverlayMarkKind
---@param style lookout.OverlayStyle
---@return lookout.OverlaySignHl
function M.sign_hl(kind, style)
  return assert((SIGN_HL[kind] or {})[style], "sign_hl needs an overlay mark kind and style")
end

---FR-003's style. Authorship wins over draft: the viewer's own draft is drawn as mine.
---@param pr lookout.PrSummary
---@param viewer string
---@return lookout.OverlayStyle
local function style_of(pr, viewer)
  local author = pr.author
  if pr.viewer_is_author or (author.kind == "user" and author.login == viewer) then
    return "mine"
  end
  return pr.is_draft and "draft" or "open"
end

---The buffer lines a mapping marks, clamped into 1..buf_len; an insert marks the line it follows
---(line 1 for an addition above the first line). The one rule build and every reader of a mark's
---hunks (orchestrator/overlay's peek) share.
---@param m lookout.Mapping
---@param buf_len integer
---@return integer first, integer last
function M.marked_lines(m, buf_len)
  local function clamp(n)
    return math.min(math.max(n, 1), buf_len)
  end
  if m.kind == "insert" then
    return clamp(m.after), clamp(m.after)
  end
  return clamp(m.range.first), clamp(m.range.last)
end

---One PR's maximal run of consecutive marked lines.
---@class lookout.overlay.Run
---@field first integer
---@field last integer
---@field order integer        the PR's position in build's input
---@field insert_only boolean  every line of the run is an insert mark
---@field added integer        lines the run's additions add

---One PR's marks (line -> kind, the best-ranked of its hunks there) and its runs, in line order.
---@param touch lookout.overlay.Touch
---@param order integer
---@param buf_len integer
---@return table<integer, lookout.OverlayMarkKind> kinds, lookout.overlay.Run[] runs
local function place(touch, order, buf_len)
  local kinds, added, lines = {}, {}, {}
  for _, h in ipairs(touch.hunks) do
    local kind = h.mapping.kind
    local first, last = M.marked_lines(h.mapping, buf_len)
    for line = first, last do
      if not kinds[line] then
        lines[#lines + 1] = line
      end
      if not kinds[line] or KIND_RANK[kind] < KIND_RANK[kinds[line]] then
        kinds[line] = kind
      end
    end
    if kind == "insert" then
      added[first] = (added[first] or 0) + h.added
    end
  end
  table.sort(lines)
  local runs = {}
  for _, line in ipairs(lines) do
    local run = runs[#runs]
    if not run or run.last + 1 < line then
      run = { first = line, last = line, order = order, insert_only = true, added = 0 }
      runs[#runs + 1] = run
    end
    run.last = line
    run.insert_only = run.insert_only and kinds[line] == "insert"
    run.added = run.added + (added[line] or 0)
  end
  return kinds, runs
end

local function by_position(a, b)
  if a.first ~= b.first then
    return a.first < b.first
  end
  return a.order < b.order
end

---Every PR's runs merged into regions: runs sharing a line join one region; runs that only meet end to
---end stay apart. Each group's runs are in (first line, input order) order, so its first run's PR is the
---label PR.
---@param runs lookout.overlay.Run[]
---@return { first: integer, last: integer, runs: lookout.overlay.Run[] }[]
local function group(runs)
  table.sort(runs, by_position)
  local groups = {}
  for _, run in ipairs(runs) do
    local g = groups[#groups]
    if g and run.first <= g.last then
      g.last = math.max(g.last, run.last)
      g.runs[#g.runs + 1] = run
    else
      groups[#groups + 1] = { first = run.first, last = run.last, runs = { run } }
    end
  end
  return groups
end

local function author_name(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

---FR-004's label: "#n author · title", or "#n adds K lines" when the label PR only adds lines in the
---region; " +N" when N more PRs share it.
---@param pr lookout.PrSummary
---@param runs lookout.overlay.Run[]  the label PR's runs in the region
---@param others integer
---@return string
local function label_text(pr, runs, others)
  local insert_only, added = true, 0
  for _, run in ipairs(runs) do
    insert_only = insert_only and run.insert_only
    added = added + run.added
  end
  local text = insert_only and ("#%d adds %d %s"):format(pr.number, added, added == 1 and "line" or "lines")
    or ("#%d %s · %s"):format(pr.number, author_name(pr.author), pr.title)
  return others > 0 and ("%s +%d"):format(text, others) or text
end

---@param per_pr lookout.overlay.Touch[]  the PRs touching the buffer's file, most relevant first
---@param viewer string                   the viewer's login (FR-003's "mine")
---@param buf_len integer                 the buffer's line count, >= 1
---@return lookout.Overlay
function M.build(per_pr, viewer, buf_len)
  assert(buf_len >= 1, "overlay build needs a buffer of at least one line")
  local marks, all_runs = {}, {}
  for order, touch in ipairs(per_pr) do
    local kinds, runs = place(touch, order, buf_len)
    local style = style_of(touch.pr, viewer)
    for line, kind in pairs(kinds) do
      marks[#marks + 1] = { line = line, kind = kind, pr = touch.pr.number, style = style, order = order }
    end
    vim.list_extend(all_runs, runs)
  end
  table.sort(marks, function(a, b)
    if a.line ~= b.line then
      return a.line < b.line
    end
    return a.order < b.order
  end)

  local labels, regions = {}, {}
  for _, g in ipairs(group(all_runs)) do
    local prs, runs_of = {}, {}
    for _, run in ipairs(g.runs) do
      if not runs_of[run.order] then
        runs_of[run.order] = {}
        prs[#prs + 1] = per_pr[run.order].pr.number
      end
      table.insert(runs_of[run.order], run)
    end
    local lead = g.runs[1].order -- `group` orders the runs so the first one's PR is the label PR
    regions[#regions + 1] = { first = g.first, last = g.last, prs = prs }
    labels[#labels + 1] = {
      line = g.first,
      text = label_text(per_pr[lead].pr, runs_of[lead], #prs - 1),
      pr = per_pr[lead].pr.number,
    }
  end

  return {
    marks = vim.tbl_map(function(m)
      return { line = m.line, kind = m.kind, pr = m.pr, style = m.style }
    end, marks),
    labels = labels,
    regions = regions,
  }
end

---The statusline text (FR-012): "⎇ 3 PRs", "⎇ 3 PRs · stale 9m" while the shown index is stale, and ""
---when no PR touches the file or no index is shown. Which states show an index is index_machine's
---rule (good_index), asked here rather than read off the state's fields.
---@param state lookout.IndexState
---@param touching integer  open PRs touching the current file
---@param now integer       epoch seconds
---@return string
function M.status(state, touching, now)
  if touching < 1 or not index_machine.good_index(state) then
    return ""
  end
  local text = ("⎇ %d %s"):format(touching, touching == 1 and "PR" or "PRs")
  local age = index_machine.age_minutes(state, now)
  return age and ("%s · stale %dm"):format(text, age) or text
end

---The numbers of `prs`: "#142", "#142 and #150", "#142, #150 and #151".
---@param prs lookout.UnreadPr[]
---@return string
local function numbers(prs)
  local all = vim.tbl_map(function(u)
    return "#" .. u.pr
  end, prs)
  local last = table.remove(all)
  return #all > 0 and (table.concat(all, ", ") .. " and " .. last) or last
end

---What a look for the open PRs changing `what` that found none is told with, by what the Overlay knows.
---@type table<string, fun(what: string, known: lookout.OverlayKnowledge, now: integer): string>
local NOTHING_FOUND = {
  off = function(_, known)
    return "the overlay is off here: " .. result.reason(known.reason)
  end,
  no_index = function(what, known)
    return ("whether an open PR changes %s is not known: %s"):format(what, result.reason(known.error))
  end,
  no_file = function()
    return "no open PR changes this buffer: it is no file of this repository"
  end,
  not_read = function(what)
    return ("whether an open PR changes %s is not known yet: the open PRs' changes here are still to be read"):format(what)
  end,
  read = function(what, known, now)
    if #known.unread > 0 then
      return ("whether an open PR changes %s is not known: the changes of %s in this file could not be read: %s"):format(
        what,
        numbers(known.unread),
        result.reason(known.unread[1].error)
      )
    end
    local text = "no open PR changes " .. what
    local index = assert(index_machine.good_index(known.index), "an overlay read with no good index")
    local hidden = target.hidden_line({ shown = index.shown, total_open = index.total_open })
    if hidden then
      text = ("%s (%s)"):format(text, hidden)
    end
    local age = index_machine.age_minutes(known.index, now)
    return age and ("%s, as of %d min ago: %s"):format(text, age, result.reason(known.index.error)) or text
  end,
}

---The line for a peek or a pick that found no PR changing `what` ("line 45", the file's path): "no open PR
---changes it" only when that is known, else why it is not.
---@param what string
---@param known lookout.OverlayKnowledge
---@param now integer  epoch seconds
---@return string
function M.nothing_found(what, known, now)
  return "lookout: " .. NOTHING_FOUND[known.kind](what, known, now)
end

return M
