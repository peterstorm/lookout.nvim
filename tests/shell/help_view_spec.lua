-- shell/help_view: the review tab's g? help (AD-17, FR-037) over real windows. The help shows the lines
-- core/review_keys.help_lines gives in a float lookout made through safe_buf (AD-8), with the keys
-- `config.view_keys(cfg, "help")` returns. world's after-each cleanup unloads lookout and closes every
-- window, so each testcase requires the module afresh.

require("support.world")

---@return table
local function help_view()
  return require("lookout.shell.help_view")
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---@param win integer
---@return string
local function title_of(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) == "table" then
    return vim.trim(table.concat(vim.tbl_map(function(c)
      return c[1]
    end, title)))
  end
  return vim.trim(title or "")
end

---The help floats open now.
---@return integer[]
local function help_wins()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= "" and title_of(w) == "lookout keys"
  end, vim.api.nvim_list_wins())
end

---The buffer-local lookout normal-mode map for `lhs` in `buf`, or nil.
---@param buf integer
---@param lhs string
---@return table?
local function lookout_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    local m = vim.fn.maparg(lhs, "n", false, true)
    if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
    return nil
  end)
end

---@param lhs string
local function press(lhs)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(lhs, true, false, true), "mx", false)
end

---Closes every float `body` leaves open, failed or not: world's reset keeps the current window, which
---a float holding the cursor would be.
---@param body fun()
---@return fun()
local function tidy(body)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    for _, w in ipairs(vim.api.nvim_list_wins()) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then
        pcall(vim.api.nvim_win_close, w, true)
      end
    end
    if not ok then
      error(e, 0)
    end
  end
end

local LINES = { "]c   next hunk", "g?   list the review keys", "<CR> open the line: file, commit, thread or section" }

describe("help_view.open", function()
  it("opens a float titled lookout keys with the cursor on its first line, in a safe read-only buffer", tidy(function()
    local view = help_view().open(LINES, config())
    eq({ view.win }, help_wins())
    eq(view.win, vim.api.nvim_get_current_win(), "the cursor is in the help")
    eq({ 1, 0 }, vim.api.nvim_win_get_cursor(view.win))
    eq(view.bufnr, vim.api.nvim_win_get_buf(view.win))
    eq(true, vim.b[view.bufnr].lookout_safe)
    eq(false, vim.bo[view.bufnr].modeline)
    eq(false, vim.bo[view.bufnr].modifiable)
    eq("nofile", vim.bo[view.bufnr].buftype)
  end))

  it("shows the lines as given, the float as wide as the longest and as tall as the lines", tidy(function()
    local view = help_view().open(LINES, config())
    eq(LINES, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
    local cfg = vim.api.nvim_win_get_config(view.win)
    eq(#LINES[3], cfg.width)
    eq(#LINES, cfg.height)
  end))

  it("says so when no key is active", tidy(function()
    local view = help_view().open({}, config())
    eq({ "no review keys are active" }, vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false))
  end))

  it("strips control characters from what it shows", tidy(function()
    local view = help_view().open({ "]c  next \27[2J hunk\r", "x\194\155y" }, config())
    local shown = vim.api.nvim_buf_get_lines(view.bufnr, 0, -1, false)
    for _, l in ipairs(shown) do
      eq(nil, l:find("[%z\1-\8\11-\31\127]"), vim.inspect(l))
      eq(nil, l:find("\194[\128-\159]"), vim.inspect(l))
    end
  end))

  it("closes on q, its default close key", tidy(function()
    local view = help_view().open(LINES, config())
    truthy(lookout_map(view.bufnr, "q") ~= nil, "q mapped")
    press("q")
    eq({}, help_wins())
  end))

  it("binds keys.views.help.close where it is remapped, and nothing where it is false (FR-075)", tidy(function()
    local remapped = help_view().open(LINES, config({ keys = { views = { help = { close = "<leader>q" } } } }))
    eq(nil, lookout_map(remapped.bufnr, "q"), "q not mapped")
    press("<leader>q")
    eq({}, help_wins())

    local disabled = help_view().open(LINES, config({ keys = { views = { help = { close = false } } } }))
    eq(nil, lookout_map(disabled.bufnr, "q"))
    eq({ disabled.win }, help_wins())
  end))

  it("replaces a help already open", tidy(function()
    local first = help_view().open(LINES, config())
    vim.api.nvim_set_current_win(vim.fn.win_getid(1))
    local second = help_view().open({ "s  submit the review" }, config())
    eq({ second.win }, help_wins())
    eq(false, vim.api.nvim_win_is_valid(first.win))
  end))
end)
