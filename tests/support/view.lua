-- The view specs' shared scaffolding: a parsed Config, the floats open now, and the testcase wrapper that
-- closes every float however the body ends. One place owns the float-cleanup rule: world's reset keeps
-- the current window, which must not be a float a testcase left behind.
--
--   local view = require("support.view")
--   view.case("opens a float", function() ... end)       -- it(), floats closed after it
--   it("...", view.tidy(function() ... end, after))      -- the same as a body wrapper, `after` run last
--   view.floats()                                         -- the current tab's floats: { win, buf, lines }
--   view.config({ keys = ... })                           -- core/config.parse, raising on an error
--
-- The copies this replaces: close_floats/case (composer, peek, submit_view, thread_view, safe_buf),
-- tidy (help_view, log_view, review_keys), closing (start_picker: tidy with an `after` that leaves Insert
-- mode), floats (peek and thread_view: the current tab; picker, review_keys and start_picker: every tab,
-- now floats({ tab = "all" })), config (every view spec).

local M = {}

---A parsed Config over `opts`; raises naming the parse error.
---@param opts table?
---@return lookout.Config
function M.config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---@class support.view.Float
---@field win integer
---@field buf integer
---@field lines string[]  the buffer's lines when listed

---@class support.view.FloatsOpts
---@field tab integer|"all"|nil  a tabpage (default 0, the current one), or "all" for every tab

---The floats open now, in window order: those of the current tab, of `opts.tab`, or of every tab.
---@param opts support.view.FloatsOpts?
---@return support.view.Float[]
function M.floats(opts)
  local tab = opts and opts.tab or 0
  local wins = tab == "all" and vim.api.nvim_list_wins() or vim.api.nvim_tabpage_list_wins(tab --[[@as integer]])
  local out = {}
  for _, w in ipairs(wins) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      local b = vim.api.nvim_win_get_buf(w)
      out[#out + 1] = { win = w, buf = b, lines = vim.api.nvim_buf_get_lines(b, 0, -1, false) }
    end
  end
  return out
end

---Closes every float in every tab (one already closing is skipped). Neovim moves the cursor to a
---normal window as each closes.
function M.close_floats()
  for _, f in ipairs(M.floats({ tab = "all" })) do
    pcall(vim.api.nvim_win_close, f.win, true)
  end
end

---Deletes `buf` if it is still there.
---@param buf integer
function M.wipe(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

---`body` as a testcase body that closes every float after it, failed or not, then runs `after` (when
---given), and only then re-raises `body`'s error with its traceback.
---@param body fun()
---@param after fun()?
---@return fun()
function M.tidy(body, after)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    M.close_floats()
    if after then
      after()
    end
    if not ok then
      error(e, 0)
    end
  end
end

---A testcase whose floats are closed after it, failed or not (it(name, tidy(body, after))).
---@param name string
---@param body fun()
---@param after fun()?
function M.case(name, body, after)
  it(name, M.tidy(body, after))
end

return M
