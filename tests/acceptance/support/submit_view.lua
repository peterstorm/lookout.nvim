-- Driving the CT-7 submission the way a user does, over review_world's PR #142 (AD-9, AD-15): the review
-- tab (`:Review 142`, a file opened from the panel, drafts written through the composer, the panel's
-- Pending section) and the submit view (`s` in the panel, the body editor, <Tab> and <C-s>). Every step
-- goes through the production path (support.driver's press and review, review_driver's composer) and
-- every wait is bounded (WAIT_MS). Both sessions of submit_spec use it: the spec's and the submit peer's
-- (support/submit_peer.lua), so what a peer does is what a testcase does.
--
--   local sv = require("acceptance.support.submit_view")
--   local tab = sv.open_review()
--   sv.open_file("src/auth.lua", content.lines("head", "src/auth.lua"))
--   sv.draft_at({ line = 32, body = "draft at 32" })
--   local view = sv.open_submit(); sv.type_body(view, "Overall"); sv.confirm(view)
--
-- The submit view's surface is declared in lua/lookout/types/submit.lua ("On screen: the submit view").

local driver = require("support.driver")
local content = require("acceptance.support.review_content")
local screen = require("acceptance.support.review_screen")
local rd = require("acceptance.support.review_driver")

local M = {}

-- The review tab -------------------------------------------------------------------------------------------------

---`:Review 142`; waits for its panel (its Files section; the title is not checked: some cases change the
---PR) and answers the review's tab.
---@return integer tab
function M.open_review()
  driver.review(tostring(content.PR))
  driver.wait_for("the review panel of #142", function()
    return rd.panel_ready({ title = false })
  end)
  return vim.api.nvim_get_current_tabpage()
end

---<CR> on a file's panel line; waits until the pane shows it with `lines`.
---@param path string
---@param lines string[]
function M.open_file(path, lines)
  rd.open_file(path, lines)
end

---c (or V…c on a range) on the file pane's line, the text typed, :w, the composer closed.
---@param d { line: integer, last: integer?, body: string }
function M.draft_at(d)
  rd.draft_at(d.line, d.body, { last = d.last })
end

---The panel's Pending section: its header and entries; nil while the panel has none.
---@param tab integer?
---@return string[]?
function M.pending(tab)
  if screen.panel(tab) == nil then
    return nil
  end
  local lines = screen.panel_lines(tab)
  local first = screen.section(lines, "Pending")
  if first == nil then
    return nil
  end
  local block = { lines[first] }
  for i = first + 1, #lines do
    if not vim.startswith(lines[i], "  ") then
      break
    end
    block[#block + 1] = lines[i]
  end
  return block
end

---The Pending section's header line, or nil.
---@param tab integer?
---@return string?
function M.pending_header(tab)
  local block = M.pending(tab)
  return block and block[1]
end

---The Pending header for `n` drafts.
---@param n integer
---@return string
function M.drafts_header(n)
  return ("Pending  %d draft%s"):format(n, n == 1 and "" or "s")
end

---Focuses the panel's first line and presses `s`.
function M.press_s()
  screen.focus(assert(screen.panel(), "no review panel in the current tab"), 1)
  driver.press("s")
end

-- The submit view (types/submit.lua, "On screen: the submit view") -------------------------------------------------

---@class submit.View
---@field summary { win: integer, buf: integer }   the read-only float holding the "Event: " line
---@field editor { win: integer, buf: integer }    the body editor (acwrite)

---The current tab's submit view, or nil while it is not open.
---@return submit.View?
function M.submit_view()
  local summary, editor
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if screen.is_safe(buf) then
      if vim.bo[buf].buftype == "acwrite" then
        editor = editor or { win = win, buf = buf }
      elseif vim.api.nvim_win_get_config(win).relative ~= "" and screen.find(screen.buf_lines(buf), "^Event: ") then
        summary = summary or { win = win, buf = buf }
      end
    end
  end
  return summary and editor and { summary = summary, editor = editor } or nil
end

---`s` in the panel; waits for the submit view.
---@return submit.View
function M.open_submit()
  M.press_s()
  return driver.wait_for("the submit view (a lookout float with an Event: line, and the body editor)", M.submit_view)
end

---The offered event labels in order and the chosen one, from the summary's "Event: " line.
---@param view submit.View
---@return { labels: string[], chosen: string? }
function M.events_of(view)
  local lines = screen.buf_lines(view.summary.buf)
  local line = lines[assert(screen.find(lines, "^Event: "), "no Event: line")]
  local out = { labels = {} }
  for part in vim.gsplit(line:sub(#"Event: " + 1), "  ", { plain = true }) do
    local chosen = part:match("^%[(.+)%]$")
    out.labels[#out.labels + 1] = chosen or part
    out.chosen = chosen or out.chosen
  end
  return out
end

---A summary section ("Inline", "Into the body"): its count, its entry lines and their quoted code.
---@param view submit.View
---@param name string
---@return { count: integer, entries: string[], quoted: string[] }?
function M.section(view, name)
  local lines = screen.buf_lines(view.summary.buf)
  for i, line in ipairs(lines) do
    local n = line:match("^" .. vim.pesc(name) .. "  (%d+)$")
    if n then
      local out = { count = tonumber(n), entries = {}, quoted = {} }
      for j = i + 1, #lines do
        if vim.startswith(lines[j], "    > ") then
          out.quoted[#out.quoted + 1] = lines[j]:sub(#"    > " + 1)
        elseif vim.startswith(lines[j], "  ") then
          out.entries[#out.entries + 1] = lines[j]
        else
          break
        end
      end
      return out
    end
  end
  return nil
end

---Types the review body into the view's editor.
---@param view submit.View
---@param text string
function M.type_body(view, text)
  rd.type_text(text, { win = view.editor.win })
end

---<Tab> (keys.views.submit.next_event) in the body editor.
---@param view submit.View
function M.next_event(view)
  vim.api.nvim_set_current_win(view.editor.win)
  driver.press("<Tab>")
end

---<C-s> (keys.views.submit.confirm) in the body editor.
---@param view submit.View
function M.confirm(view)
  vim.api.nvim_set_current_win(view.editor.win)
  driver.press("<C-s>")
end

return M
