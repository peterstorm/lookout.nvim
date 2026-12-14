-- shell/review_keys: the review tab's keys on real buffers (AD-17, FR-037, FR-075). A port made by
-- `new` binds buffer-local normal-mode maps (desc "lookout: <desc>") on each buffer `attach` hands it,
-- by buffer kind and the tab's target kind, under the lhs core/review_keys.resolve gives; dispatches a
-- press to the one handler `register` took, with the tab, buffer kind, cursor line and (panel) the line's
-- PanelAction; owns `help` (g?), listing the registered keys in shell/help_view or, for a tab that reviews
-- nothing, telling so at WARN; and `detach` removes its maps from a buffer that outlives the tab (a real
-- worktree file), as closing the tab does.
-- world's after-each cleanup unloads lookout and closes every tab, window and buffer.

require("support.world")

---@return table
local function review_keys()
  return require("lookout.shell.review_keys")
end

---A parsed Config over `opts`.
---@param opts table?
---@return lookout.Config
local function config(opts)
  local r = require("lookout.core.config").parse(opts)
  assert(r.ok, vim.inspect(r.error))
  return r.value
end

---The buffer-local lookout normal-mode map for `lhs` in `buf`, or nil.
---@param buf integer
---@param lhs string
---@return table?
local function lookout_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    local m = vim.fn.maparg(lhs, "n", false, true)
    if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and m.desc:find("^lookout: ") then
      return m
    end
    return nil
  end)
end

---Every lookout map's lhs in `buf`, as maparg spells them back for `lhs_list`.
---@param buf integer
---@param lhs_list string[]
---@return string[]
local function mapped(buf, lhs_list)
  return vim.tbl_filter(function(lhs)
    return lookout_map(buf, lhs) ~= nil
  end, lhs_list)
end

---@param keys string
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---A buffer with `n` lines shown in the current window.
---@param n integer?
---@return integer
local function shown_buf(n)
  local buf = vim.api.nvim_create_buf(false, true)
  local lines = {}
  for i = 1, n or 10 do
    lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.api.nvim_win_set_buf(0, buf)
  return buf
end

---The floats open now, with their buffers' lines.
---@return { win: integer, buf: integer, lines: string[] }[]
local function floats()
  local out = {}
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(w).relative ~= "" then
      local b = vim.api.nvim_win_get_buf(w)
      out[#out + 1] = { win = w, buf = b, lines = vim.api.nvim_buf_get_lines(b, 0, -1, false) }
    end
  end
  return out
end

---Closes every float `body` leaves open, failed or not: world's reset keeps the current window, which
---a float holding the cursor would be.
---@param body fun()
---@return fun()
local function tidy(body)
  return function()
    local ok, e = xpcall(body, debug.traceback)
    for _, f in ipairs(floats()) do
      pcall(vim.api.nvim_win_close, f.win, true)
    end
    if not ok then
      error(e, 0)
    end
  end
end

---A port over `cfg` whose tabs review `kinds[tab]` (default open_pr for the current tab) and whose panel
---lines carry `actions[line]`. Every handler `record` makes appends its action id and ctx to `calls`;
---every notice the port gives is appended to `notices`.
---@param opts { cfg: lookout.Config?, kinds: table<integer, string>?, actions: table<integer, table>? }?
local function port(opts)
  opts = opts or {}
  local kinds = opts.kinds or { [vim.api.nvim_get_current_tabpage()] = "open_pr" }
  local calls = {}
  local notices = {}
  local keys = review_keys().new({
    config = opts.cfg or config(),
    target_kind = function(tab)
      return kinds[tab]
    end,
    panel_action = function(_, line)
      return (opts.actions or {})[line]
    end,
    notify = function(msg, level)
      notices[#notices + 1] = { msg = msg, level = level }
    end,
  })
  local function record(id)
    keys.register(id, function(ctx)
      calls[#calls + 1] = { id = id, ctx = ctx }
    end)
  end
  return keys, calls, record, kinds, notices
end

local PANEL_ONLY = { "<CR>", "<BS>", "=", "<Space>", "i", "s", "R", "g?", "q" }
local TAB_WIDE = { "]c", "[c", "]f", "[f", "]u", "]t", "[t", "K", "gF", "gx", "t", "c", "S", "C" }
local WORKTREE_LHS = { "<leader>rc", "<leader>rS", "<leader>rC", "<leader>rt" }

---Registers a recording handler for every action but help (the port's own).
local function register_all(record)
  for _, id in ipairs(require("lookout.core.review_keys").ACTIONS) do
    if id ~= "help" then
      record(id)
    end
  end
end

describe("attach", function()
  it("maps each registered action of the buffer kind under its default lhs, desc lookout: <desc>", function()
    local keys, _, record = port()
    record("next_hunk")
    record("open")
    local buf = shown_buf()
    keys.attach(vim.api.nvim_get_current_tabpage(), buf, "panel")
    eq("lookout: next hunk", lookout_map(buf, "]c").desc)
    eq("lookout: open the line: file, commit, thread or section", lookout_map(buf, "<CR>").desc)
    eq("lookout: list the review keys", lookout_map(buf, "g?").desc, "g? is the port's own action")
    eq(1, lookout_map(buf, "]c").nowait, "nowait: a user's longer global map does not delay it")
  end)

  it("maps no action without a handler", function()
    local keys, _, record = port()
    record("next_hunk")
    local buf = shown_buf()
    keys.attach(vim.api.nvim_get_current_tabpage(), buf, "panel")
    eq({ "g?", "]c" }, mapped(buf, vim.list_extend(vim.list_extend({}, PANEL_ONLY), TAB_WIDE)))
  end)

  it("binds panel-only keys in the panel alone and tab-wide keys in the panel and object buffers", function()
    local keys, _, record = port()
    register_all(record)
    local tab = vim.api.nvim_get_current_tabpage()
    local panel = shown_buf()
    keys.attach(tab, panel, "panel")
    local object = shown_buf()
    keys.attach(tab, object, "object")
    eq(PANEL_ONLY, mapped(panel, PANEL_ONLY))
    eq(TAB_WIDE, mapped(panel, TAB_WIDE))
    eq({}, mapped(object, PANEL_ONLY))
    eq(TAB_WIDE, mapped(object, TAB_WIDE))
    eq({}, mapped(object, WORKTREE_LHS))
  end)

  it("binds comment, suggest, file comment and layout under <leader>r… in worktree buffers, leaving c, S, C and t to Vim", function()
    local keys, _, record = port()
    register_all(record)
    local buf = shown_buf()
    keys.attach(vim.api.nvim_get_current_tabpage(), buf, "worktree")
    eq(WORKTREE_LHS, mapped(buf, WORKTREE_LHS))
    eq({ "]c", "[c", "]f", "[f", "]u", "]t", "[t", "K", "gF", "gx" }, mapped(buf, TAB_WIDE))
    eq({}, mapped(buf, PANEL_ONLY))
  end)

  it("binds only the actions that apply to the tab's target kind", function()
    local tab = vim.api.nvim_get_current_tabpage()
    local keys, _, record = port({ kinds = { [tab] = "commit" } })
    register_all(record)
    local buf = shown_buf()
    keys.attach(tab, buf, "panel")
    eq(nil, lookout_map(buf, "s"), "no submit on a commit")
    eq(nil, lookout_map(buf, "i"), "no interdiff on a commit")
    eq(nil, lookout_map(buf, "D"), "no catch-up on a commit")
    truthy(lookout_map(buf, "y") ~= nil, "copy notes on a commit")

    vim.cmd("tabnew")
    local pr_tab = vim.api.nvim_get_current_tabpage()
    local pr_keys, _, pr_record = port({ kinds = { [pr_tab] = "open_pr" } })
    register_all(pr_record)
    local pr_buf = shown_buf()
    pr_keys.attach(pr_tab, pr_buf, "panel")
    truthy(lookout_map(pr_buf, "s") ~= nil and lookout_map(pr_buf, "i") ~= nil, "submit and interdiff on an open PR")
    eq(nil, lookout_map(pr_buf, "y"), "no copy notes on a PR")
    eq(nil, lookout_map(pr_buf, "D"), "no catch-up on a PR")
  end)

  it("applies keys remaps and false: ]h moves, ]c and g? are unmapped (FR-075)", function()
    local keys, _, record = port({ cfg = config({ keys = { next_hunk = "]h", help = false, worktree = { comment = "<leader>wc" } } }) })
    record("next_hunk")
    record("comment")
    local tab = vim.api.nvim_get_current_tabpage()
    local panel = shown_buf()
    keys.attach(tab, panel, "panel")
    local file = shown_buf()
    keys.attach(tab, file, "worktree")
    eq({ "]h", "c" }, mapped(panel, { "]h", "]c", "g?", "c" }))
    eq({ "]h", "<leader>wc" }, mapped(file, { "]h", "]c", "<leader>wc", "<leader>rc", "c" }))
  end)

  it("raises when the tab reviews nothing: attach follows the target's resolution", function()
    local keys = port({ kinds = {} })
    local ok, err = pcall(keys.attach, vim.api.nvim_get_current_tabpage(), shown_buf(), "panel")
    eq(false, ok)
    truthy(tostring(err):find("no review target", 1, true), tostring(err))
  end)

  it("raises on a buffer kind outside the closed set", function()
    local keys = port()
    local ok, err = pcall(keys.attach, vim.api.nvim_get_current_tabpage(), shown_buf(), "pane")
    eq(false, ok)
    truthy(tostring(err):find("pane", 1, true), tostring(err))
  end)

  it("attaching a buffer again rebinds it for its new kind", function()
    local keys, _, record = port()
    register_all(record)
    local tab = vim.api.nvim_get_current_tabpage()
    local buf = shown_buf()
    keys.attach(tab, buf, "panel")
    keys.attach(tab, buf, "object")
    eq({}, mapped(buf, PANEL_ONLY))
    eq(TAB_WIDE, mapped(buf, TAB_WIDE))
  end)
end)

describe("register", function()
  it("maps a handler registered after attach in every buffer already attached where it acts", function()
    local keys, calls, record = port()
    local tab = vim.api.nvim_get_current_tabpage()
    local panel = shown_buf()
    keys.attach(tab, panel, "panel")
    local file = shown_buf()
    keys.attach(tab, file, "worktree")
    eq(nil, lookout_map(file, "]t"))
    record("next_thread")
    record("submit")
    truthy(lookout_map(panel, "]t") ~= nil and lookout_map(file, "]t") ~= nil, "]t in both")
    truthy(lookout_map(panel, "s") ~= nil, "s in the panel")
    eq(nil, lookout_map(file, "s"), "s not in the file")
    vim.api.nvim_win_set_buf(0, file)
    press("]t")
    eq("next_thread", calls[1].id)
  end)

  it("raises on an action id outside the registry", function()
    local keys = port()
    local ok, err = pcall(keys.register, "jump", function() end)
    eq(false, ok)
    truthy(tostring(err):find("jump", 1, true), tostring(err))
  end)

  it("raises on a second handler for one action, help included (the port's own)", function()
    local keys, _, record = port()
    record("open")
    local ok, err = pcall(keys.register, "open", function() end)
    eq(false, ok)
    truthy(tostring(err):find("open", 1, true), tostring(err))
    eq(false, (pcall(keys.register, "help", function() end)))
  end)
end)

describe("a key press", function()
  it("runs the action's handler with the tab, buffer kind, cursor line and the panel line's action", function()
    local tab = vim.api.nvim_get_current_tabpage()
    local action = { kind = "file", path = "src/auth.lua" }
    local keys, calls, record = port({ actions = { [3] = action } })
    record("open")
    record("next_hunk")
    local panel = shown_buf()
    keys.attach(tab, panel, "panel")
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<CR>")
    eq({ { id = "open", ctx = { tab = tab, buf_kind = "panel", line = 3, action = action } } }, calls)

    local object = shown_buf()
    keys.attach(tab, object, "object")
    vim.api.nvim_win_set_cursor(0, { 7, 0 })
    press("]c")
    eq({ id = "next_hunk", ctx = { tab = tab, buf_kind = "object", line = 7 } }, calls[2], "no panel action outside the panel")
  end)

  it("in a worktree buffer runs <leader>rc's handler while c changes text", function()
    local keys, calls, record = port()
    record("comment")
    local buf = shown_buf()
    keys.attach(vim.api.nvim_get_current_tabpage(), buf, "worktree")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    press("cwfoo<Esc>")
    eq("foo 2", vim.api.nvim_buf_get_lines(buf, 1, 2, false)[1], "cw changes a word")
    press("<leader>rc")
    eq("comment", calls[1].id)
    eq("worktree", calls[1].ctx.buf_kind)
  end)

  it("in a buffer two review tabs share runs for the tab it is pressed in", function()
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local second = vim.api.nvim_get_current_tabpage()
    local keys, calls, record = port({ kinds = { [first] = "open_pr", [second] = "branch" } })
    record("next_file")
    local buf = shown_buf()
    keys.attach(first, buf, "worktree")
    keys.attach(second, buf, "worktree")
    press("]f")
    eq(second, calls[1].ctx.tab)
    vim.api.nvim_set_current_tabpage(first)
    vim.api.nvim_win_set_buf(0, buf)
    press("]f")
    eq(first, calls[2].ctx.tab)
  end)
end)

describe("detach", function()
  it("removes the port's maps from a buffer the review no longer shows; other buffers keep theirs", function()
    local keys, _, record = port()
    register_all(record)
    local tab = vim.api.nvim_get_current_tabpage()
    local file = shown_buf()
    keys.attach(tab, file, "worktree")
    local object = shown_buf()
    keys.attach(tab, object, "object")
    keys.detach(tab, file)
    eq({}, mapped(file, vim.list_extend(vim.list_extend({}, TAB_WIDE), WORKTREE_LHS)))
    eq(TAB_WIDE, mapped(object, TAB_WIDE))
    keys.detach(tab, file) -- again: nothing to do
  end)

  it("leaves a map the user set over one of lookout's lhs", function()
    local keys, _, record = port()
    record("next_hunk")
    local tab = vim.api.nvim_get_current_tabpage()
    local buf = shown_buf()
    keys.attach(tab, buf, "worktree")
    vim.keymap.set("n", "]c", "<Nop>", { buffer = buf, desc = "mine" })
    keys.detach(tab, buf)
    eq("mine", vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("]c", "n", false, true).desc
    end))
  end)

  it("never replaces a map the user set over one of lookout's lhs: a later register or re-attach leaves it", function()
    local keys, calls, record = port()
    record("next_hunk")
    local tab = vim.api.nvim_get_current_tabpage()
    local buf = shown_buf()
    keys.attach(tab, buf, "worktree")
    local mine = function() end
    vim.keymap.set("n", "]c", mine, { buffer = buf, desc = "mine" })
    local function user_holds()
      return vim.api.nvim_buf_call(buf, function()
        return vim.fn.maparg("]c", "n", false, true).callback == mine
      end)
    end
    record("next_file") -- a register maps every attached buffer again
    truthy(user_holds(), "a register left the user's ]c")
    truthy(lookout_map(buf, "]f") ~= nil, "and mapped the new key")
    keys.attach(tab, buf, "worktree") -- so does a re-attach, twice
    keys.attach(tab, buf, "object")
    truthy(user_holds(), "re-attaching left the user's ]c")
    press("]c")
    eq({}, calls, "]c runs the user's map, not lookout's")
    keys.detach(tab, buf)
    truthy(user_holds(), "detach left it too")
  end)

  it("binds an lhs again once the user removed the map they set over it", function()
    local keys, calls, record = port()
    record("next_hunk")
    local tab = vim.api.nvim_get_current_tabpage()
    local buf = shown_buf()
    keys.attach(tab, buf, "worktree")
    vim.keymap.set("n", "]c", "<Nop>", { buffer = buf, desc = "mine" })
    record("next_file")
    eq(nil, lookout_map(buf, "]c"), "the user's for now")
    vim.keymap.del("n", "]c", { buffer = buf })
    record("next_thread")
    truthy(lookout_map(buf, "]c") ~= nil, "lookout's again")
    press("]c")
    eq("next_hunk", calls[1].id)
  end)

  it("keeps the maps while another review tab still shows the buffer", function()
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local second = vim.api.nvim_get_current_tabpage()
    local keys, calls, record = port({ kinds = { [first] = "open_pr", [second] = "branch" } })
    record("next_file")
    local buf = shown_buf()
    keys.attach(first, buf, "worktree")
    keys.attach(second, buf, "worktree")
    keys.detach(second, buf)
    truthy(lookout_map(buf, "]f") ~= nil, "still mapped for the first tab")
    press("]f")
    eq(first, calls[1].ctx.tab)
    keys.detach(first, buf)
    eq(nil, lookout_map(buf, "]f"))
  end)

  it("happens when the review tab closes: a worktree file's maps do not outlive the tab", function()
    vim.cmd("tabnew")
    local tab = vim.api.nvim_get_current_tabpage()
    local keys, _, record = port({ kinds = { [tab] = "open_pr" } })
    register_all(record)
    local file = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(file, 0, -1, false, { "a", "b" })
    vim.api.nvim_win_set_buf(0, file)
    keys.attach(tab, file, "worktree")
    truthy(lookout_map(file, "]c") ~= nil)
    vim.cmd("tabclose")
    truthy(vim.api.nvim_buf_is_valid(file), "the real file lives on")
    eq({}, mapped(file, vim.list_extend(vim.list_extend({}, TAB_WIDE), WORKTREE_LHS)))
  end)

  it("on closing one of two review tabs that share a buffer keeps the other tab's maps", function()
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local second = vim.api.nvim_get_current_tabpage()
    local keys, calls, record = port({ kinds = { [first] = "open_pr", [second] = "branch" } })
    record("next_file")
    record("comment")
    local file = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(file, 0, -1, false, { "a", "b" })
    vim.api.nvim_win_set_buf(0, file)
    keys.attach(first, file, "worktree")
    keys.attach(second, file, "worktree")
    vim.cmd("tabclose")
    eq(first, vim.api.nvim_get_current_tabpage())
    vim.api.nvim_win_set_buf(0, file)
    eq({ "]f", "<leader>rc" }, mapped(file, { "]f", "<leader>rc" }), "still mapped for the first tab")
    press("]f")
    eq(first, calls[1].ctx.tab, "a press runs for the tab left open")
    keys.detach(first, file)
    eq({}, mapped(file, { "]f", "<leader>rc" }), "the first tab's claim was the last")
  end)

  it("re-attaching a buffer after its last claim was detached maps it again", function()
    local keys, calls, record = port()
    record("next_hunk")
    local tab = vim.api.nvim_get_current_tabpage()
    local buf = shown_buf()
    keys.attach(tab, buf, "worktree")
    keys.detach(tab, buf)
    eq(nil, lookout_map(buf, "]c"))
    keys.attach(tab, buf, "object")
    truthy(lookout_map(buf, "]c") ~= nil, "mapped again")
    press("]c")
    eq({ { id = "next_hunk", ctx = { tab = tab, buf_kind = "object", line = 1 } } }, calls)
    record("open")
    eq(nil, lookout_map(buf, "<CR>"), "<CR> is the panel's alone")
    record("next_thread")
    truthy(lookout_map(buf, "]t") ~= nil, "a later register maps the re-attached buffer")
    keys.detach(tab, buf)
    eq({}, mapped(buf, { "]c", "]t" }), "and detach removes them again")
  end)

  it("a register after the last claim was detached leaves the buffer unmapped", function()
    local keys, _, record = port()
    record("next_hunk")
    local tab = vim.api.nvim_get_current_tabpage()
    local gone = shown_buf()
    keys.attach(tab, gone, "worktree")
    local live = shown_buf()
    keys.attach(tab, live, "worktree")
    keys.detach(tab, gone)
    record("next_thread")
    record("comment")
    eq({}, mapped(gone, { "]c", "]t", "<leader>rc" }), "the detached buffer stays unmapped")
    eq({ "]c", "]t", "<leader>rc" }, mapped(live, { "]c", "]t", "<leader>rc" }), "the attached one maps all three")
  end)

  it("forgets a wiped buffer: later registrations still map the live ones", function()
    local keys, _, record = port()
    local tab = vim.api.nvim_get_current_tabpage()
    local gone = shown_buf()
    keys.attach(tab, gone, "panel")
    local live = shown_buf()
    keys.attach(tab, live, "panel")
    vim.api.nvim_buf_delete(gone, { force = true })
    record("open")
    truthy(lookout_map(live, "<CR>") ~= nil)
    keys.detach(tab, gone)
  end)
end)

describe("help", function()
  it("lists the registered keys that apply to the tab's target in a safe float, as core/review_keys words them", tidy(function()
    local tab = vim.api.nvim_get_current_tabpage()
    local cfg = config({ keys = { next_hunk = "]h" } })
    local keys, _, record = port({ cfg = cfg })
    record("next_hunk")
    record("submit")
    record("copy_notes")
    local core = require("lookout.core.review_keys")
    local want = core.help_lines(core.resolve(core.SPECS, cfg.keys), { next_hunk = true, submit = true, help = true }, "open_pr")
    keys.help(tab)
    local fs = floats()
    eq(1, #fs)
    eq(want, fs[1].lines)
    truthy(vim.iter(fs[1].lines):any(function(l)
      return l:find("^%]h%s")
    end), "]h listed")
    eq(true, vim.b[fs[1].buf].lookout_safe)
  end))

  it("opens from g? in the panel", tidy(function()
    local keys = port()
    local buf = shown_buf()
    keys.attach(vim.api.nvim_get_current_tabpage(), buf, "panel")
    press("g?")
    local fs = floats()
    eq(1, #fs)
    truthy(fs[1].lines[1]:find("^g%?%s+list the review keys"), fs[1].lines[1])
  end))

  it("for a tab that reviews nothing opens no float and says so at WARN", tidy(function()
    local keys, _, _, _, notices = port({ kinds = {} })
    keys.help(vim.api.nvim_get_current_tabpage())
    eq({}, floats())
    eq(1, #notices)
    eq(vim.log.levels.WARN, notices[1].level)
    truthy(notices[1].msg:find("no review", 1, true), notices[1].msg)
  end))

  it("from g? in a tab whose review has gone says so at WARN instead of opening", tidy(function()
    local tab = vim.api.nvim_get_current_tabpage()
    local keys, _, _, kinds, notices = port()
    local buf = shown_buf()
    keys.attach(tab, buf, "panel")
    kinds[tab] = nil
    press("g?")
    eq({}, floats())
    eq({ vim.log.levels.WARN }, vim.tbl_map(function(n)
      return n.level
    end, notices))
  end))
end)
