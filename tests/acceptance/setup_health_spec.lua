-- CT-11: Setup, health and quiet degradation (AS-017, AS-077, AS-078, FR-073, FR-075, FR-106, FR-155).
-- Production path only (AD-15): each testcase requires lookout first (a missing module fails that
-- testcase, never the file), builds a fresh copy of a world, calls the real `setup`, acts through
-- Neovim's own dispatchers (`nvim_exec_autocmds`, `nvim_cmd`, `nvim_feedkeys` in mode "mx") and runs the
-- event loop with `vim.wait`. Real git runs behind the shim, GitHub is the stand-in gh
-- (tests/support/bin/gh), vim.notify is the world's stand-in. No lookout port is faked.
--
-- Worlds: the CT-2 overlay world (tests/acceptance/support/overlay_world.lua: origin
-- git@github.com:lookout/overlay.git, PRs #142, #151, #170 ...) for the overlay, its keys, the peek, the
-- log view and most of the report; the CT-5 review world (tests/acceptance/support/review_world.lua:
-- lookout/demo, PR #142) for the review tab, its views and lookout's private checkouts.
--
-- The surface this contract freezes, beyond the plan's interfaces:
--   * The report is the buffer `:checkhealth lookout` (nvim_cmd) opens, read once its filetype is
--     `checkhealth`. Its entries are vim.health's: `ok`, `warn`, `error` (each optionally with ADVICE
--     lines) and `info`. Every needle below is matched as plain text, ignoring case.
--       - GitHub CLI: an OK entry naming gh's version, read with `gh --version` or `gh version` (the
--         stand-in answers both with 2.63.0). Without gh on PATH: an ERROR entry naming gh whose advice
--         names https://cli.github.com.
--       - Authentication: an OK entry naming the account (`gh auth status`: octocat). Not logged in: an
--         ERROR entry whose advice names `gh auth login`.
--       - Repository: an OK entry naming the owner/name in use (FR-076, the `repos` override included).
--         Without a GitHub remote: an ERROR entry naming "GitHub remote" whose advice names `git remote`.
--       - Neovim: an OK entry naming the running version (major.minor.patch).
--       - git: an entry naming the version `git --version` reports: OK at 2.40 or later, WARNING below.
--         The threshold cases fake the version: LOOKOUT_REAL_GIT (the git the shim runs) points at a
--         wrapper answering `git --version` / `git version` with 2.39.5 or 2.40.0 and running the real
--         git for everything else.
--       - LuaJIT ffi: an OK entry naming `ffi` when `require("ffi")` loads. When it fails (the spec
--         stubs package.preload.ffi before lookout loads, restored after): a WARNING or ERROR entry
--         naming `ffi`, and no OK entry naming it.
--       - Integrations: one entry each whose text starts `relay.nvim: active` / `vim-fugitive: active`
--         (OK) when the plugin is loaded, and `relay.nvim: not active` / `vim-fugitive: not active` (OK or
--         info) when it is not.
--       - Hidden PRs (FR-010): an entry, never an ERROR, holding `showing <shown> of <total> open PRs`
--         exactly when max_prs hides open PRs.
--       - Kept private checkouts (FR-106): one WARNING entry per checkout kept because it has uncommitted
--         changes, naming its directory (the basename `git worktree list` shows suffices). A checkout
--         of a PR that is still open, clean or with uncommitted changes, gets none.
--       - A correct setup reports no ERROR and no WARNING entry.
--   * Keys (FR-075): every map lookout makes has a desc starting with "lookout" (world.restart relies on
--     it too); a key is "mapped" when maparg finds a lookout map for it in the buffer (buffer-local or
--     global) in normal, insert or visual mode. Configuration, each key a lhs or `false`:
--       - overlay: keys.next_pr "]p", prev_pr "[p", peek "<leader>rp", picker "<leader>rP",
--         toggle_virt_text "<leader>rv", blame_pr "<leader>rb";
--       - review tab: keys.<ReviewActionId> (REVIEW_DEFAULTS below); in checked-out files
--         keys.worktree.{comment, suggest, file_comment, toggle_layout};
--       - views: keys.views.{peek, thread, composer, submit, help, log}.<key> (VIEW_DEFAULTS below).
--   * Views are the lookout-safe buffers (b:lookout_safe) a view shows in new windows of the current tab:
--     the peek float (`<leader>rp` on a marked line), the thread view (`<CR>` on the panel's thread line;
--     its reply area is an `acwrite` buffer), the composer (`c` in a file), the submit view (`s` in the
--     panel), the g? help and the log (`:Lookout log`). A view's keys act from the window lookout puts
--     the cursor in.
--   * Private checkouts are `git worktree list` entries under <git common dir>/lookout/worktrees/; the
--     User event LookoutRefreshed follows every refresh outcome (types/overlay.lua).

local world = require("support.world")
local gh = require("support.gh")
local ow = require("acceptance.support.overlay_world")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local HEALTH_WAIT_MS = 3 * WAIT -- the report runs gh and git processes
local QUIET_MS = 500 -- a quiet outcome has nothing to wait for: the time it gets to break silence
local SETTLE_MS = 300 -- after an outcome: long enough for a further change to show up
local REVIEW_HEAD = rw.lines("head", "src/auth.lua")
local OVERLAY_MARKS_142 = { [40] = { "exact:open" }, [41] = { "exact:open" } }
local OVERLAY_MARKS_142_151 = { [40] = { "exact:open" }, [41] = { "exact:open" }, [50] = { "exact:open" } }

local GH_VERSION = { stdout = "gh version 2.63.0 (2024-11-27)\nhttps://github.com/cli/cli/releases/tag/v2.63.0\n", repeats = true }
local GH_VERSION_TEXT = "2.63.0"
local GH_LOGGED_OUT = {
  stderr = "You are not logged into any GitHub hosts. To log in, run: gh auth login\n",
  exit = 1,
  repeats = true,
}

local OVERLAY_DEFAULTS = {
  next_pr = "]p",
  prev_pr = "[p",
  peek = "<leader>rp",
  picker = "<leader>rP",
  toggle_virt_text = "<leader>rv",
  blame_pr = "<leader>rb",
}
local OVERLAY_REMAP = {
  next_pr = "<leader>xn",
  prev_pr = "<leader>xN",
  peek = "<leader>xp",
  picker = "<leader>xP",
  toggle_virt_text = "<leader>xv",
  blame_pr = "<leader>xb",
}

---Every lookout.ReviewActionId and its default lhs (AD-17).
local REVIEW_DEFAULTS = {
  next_hunk = "]c",
  prev_hunk = "[c",
  next_file = "]f",
  prev_file = "[f",
  next_unviewed = "]u",
  next_thread = "]t",
  prev_thread = "[t",
  thread_peek = "K",
  goto_worktree = "gF",
  toggle_layout = "t",
  browse = "gx",
  help = "g?",
  submit = "s",
  refresh = "R",
  interdiff = "i",
  caught_up = "D",
  expand_diff = "=",
  toggle_viewed = "<Space>",
  open = "<CR>",
  widen = "<BS>",
  close = "q",
  comment = "c",
  suggest = "S",
  file_comment = "C",
  copy_notes = "y",
}
local REVIEW_REMAP = {
  next_hunk = "<leader>kj",
  prev_hunk = "<leader>kk",
  next_file = "<leader>kf",
  prev_file = "<leader>kF",
  next_unviewed = "<leader>ku",
  next_thread = "<leader>kt",
  prev_thread = "<leader>kT",
  thread_peek = "<leader>kK",
  goto_worktree = "<leader>kg",
  toggle_layout = "<leader>kl",
  browse = "<leader>kx",
  help = "<leader>kh",
  submit = "<leader>ks",
  refresh = "<leader>kR",
  interdiff = "<leader>ki",
  caught_up = "<leader>kD",
  expand_diff = "<leader>ke",
  toggle_viewed = "<leader>kv",
  open = "<leader>ko",
  widen = "<leader>kb",
  close = "<leader>kq",
  comment = "<leader>kc",
  suggest = "<leader>kS",
  file_comment = "<leader>kC",
  copy_notes = "<leader>ky",
}
-- What a PR review binds in each buffer kind (FR-037, as review_keys_spec.lua fixes it).
local PANEL_ONLY = { "open", "widen", "expand_diff", "toggle_viewed", "interdiff", "submit", "refresh", "help", "close" }
local TAB_WIDE = {
  "next_hunk", "prev_hunk", "next_file", "prev_file", "next_unviewed", "next_thread", "prev_thread",
  "thread_peek", "goto_worktree", "browse", "toggle_layout", "comment", "suggest", "file_comment",
}

local WORKTREE_DEFAULTS = { comment = "<leader>rc", suggest = "<leader>rS", file_comment = "<leader>rC", toggle_layout = "<leader>rt" }
local WORKTREE_REMAP = { comment = "<leader>wc", suggest = "<leader>wS", file_comment = "<leader>wC", toggle_layout = "<leader>wt" }

local VIEW_DEFAULTS = {
  peek = { next = "<Tab>", prev = "<S-Tab>", yank = "y", open = "o", close = "q", close_alt = "<Esc>" },
  thread = { send = "<C-s>", toggle_resolved = "<C-r>", close = "q" },
  composer = { save = "<C-s>" },
  submit = { next_event = "<Tab>", confirm = "<C-s>", cancel = "q" },
  help = { close = "q" },
  log = { close = "q" },
}
local VIEW_REMAP = {
  peek = { next = "<leader>vn", prev = "<leader>vp", yank = "<leader>vy", open = "<leader>vo", close = "<leader>vq", close_alt = "<leader>ve" },
  thread = { send = "<leader>vs", toggle_resolved = "<leader>vr", close = "<leader>vq" },
  composer = { save = "<leader>vs" },
  submit = { next_event = "<leader>vn", confirm = "<leader>vc", cancel = "<leader>vq" },
  help = { close = "<leader>vq" },
  log = { close = "<leader>vq" },
}

---Every key of `t` set to false (a whole key table disabled).
local function all_false(t)
  local out = {}
  for k in pairs(t) do
    out[k] = false
  end
  return out
end

local function sorted_keys(t)
  local ks = vim.tbl_keys(t)
  table.sort(ks)
  return ks
end

-- Per-testcase cleanup ----------------------------------------------------------------------------------------

local START_DIR = vim.fn.getcwd()
local pending = {} ---@type fun()[]

local function on_cleanup(fn)
  pending[#pending + 1] = fn
end

if _G.after_each_check then
  _G.after_each_check(function()
    local fns = pending
    pending = {}
    -- Every cleanup runs, a failing one included, then every failure is raised naming this testcase.
    local errors = {}
    for i = #fns, 1, -1 do
      local ok, e = pcall(fns[i])
      if not ok then
        errors[#errors + 1] = tostring(e)
      end
    end
    local ok, e = pcall(vim.api.nvim_set_current_dir, START_DIR)
    if not ok then
      errors[#errors + 1] = ("restoring the working directory %s: %s"):format(START_DIR, tostring(e))
    end
    if #errors > 0 then
      error(("%d testcase cleanup(s) failed:\n%s"):format(#errors, table.concat(errors, "\n")), 0)
    end
  end)
end

---Sets an environment variable for this testcase only.
local function set_env(name, value)
  local old = vim.env[name]
  vim.env[name] = value
  on_cleanup(function()
    vim.env[name] = old
  end)
end

---PATH without gh for this testcase: only the git shim and bash (the shim's interpreter).
local function remove_gh()
  local bin = world.tmpdir("ct11-no-gh")
  assert(vim.uv.fs_symlink(world.BIN .. "/git", bin .. "/git"))
  assert(vim.uv.fs_symlink(vim.fn.exepath("bash"), bin .. "/bash"))
  set_env("PATH", bin)
  eq("", vim.fn.exepath("gh"), "gh on the test PATH")
end

-- `git --version` / `git version` (after any global options) answer the faked version; all else runs `real`.
local GIT_VERSION_WRAPPER = [[#!/usr/bin/env bash
skip=0
for a in "$@"; do
  if [ "$skip" = 1 ]; then skip=0; continue; fi
  case "$a" in
    --version) printf 'git version %%s\n' %s; exit 0 ;;
    -C | -c | --git-dir | --work-tree | --namespace | --config-env) skip=1 ;;
    -*) ;;
    version) printf 'git version %%s\n' %s; exit 0 ;;
    *) break ;;
  esac
done
exec %s "$@"
]]

---git reports `version` for this testcase: the shim runs a wrapper (LOOKOUT_REAL_GIT) that answers the
---version query and runs the real git for every other call.
---@param version string e.g. "2.39.5"
local function fake_git_version(version)
  local path = world.tmpdir("ct11-git-" .. version) .. "/git"
  local v = vim.fn.shellescape(version)
  local script = GIT_VERSION_WRAPPER:format(v, v, vim.fn.shellescape(vim.env.LOOKOUT_REAL_GIT))
  assert(vim.fn.writefile(vim.split(script, "\n", { plain = true }), path) == 0, "writing " .. path)
  assert(vim.uv.fs_chmod(path, tonumber("755", 8)))
  set_env("LOOKOUT_REAL_GIT", path)
  local r = vim.system({ "git", "--version" }, { text = true }):wait()
  eq("git version " .. version .. "\n", r.stdout, "git --version through the shim")
end

---`require("ffi")` fails for this testcase, as in a Neovim without LuaJIT ffi; call it before lookout loads.
local function remove_ffi()
  local loaded, preload = package.loaded.ffi, package.preload.ffi
  on_cleanup(function()
    package.loaded.ffi = loaded
    package.preload.ffi = preload
  end)
  package.loaded.ffi = nil
  package.preload.ffi = function()
    error("module 'ffi' not found (CT-11 stub: a Neovim without LuaJIT ffi)", 0)
  end
  eq(false, (pcall(require, "ffi")), "require('ffi') fails for this testcase")
end

-- Dispatching and waiting -------------------------------------------------------------------------------------

---@param event string
---@param bufnr integer?
local function autocmd(event, bufnr)
  vim.api.nvim_exec_autocmds(event, bufnr and { buffer = bufnr, modeline = false } or { modeline = false })
end

---Keys as typed, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---`:Review <args>` through Neovim's command dispatcher.
local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Runs the event loop until `pred` answers a value other than nil/false (returned), or fails naming `what`.
local function wait_for(what, pred, ms, detail)
  local got
  local ok = vim.wait(ms or WAIT, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
  return got
end

---Runs the event loop for `ms` with nothing to wait for (an absence is checked after it).
local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

local function messages()
  return vim.tbl_map(function(n)
    return n.msg
  end, world.notifications())
end

---Counts User LookoutRefreshed from now on (a "Lookout…" group: world.restart removes it).
---@return { refreshed: integer }
local function record_refreshes()
  local seen = { refreshed = 0 }
  local group = vim.api.nvim_create_augroup("LookoutTestCt11Refreshes", { clear = true })
  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "LookoutRefreshed",
    callback = function()
      seen.refreshed = seen.refreshed + 1
    end,
  })
  return seen
end

---`:Review refresh`, then waits for its outcome (one more LookoutRefreshed).
local function refresh(seen)
  local before = seen.refreshed
  review("refresh")
  wait_for("the outcome of :Review refresh (User LookoutRefreshed)", function()
    return seen.refreshed > before
  end, WAIT * 2)
end

-- The health report ---------------------------------------------------------------------------------------------

---@class ct11.Entry
---@field level "ok"|"warn"|"error"|"info"
---@field text string
---@field advice string[]

local LEVELS = { { "OK", "ok" }, { "WARNING", "warn" }, { "ERROR", "error" } }

---vim.health's report lines as entries (both its plain "- OK" and its "- ✅ OK" spellings). Pure.
---@param lines string[]
---@return ct11.Entry[]
local function parse_report(lines)
  local entries, cur, in_advice = {}, nil, false
  for _, line in ipairs(lines) do
    local body = line:match("^%- (.*)$")
    if body then
      local level, text = "info", body
      for _, l in ipairs(LEVELS) do
        local t = body:match("^[^%w]*" .. l[1] .. " (.*)$") or (body:match("^[^%w]*" .. l[1] .. "$") and "")
        if t then
          level, text = l[2], t
          break
        end
      end
      cur = { level = level, text = text, advice = {} }
      entries[#entries + 1] = cur
      in_advice = false
    elseif cur and line:match("^  %- ADVICE:%s*$") then
      in_advice = true
    elseif cur and in_advice and line:match("^    %- ") then
      cur.advice[#cur.advice + 1] = line:match("^    %- (.*)$")
    elseif cur and in_advice and #cur.advice > 0 and line:match("^      %S") then
      cur.advice[#cur.advice] = cur.advice[#cur.advice] .. " " .. vim.trim(line)
    elseif cur and not in_advice and line:match("^  %S") then
      cur.text = cur.text .. " " .. vim.trim(line)
    else
      cur, in_advice = nil, false
    end
  end
  return entries
end

---Runs `:checkhealth lookout` through Neovim's command dispatcher; returns its report once complete.
---@return ct11.Entry[]
local function health_report()
  local before = {}
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    before[b] = true
  end
  vim.api.nvim_cmd({ cmd = "checkhealth", args = { "lookout" } }, {})
  local buf = wait_for("the :checkhealth lookout report", function()
    for _, b in ipairs(vim.api.nvim_list_bufs()) do
      if not before[b] and vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "checkhealth" then
        return b
      end
    end
    return nil
  end, HEALTH_WAIT_MS)
  return parse_report(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
end

local function has(s, needle)
  return s:lower():find(needle:lower(), 1, true) ~= nil
end

---The first entry at one of `levels` (nil: any) satisfying `pred`.
---@param report ct11.Entry[]
---@param levels string[]?
---@param pred fun(e: ct11.Entry): boolean
---@return ct11.Entry?
local function find_entry(report, levels, pred)
  for _, e in ipairs(report) do
    if (levels == nil or vim.tbl_contains(levels, e.level)) and pred(e) then
      return e
    end
  end
  return nil
end

local function mentions(needle)
  return function(e)
    return has(e.text, needle)
  end
end

local function advises(needle)
  return function(e)
    return vim.iter(e.advice):any(function(a)
      return has(a, needle)
    end)
  end
end

local function hidden_prs_line(e)
  return e.text:find("showing %d+ of %d+ open PRs") ~= nil
end

local function at_levels(report, levels)
  return vim.tbl_filter(function(e)
    return vim.tbl_contains(levels, e.level)
  end, report)
end

---Fails naming the report unless an entry at `levels` satisfies `pred`; returns it.
local function expect_entry(report, levels, pred, what)
  local e = find_entry(report, levels, pred)
  if e == nil then
    error(("the report has no %s entry for %s:\n%s"):format(table.concat(levels, "/"), what, vim.inspect(report)), 2)
  end
  return e
end

---The integration entry whose text starts with `name .. ":"`: "active" or "not active" (nil: none), and it.
local function integration(report, name)
  for _, e in ipairs(report) do
    local rest = e.text:match("^" .. vim.pesc(name) .. ":%s*(.*)$")
    if rest then
      if rest:find("^not active") then
        return "not active", e
      elseif rest:find("^active") then
        return "active", e
      end
    end
  end
  return nil, nil
end

local function version_text(v)
  return ("%d.%d.%d"):format(v.major, v.minor, v.patch)
end

---The real git's version (e.g. "2.47.1").
local function real_git_version()
  local r = vim.system({ vim.env.LOOKOUT_REAL_GIT, "--version" }, { text = true }):wait()
  return assert((r.stdout or ""):match("(%d+%.%d+%.%d+)"), "git --version: " .. vim.inspect(r))
end

-- Keys ------------------------------------------------------------------------------------------------------------

local MAP_MODES = { "n", "i", "x" }

---A lookout map (desc "lookout…") for `lhs` in the buffer, buffer-local or global, in normal, insert or
---visual mode; nil when there is none.
---@param buf integer
---@param lhs string
---@return table?
local function lookout_map(buf, lhs)
  return vim.api.nvim_buf_call(buf, function()
    for _, mode in ipairs(MAP_MODES) do
      local m = vim.fn.maparg(lhs, mode, false, true)
      if type(m) == "table" and type(m.desc) == "string" and m.desc:lower():find("^lookout") then
        return m
      end
    end
    return nil
  end)
end

local function mapped_in_any(bufs, lhs)
  return vim.iter(bufs):any(function(b)
    return vim.api.nvim_buf_is_valid(b) and lookout_map(b, lhs) ~= nil
  end)
end

---Every remapped key is mapped in one of `bufs`; no default key is mapped in any of them.
---@param what string
---@param bufs integer[]
---@param remapped table<string, string>?
---@param defaults table<string, string>
local function expect_keys(what, bufs, remapped, defaults)
  for _, id in ipairs(sorted_keys(remapped or {})) do
    truthy(mapped_in_any(bufs, remapped[id]), ("%s: %s is mapped under its new lhs %s"):format(what, id, remapped[id]))
  end
  for _, id in ipairs(sorted_keys(defaults)) do
    eq(false, mapped_in_any(bufs, defaults[id]), ("%s: %s's default lhs %s is unmapped"):format(what, id, defaults[id]))
  end
end

---The buffer-local lookout maps of a buffer, in normal and visual mode.
local function buffer_lookout_maps(buf)
  local out = {}
  for _, mode in ipairs({ "n", "x" }) do
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
      if type(m.desc) == "string" and m.desc:lower():find("^lookout") then
        out[#out + 1] = { mode = mode, lhs = m.lhs, lhsraw = m.lhsraw }
      end
    end
  end
  return out
end

-- Views --------------------------------------------------------------------------------------------------------

---Buffers shown in the current tab's windows → a window showing each.
local function shown()
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    out[vim.api.nvim_win_get_buf(win)] = win
  end
  return out
end

---Runs `open` and waits for a view: lookout-safe buffers shown in windows that did not show them before
---(and `ready(bufs)`, when given). Returns those buffers.
---@param what string
---@param open fun()
---@param ready (fun(bufs: integer[]): boolean)?
---@return integer[]
local function open_view(what, open, ready)
  local before = shown()
  open()
  return wait_for(what, function()
    local bufs = {}
    for buf in pairs(shown()) do
      if not before[buf] and rw.is_safe(buf) then
        bufs[#bufs + 1] = buf
      end
    end
    table.sort(bufs)
    if #bufs > 0 and (ready == nil or ready(bufs)) then
      return bufs
    end
    return nil
  end, WAIT * 2)
end

---Leaves the cursor where lookout put it when that is one of the view's windows; else enters the first.
local function focus_view(bufs)
  if vim.tbl_contains(bufs, vim.api.nvim_get_current_buf()) then
    return
  end
  local win = assert(shown()[bufs[1]], "the view is not shown")
  vim.api.nvim_set_current_win(win)
end

---Waits until no window of the current tab shows the view.
local function wait_closed(what, bufs)
  wait_for(what .. " to close", function()
    local now = shown()
    return not vim.iter(bufs):any(function(b)
      return now[b] ~= nil
    end)
  end)
end

---Closes the view's windows as :close does (for views whose keys are disabled).
local function close_windows(bufs)
  for buf, win in pairs(shown()) do
    if vim.tbl_contains(bufs, buf) and vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end
end

local function is_acwrite(buf)
  return vim.bo[buf].buftype == "acwrite"
end

-- The overlay world --------------------------------------------------------------------------------------------------

---Points the stand-in gh at the overlay world: the index lists `prs` (totalCount `total`), the viewer is
---octocat, `gh --version` and `gh version` answer 2.63.0, `auth status` its default (logged in as
---octocat); `overrides` replace answers by key.
local function serve_overlay(prs, total, overrides)
  return gh.scenario({
    responses = vim.tbl_extend("force", {
      [ow.OP.index] = { stdout = ow.index(prs, total), repeats = true },
      [ow.OP.viewer] = { stdout = { data = { viewer = { login = ow.VIEWER } } }, repeats = true },
      [""] = GH_VERSION, -- `gh --version`
      version = GH_VERSION,
    }, overrides or {}),
  })
end

---Opens a repository file in the current window without running autocmds: the specs dispatch them.
local function open(r, path)
  vim.cmd("noautocmd edit " .. vim.fn.fnameescape(r:path(path)))
  return vim.api.nvim_get_current_buf()
end

---@class ct11.OverlayCase
---@field lookout table
---@field repo lookout.test.Repo
---@field buf integer

---@class ct11.OverlayOpts
---@field prs integer[]?          the open PRs the index lists (default { 142 })
---@field total integer?          the index's totalCount (default #prs)
---@field responses table?        stand-in answers replaced by key
---@field config (table|fun(r: lookout.test.Repo): table)?  setup's options
---@field no_gh boolean?          PATH without gh
---@field before fun(r: lookout.test.Repo)?
---@field deps string[]?          optional plugins loaded before setup

---cwd = a fresh copy of the overlay world, src/auth.lua in the current window (no autocmd run yet), then
---the real setup.
---@param opts ct11.OverlayOpts?
---@return ct11.OverlayCase
local function overlay_case(opts)
  opts = opts or {}
  local lookout = require("lookout") -- first: fails fast, before any world is built
  local r = ow.repo()
  if opts.before then
    opts.before(r)
  end
  serve_overlay(opts.prs or { 142 }, opts.total, opts.responses)
  world.set_time(ow.T0)
  vim.api.nvim_set_current_dir(r.dir)
  if opts.no_gh then
    remove_gh()
  end
  if opts.deps then
    world.use_deps(opts.deps)
  end
  local buf = open(r, ow.AUTH)
  local config = type(opts.config) == "function" and opts.config(r) or opts.config or {}
  lookout.setup(config)
  return { lookout = lookout, repo = r, buf = buf }
end

---Waits until the buffer's overlay marks are exactly `marks`.
local function wait_marks(bufnr, marks)
  wait_for("marks " .. vim.inspect(marks), function()
    return vim.deep_equal(marks, ow.marks(bufnr))
  end, WAIT * 2, function()
    return ow.view(bufnr)
  end)
end

---The repository's only remote stops being GitHub's: origin points at the bare origin's path.
local function no_github_remote(r)
  r:git({ "remote", "set-url", "origin", r.origin })
end

local function cursor_line()
  return vim.api.nvim_win_get_cursor(0)[1]
end

---The PR number the peek float shows: the first "#n" of its title, else of its lines.
local function peeked_pr()
  local f = ow.floats()[1]
  if not f then
    return nil
  end
  local n = f.title:match("#(%d+)")
  for _, line in ipairs(f.lines) do
    n = n or line:match("#(%d+)")
  end
  return tonumber(n)
end

---Opens the peek on line 41 (#142 and #170 both change it) with the default peek key.
local function open_peek(c)
  wait_for("two PRs marked on line 41", function()
    return #(ow.marks(c.buf)[41] or {}) == 2
  end, WAIT * 2, function()
    return ow.view(c.buf)
  end)
  vim.api.nvim_win_set_cursor(0, { 41, 0 })
  return open_view("the peek float", function()
    press(OVERLAY_DEFAULTS.peek)
  end, function()
    return peeked_pr() ~= nil
  end)
end

---Opens the log view through `:Lookout log` (Neovim's command dispatcher).
local function open_log()
  return open_view("the log view", function()
    vim.api.nvim_cmd({ cmd = "Lookout", args = { "log" } }, {})
  end)
end

-- The review world ----------------------------------------------------------------------------------------------------

local function serve_review(w)
  return w:serve({ responses = { [""] = GH_VERSION, version = GH_VERSION } })
end

---@param opts { checkout: table?, threads: boolean?, setup: table? }?
---@return review_world.World
local function review_case(opts)
  opts = opts or {}
  local lookout = require("lookout") -- first: fails fast, before any world is built
  local w = rw.new()
  if opts.checkout then
    w:checkout(opts.checkout)
  end
  if opts.threads then
    w:with_threads()
  end
  serve_review(w)
  w:enter()
  lookout.setup(w:setup_opts(opts.setup))
  return w
end

local function panel_ready()
  if rw.panel() == nil then
    return false
  end
  local lines = rw.panel_lines()
  return lines[1] == "#142 Refactor auth" and rw.section(lines, "Files") ~= nil
end

local function open_review(...)
  review(...)
  wait_for("the review panel of #142", panel_ready, WAIT * 2)
end

---Opens a file into the pane with `open_lhs` on its panel line; waits until the pane shows it.
local function open_file(path, open_lhs, lines)
  rw.focus_file(path)
  press(open_lhs or REVIEW_DEFAULTS.open)
  wait_for("the pane to show " .. path, function()
    local _, buf = rw.pane()
    return buf ~= nil
      and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. path)
      and (lines == nil or vim.deep_equal(lines, rw.buf_lines(buf)))
  end, WAIT * 2)
  local win, buf = rw.pane()
  return assert(win), assert(buf)
end

---Closes the current review tab with `close_lhs` in its panel.
local function close_review(close_lhs)
  wait_for("the review panel", function()
    return rw.panel() ~= nil
  end)
  local tab = vim.api.nvim_get_current_tabpage()
  rw.focus(assert(rw.panel()), 1)
  press(close_lhs or REVIEW_DEFAULTS.close)
  wait_for("the review tab to close", function()
    return not vim.api.nvim_tabpage_is_valid(tab)
  end)
end

---lookout's private checkout of #142, or nil.
local function private_worktree(w)
  local root = w.git_dir .. "/lookout/worktrees/"
  for _, wt in ipairs(rw.worktrees(w.repo)) do
    if vim.startswith(wt.path, root) then
      return wt
    end
  end
  return nil
end

---Opens #142's review and reopens it on lookout's private checkout; returns that checkout.
local function open_private(w)
  open_review("142")
  review("worktree")
  return wait_for("the review reopened on a private checkout of #142", function()
    if rw.panel() == nil or not vim.endswith(rw.panel_lines()[2] or "", "checked out · private") then
      return nil
    end
    return private_worktree(w)
  end, WAIT * 2, function()
    return rw.worktrees(w.repo)
  end)
end

local function wait_removed(what, w, wt)
  wait_for(what, function()
    return private_worktree(w) == nil and vim.fn.isdirectory(wt.path) == 0
  end, WAIT * 2, function()
    return rw.worktrees(w.repo)
  end)
end

---Opens src/auth.lua of the review's checkout and writes an uncommitted line to it with :write.
local function write_uncommitted_change()
  local _, buf = open_file("src/auth.lua", nil, REVIEW_HEAD)
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "-- my unfinished fix" })
  vim.api.nvim_buf_call(buf, function()
    vim.api.nvim_cmd({ cmd = "write" }, {})
  end)
end

---#142 closes on GitHub: the index lists no open PR and its detail says CLOSED.
local function close_pr(w)
  local pr = w:pr()
  pr.state = "CLOSED"
  pr.closed_by = "alice"
  pr.updated_at = pr.updated_at + 60
  serve_review(w)
end

---Opens the thread view of #142's open thread from the panel (expanding Threads first when collapsed).
local function open_thread_view()
  if rw.find(rw.panel_lines(), "httpOnly") == nil then
    local row = assert(rw.section(rw.panel_lines(), "Threads"), "a Threads section")
    rw.focus(assert(rw.panel()), row)
    press(REVIEW_DEFAULTS.open)
    wait_for("the Threads section expanded", function()
      return rw.find(rw.panel_lines(), "httpOnly") ~= nil
    end)
  end
  return open_view("the thread view", function()
    rw.focus_panel("httpOnly")
    press(REVIEW_DEFAULTS.open)
  end, function(bufs)
    return vim.iter(bufs):any(is_acwrite)
  end)
end

local function open_help_view()
  return open_view("the g? help", function()
    rw.focus(assert(rw.panel()), 1)
    press(REVIEW_DEFAULTS.help)
  end)
end

local function open_submit_view()
  return open_view("the submit view", function()
    rw.focus(assert(rw.panel()), 1)
    press(REVIEW_DEFAULTS.submit)
  end, function()
    local f = rw.float_with("Comment")
    return f ~= nil and f.safe
  end)
end

local function open_composer()
  local win = open_file("src/auth.lua", nil, REVIEW_HEAD)
  return open_view("the composer", function()
    rw.focus(win, 45)
    press(REVIEW_DEFAULTS.comment)
  end, rw.in_float)
end

-- Quiet degradation (AS-017, FR-073) -----------------------------------------------------------------------------------

---BufEnter and FocusGained on the case's file, then on a second file of the repository, as a user
---opening files; returns the second buffer.
local function open_files_quietly(c)
  autocmd("BufEnter", c.buf)
  autocmd("FocusGained")
  settle(QUIET_MS)
  autocmd("BufLeave", c.buf)
  local other = open(c.repo, ow.OTHER)
  autocmd("BufEnter", other)
  autocmd("FocusGained")
  settle(QUIET_MS)
  return other
end

describe("quiet off-switch", function()
  it("AS-017: with gh missing, opening files switches the overlay off for the repository with no notification, and the health check explains that gh is missing", function()
    local c = overlay_case({ no_gh = true })
    local other = open_files_quietly(c)
    eq({}, messages(), "notifications")
    eq({}, ow.marks(c.buf), "marks in " .. ow.AUTH)
    eq({}, ow.marks(other), "marks in " .. ow.OTHER)
    eq("", c.lookout.overlay_status(), "the overlay status while off")

    local report = health_report()
    expect_entry(report, { "error" }, advises("cli.github.com"), "the missing GitHub CLI and where to get it")
    eq({}, messages(), "the health check notifies nothing either")
  end)

  it("AS-017: without a GitHub remote, opening files switches the overlay off for the repository with no notification and no GitHub query, and the health check explains that the repository has no GitHub remote", function()
    local c = overlay_case({ before = no_github_remote })
    local other = open_files_quietly(c)
    eq({}, messages(), "notifications")
    eq({}, ow.marks(c.buf), "marks in " .. ow.AUTH)
    eq({}, ow.marks(other), "marks in " .. ow.OTHER)
    eq(0, ow.index_queries(), "open-PR index queries")
    eq("", c.lookout.overlay_status(), "the overlay status while off")

    local report = health_report()
    expect_entry(report, { "error" }, mentions("GitHub remote"), "the missing GitHub remote")
  end)

  it("FR-073: the off-switch holds for that repository only: a second repository with a GitHub remote still gets its overlay", function()
    local c = overlay_case({ before = no_github_remote })
    autocmd("BufEnter", c.buf)
    autocmd("FocusGained")
    settle(QUIET_MS)
    eq({}, ow.marks(c.buf), "no marks without a GitHub remote")
    eq(0, ow.index_queries(), "no index query without a GitHub remote")

    local second = ow.repo()
    autocmd("BufLeave", c.buf)
    vim.api.nvim_set_current_dir(second.dir)
    local buf = open(second, ow.AUTH)
    autocmd("BufEnter", buf)
    wait_marks(buf, OVERLAY_MARKS_142)
    eq({ [40] = { "#142 alice · refactor auth" } }, ow.labels(buf), "the second repository's label")
    eq({}, ow.marks(c.buf), "still no marks in the first repository")
    eq({}, messages(), "notifications")
  end)
end)

-- The health report (AS-077, AS-078, FR-155) --------------------------------------------------------------------------

describe("health report", function()
  it("AS-077: with gh missing, :checkhealth lookout names the missing GitHub CLI with an error and advises where to install it", function()
    overlay_case({ no_gh = true })
    local report = health_report()
    local e = expect_entry(report, { "error" }, advises("https://cli.github.com"), "the missing GitHub CLI")
    truthy(has(e.text, "gh"), "the error names gh: " .. vim.inspect(e))
  end)

  it("AS-077: with gh not logged in, :checkhealth lookout names the authentication problem with an error and advises gh auth login", function()
    overlay_case({ responses = { ["auth status"] = GH_LOGGED_OUT } })
    local report = health_report()
    expect_entry(report, { "error" }, advises("gh auth login"), "gh not logged in")
    expect_entry(report, { "ok" }, mentions(GH_VERSION_TEXT), "the installed GitHub CLI")
    eq(nil, find_entry(report, { "ok" }, mentions("octocat")), "no OK entry claims a logged-in account")
  end)

  it("AS-077: without a GitHub remote, :checkhealth lookout names the missing GitHub remote with an error and advises git remote", function()
    overlay_case({ before = no_github_remote })
    local report = health_report()
    local e = expect_entry(report, { "error" }, mentions("GitHub remote"), "the missing GitHub remote")
    truthy(advises("git remote")(e), "the advice names git remote: " .. vim.inspect(e))
    expect_entry(report, { "ok" }, mentions(GH_VERSION_TEXT), "the installed GitHub CLI")
    expect_entry(report, { "ok" }, mentions("octocat"), "the logged-in account")
  end)

  it("AS-078: a correct setup reports OK for the GitHub CLI, its authentication, the GitHub remote and the Neovim version, the optional integrations as not active, and no error or warning", function()
    local c = overlay_case({ prs = { 142 } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local report = health_report()
    expect_entry(report, { "ok" }, mentions(GH_VERSION_TEXT), "the GitHub CLI and its version")
    expect_entry(report, { "ok" }, mentions("octocat"), "gh's authentication as octocat")
    expect_entry(report, { "ok" }, mentions("lookout/overlay"), "the GitHub repository in use")
    expect_entry(report, { "ok" }, mentions(version_text(vim.version())), "the Neovim version")
    for _, name in ipairs({ "relay.nvim", "vim-fugitive" }) do
      local state, e = integration(report, name)
      eq("not active", state, name .. "'s state: " .. vim.inspect(report))
      truthy(e.level == "ok" or e.level == "info", name .. " not active is no problem: " .. vim.inspect(e))
    end
    eq({}, at_levels(report, { "error", "warn" }), "no error or warning")
    eq(nil, find_entry(report, nil, hidden_prs_line), "no hidden-PR line when the limit hides none")
  end)

  it("AS-078: with relay.nvim and vim-fugitive loaded, the health check reports both integrations active", function()
    local c = overlay_case({ prs = { 142 }, deps = { "relay.nvim", "vim-fugitive" } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local report = health_report()
    for _, name in ipairs({ "relay.nvim", "vim-fugitive" }) do
      local state, e = integration(report, name)
      eq("active", state, name .. "'s state: " .. vim.inspect(report))
      eq("ok", e.level, name .. " active is OK")
    end
    eq({}, at_levels(report, { "error", "warn" }), "no error or warning")
  end)

  it("FR-155: the report names gh and its authentication, the repository in use, the Neovim and git versions, LuaJIT ffi, both integrations and how many open PRs max_prs hides", function()
    -- #160 is the oldest of the three; max_prs = 2 keeps #142 and #151 (overlay_spec's FR-010 case)
    local c = overlay_case({ prs = { 160, 142, 151 }, total = 3, config = { max_prs = 2 } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142_151)
    local report = health_report()
    expect_entry(report, { "ok" }, mentions(GH_VERSION_TEXT), "the GitHub CLI and its version")
    expect_entry(report, { "ok" }, mentions("octocat"), "gh's authentication as octocat")
    expect_entry(report, { "ok" }, mentions("lookout/overlay"), "the GitHub repository in use")
    expect_entry(report, { "ok" }, mentions(version_text(vim.version())), "the Neovim version")
    local git = real_git_version()
    local git_level = vim.version.cmp(vim.version.parse(git), { 2, 40, 0 }) >= 0 and "ok" or "warn"
    expect_entry(report, { git_level }, mentions(git), "git " .. git)
    truthy(pcall(require, "ffi"), "this Neovim has LuaJIT ffi")
    expect_entry(report, { "ok" }, mentions("ffi"), "LuaJIT ffi")
    eq("not active", (integration(report, "relay.nvim")), "relay.nvim's state")
    eq("not active", (integration(report, "vim-fugitive")), "vim-fugitive's state")
    expect_entry(report, { "ok", "info", "warn" }, mentions("showing 2 of 3 open PRs"), "the open PRs max_prs hides")
    eq({}, messages(), "the hidden PRs are never notified")
  end)

  it("FR-155: git 2.39.5, below 2.40, is reported with a warning naming its version, the report's only problem", function()
    fake_git_version("2.39.5")
    local c = overlay_case({ prs = { 142 } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local report = health_report()
    local e = expect_entry(report, { "warn" }, mentions("2.39.5"), "git 2.39.5 below 2.40")
    eq(nil, find_entry(report, { "ok", "info", "error" }, mentions("2.39.5")), "only the warning names git 2.39.5")
    eq({ e }, at_levels(report, { "error", "warn" }), "the old git is the only error or warning")
  end)

  it("FR-155: git 2.40.0, the threshold, is reported OK naming its version and the report has no error or warning", function()
    fake_git_version("2.40.0")
    local c = overlay_case({ prs = { 142 } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local report = health_report()
    expect_entry(report, { "ok" }, mentions("2.40.0"), "git 2.40.0 at the threshold")
    eq({}, at_levels(report, { "error", "warn" }), "no error or warning")
  end)

  it("FR-155: without LuaJIT ffi the report names ffi in a warning or error and no OK entry claims it", function()
    remove_ffi()
    overlay_case({ prs = { 142 } })
    local report = health_report()
    expect_entry(report, { "warn", "error" }, mentions("ffi"), "the missing LuaJIT ffi")
    eq(nil, find_entry(report, { "ok" }, mentions("ffi")), "no OK entry claims ffi")
    expect_entry(report, { "ok" }, mentions(GH_VERSION_TEXT), "the rest of the report still runs: the GitHub CLI")
  end)

  it("FR-155: the repository in use follows the repos override", function()
    overlay_case({
      before = function(r)
        -- a second GitHub remote; the stand-in ssh serves it from the same bare origin
        r:git({ "remote", "add", "upstream", "git@github.com:acme/upstream.git" })
      end,
      config = function(r)
        return { repos = { [assert(vim.uv.fs_realpath(r.dir))] = "upstream" } }
      end,
    })
    local report = health_report()
    expect_entry(report, { "ok" }, mentions("acme/upstream"), "the overridden GitHub repository")
    eq(nil, find_entry(report, { "ok" }, mentions("lookout/overlay")), "origin's repository is not the one in use")
  end)
end)

-- Private checkouts of closed PRs (FR-106) -----------------------------------------------------------------------------

describe("private checkouts of closed PRs", function()
  it("FR-106: a clean private checkout is kept while its PR is open and removed on the first refresh after the PR closes", function()
    local w = review_case()
    local seen = record_refreshes()
    local wt = open_private(w)
    close_review()
    refresh(seen)
    settle(SETTLE_MS)
    truthy(private_worktree(w) ~= nil, "kept while #142 is open")

    close_pr(w)
    refresh(seen)
    wait_removed("the clean private checkout of the closed PR removed", w, wt)
    eq({}, messages(), "removed without a notification")
  end)

  it("FR-106: a private checkout with uncommitted changes is kept when its PR closes and the health check lists it", function()
    local w = review_case()
    local seen = record_refreshes()
    local wt = open_private(w)
    write_uncommitted_change()
    close_review()

    close_pr(w)
    refresh(seen)
    settle(SETTLE_MS)
    truthy(private_worktree(w) ~= nil, "the dirty checkout is kept: " .. vim.inspect(rw.worktrees(w.repo)))
    local fd = assert(io.open(wt.path .. "/src/auth.lua", "rb"))
    local text = fd:read("*a")
    fd:close()
    truthy(text:find("-- my unfinished fix", 1, true) ~= nil, "the uncommitted change is still there")

    local report = health_report()
    expect_entry(report, { "warn" }, mentions(vim.fs.basename(wt.path)), "the kept checkout " .. wt.path)
  end)

  it("FR-106: a clean private checkout of a PR that is still open is kept and the health check warns about nothing", function()
    fake_git_version("2.40.0") -- the host's git adds no warning of its own
    local w = review_case()
    local seen = record_refreshes()
    local wt = open_private(w)
    close_review()
    refresh(seen)
    settle(SETTLE_MS)
    truthy(private_worktree(w) ~= nil, "kept while #142 is open")

    local report = health_report()
    eq({}, at_levels(report, { "warn" }), "no warning for the clean checkout " .. wt.path)
  end)

  it("FR-106: a private checkout with uncommitted changes whose PR is still open is kept and the health check warns about nothing", function()
    fake_git_version("2.40.0") -- the host's git adds no warning of its own
    local w = review_case()
    local seen = record_refreshes()
    local wt = open_private(w)
    write_uncommitted_change()
    close_review()
    refresh(seen)
    settle(SETTLE_MS)
    truthy(private_worktree(w) ~= nil, "kept while #142 is open")

    local report = health_report()
    eq({}, at_levels(report, { "warn" }), "no warning for the dirty checkout of an open PR " .. wt.path)
  end)

  it("FR-106: a clean private checkout open in a review tab survives the refresh with its buffers writable and is removed when the tab closes", function()
    local w = review_case()
    local seen = record_refreshes()
    local wt = open_private(w)
    local _, buf = open_file("src/auth.lua", nil, REVIEW_HEAD)

    close_pr(w)
    refresh(seen)
    settle(SETTLE_MS)
    truthy(private_worktree(w) ~= nil, "kept while its review tab is open")
    truthy(vim.api.nvim_buf_is_valid(buf), "the checkout's buffer is still loaded")
    eq(true, vim.bo[buf].modifiable, "the buffer stays modifiable")
    eq(false, vim.bo[buf].readonly, "the buffer stays writable")
    eq(1, vim.fn.filereadable(vim.api.nvim_buf_get_name(buf)), "the file is still on disk")

    close_review()
    wait_removed("the private checkout removed once its tab closed", w, wt)
  end)
end)

-- Keys (FR-075) ---------------------------------------------------------------------------------------------------------

describe("overlay keys", function()
  it("FR-075: every overlay key is remapped: the new lhs move between PRs, peek and toggle the labels, and every default is unmapped", function()
    local c = overlay_case({ prs = { 142, 151 }, config = { keys = OVERLAY_REMAP } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142_151)
    expect_keys("overlay", { c.buf }, OVERLAY_REMAP, OVERLAY_DEFAULTS)

    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    press(OVERLAY_REMAP.next_pr)
    eq(40, cursor_line(), "next_pr to #142's region")
    press(OVERLAY_REMAP.next_pr)
    eq(50, cursor_line(), "next_pr to #151's region")
    press(OVERLAY_REMAP.prev_pr)
    eq(40, cursor_line(), "prev_pr back to #142's region")

    press(OVERLAY_REMAP.toggle_virt_text)
    wait_for("the labels hidden", function()
      return vim.tbl_isempty(ow.labels(c.buf))
    end)
    eq(OVERLAY_MARKS_142_151, ow.marks(c.buf), "the marks stay")
    press(OVERLAY_REMAP.toggle_virt_text)
    wait_for("the labels back", function()
      return not vim.tbl_isempty(ow.labels(c.buf))
    end)

    vim.api.nvim_win_set_cursor(0, { 40, 0 })
    local bufs = open_view("the peek float", function()
      press(OVERLAY_REMAP.peek)
    end, function()
      return peeked_pr() ~= nil
    end)
    eq(142, peeked_pr(), "the peek shows #142")
    close_windows(bufs)
  end)

  it("FR-075: every overlay key set to false is unmapped while the overlay still draws", function()
    local c = overlay_case({ prs = { 142, 151 }, config = { keys = all_false(OVERLAY_DEFAULTS) } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142_151)
    expect_keys("overlay", { c.buf }, nil, OVERLAY_DEFAULTS)
  end)
end)

describe("review-tab keys", function()
  it("FR-075: every review-tab key is remapped: each action binds only under its new lhs in its buffer kinds, and the remapped open, next_hunk, help and close act", function()
    review_case({ setup = { keys = REVIEW_REMAP } })
    open_review("142")
    local _, panel_buf = rw.panel()
    panel_buf = assert(panel_buf)
    local win, buf = open_file("src/auth.lua", REVIEW_REMAP.open, REVIEW_HEAD)

    for _, id in ipairs(PANEL_ONLY) do
      truthy(lookout_map(panel_buf, REVIEW_REMAP[id]) ~= nil, ("%s mapped under %s in the panel"):format(id, REVIEW_REMAP[id]))
      eq(nil, lookout_map(buf, REVIEW_REMAP[id]), ("%s (%s) not mapped in the file"):format(id, REVIEW_REMAP[id]))
    end
    for _, id in ipairs(TAB_WIDE) do
      truthy(lookout_map(panel_buf, REVIEW_REMAP[id]) ~= nil, ("%s mapped under %s in the panel"):format(id, REVIEW_REMAP[id]))
      truthy(lookout_map(buf, REVIEW_REMAP[id]) ~= nil, ("%s mapped under %s in the file"):format(id, REVIEW_REMAP[id]))
    end
    expect_keys("review tab", { panel_buf, buf }, nil, REVIEW_DEFAULTS)
    -- Every buffer-local lookout map of the panel and the file sits under a remapped lhs (or an overlay key).
    local allowed_lhs = vim.list_extend(vim.tbl_values(REVIEW_REMAP), vim.tbl_values(OVERLAY_DEFAULTS))
    for _, b in ipairs({ panel_buf, buf }) do
      local allowed = {}
      vim.api.nvim_buf_call(b, function()
        for _, lhs in ipairs(allowed_lhs) do
          for _, mode in ipairs({ "n", "x" }) do
            local m = vim.fn.maparg(lhs, mode, false, true)
            if type(m) == "table" and m.lhsraw then
              allowed[m.lhsraw] = true
            end
          end
        end
      end)
      for _, m in ipairs(buffer_lookout_maps(b)) do
        truthy(allowed[m.lhsraw], ("buffer %d: lookout map %q (%s) is not under a remapped lhs"):format(b, m.lhs, m.mode))
      end
    end

    rw.focus(win, 10)
    press(REVIEW_REMAP.next_hunk)
    eq(32, cursor_line(), "next_hunk moves to the next hunk")

    local help = open_view("the help float", function()
      rw.focus(assert(rw.panel()), 1)
      press(REVIEW_REMAP.help)
    end)
    close_windows(help)
    close_review(REVIEW_REMAP.close)
  end)

  it("FR-075: every review-tab key set to false leaves the review panel without a lookout key", function()
    review_case({ setup = { keys = all_false(REVIEW_DEFAULTS) } })
    open_review("142")
    local _, panel_buf = rw.panel()
    panel_buf = assert(panel_buf)
    eq({}, buffer_lookout_maps(panel_buf), "the panel's lookout maps")
    expect_keys("review panel", { panel_buf }, nil, REVIEW_DEFAULTS)
  end)

  it("FR-075: keys.worktree remaps the checked-out file keys: the new lhs act, <leader>rc, <leader>rS, <leader>rC and <leader>rt are unmapped and c, S, C and t stay Vim's", function()
    review_case({ checkout = {}, setup = { keys = { worktree = WORKTREE_REMAP } } })
    open_review()
    local win, buf = open_file("src/auth.lua", nil, REVIEW_HEAD)
    expect_keys("checked-out file", { buf }, WORKTREE_REMAP, WORKTREE_DEFAULTS)
    for _, lhs in ipairs({ "c", "S", "C", "t" }) do
      eq(nil, lookout_map(buf, lhs), lhs .. " left to Vim")
    end

    rw.focus(win, 32)
    press(WORKTREE_REMAP.toggle_layout)
    wait_for("the side-by-side diff", function()
      return rw.split() ~= nil
    end)
    vim.api.nvim_set_current_win(assert(rw.split()).head)
    press(WORKTREE_REMAP.toggle_layout)
    wait_for("the inline pane", function()
      return rw.split() == nil and rw.pane() ~= nil
    end)
    rw.focus(assert(rw.pane()), 40)
    press(WORKTREE_REMAP.comment)
    wait_for("the composer", rw.in_float)
  end)

  it("FR-075: keys.worktree set to false unmaps the checked-out file keys and c keeps Vim's meaning", function()
    review_case({ checkout = {}, setup = { keys = { worktree = all_false(WORKTREE_DEFAULTS) } } })
    open_review()
    local win, buf = open_file("src/auth.lua", nil, REVIEW_HEAD)
    expect_keys("checked-out file", { buf }, nil, WORKTREE_DEFAULTS)
    for _, lhs in ipairs({ "c", "S", "C", "t" }) do
      eq(nil, lookout_map(buf, lhs), lhs .. " left to Vim")
    end
    rw.focus(win, 32)
    press("cwfoo<Esc>")
    eq("foo secure = true", vim.api.nvim_buf_get_lines(buf, 31, 32, false)[1], "cw changes a word")
    press("u")
  end)
end)

describe("view keys", function()
  it("FR-075: keys.views.peek remaps every peek key: the new lhs cycle, yank and close, and the defaults are unmapped", function()
    local c = overlay_case({ prs = { 142, 170 }, config = { keys = { views = { peek = VIEW_REMAP.peek } } } })
    autocmd("BufEnter", c.buf)
    local bufs = open_peek(c)
    expect_keys("peek", bufs, VIEW_REMAP.peek, VIEW_DEFAULTS.peek)

    focus_view(bufs)
    local first = peeked_pr()
    press(VIEW_REMAP.peek.next)
    wait_for("the next PR on the line", function()
      local now = peeked_pr()
      return now ~= nil and now ~= first
    end)
    press(VIEW_REMAP.peek.prev)
    wait_for("the first PR again", function()
      return peeked_pr() == first
    end)
    vim.fn.setreg('"', "")
    press(VIEW_REMAP.peek.yank)
    wait_for("the PR URL yanked", function()
      return vim.fn.getreg('"'):find("github.com/lookout/overlay/pull/" .. first, 1, true) ~= nil
    end)
    press(VIEW_REMAP.peek.close)
    wait_closed("the peek", bufs)

    bufs = open_peek(c)
    focus_view(bufs)
    press(VIEW_REMAP.peek.close_alt)
    wait_closed("the peek (close_alt)", bufs)
  end)

  it("FR-075: keys.views.peek set to false leaves the peek float without its keys", function()
    local c = overlay_case({ prs = { 142, 170 }, config = { keys = { views = { peek = all_false(VIEW_DEFAULTS.peek) } } } })
    autocmd("BufEnter", c.buf)
    local bufs = open_peek(c)
    expect_keys("peek", bufs, nil, VIEW_DEFAULTS.peek)
    close_windows(bufs)
  end)

  it("FR-075: keys.views.thread remaps the thread view's keys and the new close closes it", function()
    review_case({ threads = true, setup = { keys = { views = { thread = VIEW_REMAP.thread } } } })
    open_review("142")
    local bufs = open_thread_view()
    expect_keys("thread view", bufs, VIEW_REMAP.thread, VIEW_DEFAULTS.thread)
    focus_view(bufs)
    press("<Esc>" .. VIEW_REMAP.thread.close)
    wait_closed("the thread view", bufs)
  end)

  it("FR-075: keys.views.composer remaps save: the new lhs saves the draft and <C-s> is unmapped", function()
    review_case({ setup = { keys = { views = { composer = VIEW_REMAP.composer } } } })
    open_review("142")
    local bufs = open_composer()
    expect_keys("composer", bufs, VIEW_REMAP.composer, VIEW_DEFAULTS.composer)
    focus_view(bufs)
    press("<Esc>ggcGa draft at 45<Esc>" .. VIEW_REMAP.composer.save)
    wait_for("the draft saved", function()
      return rw.find(rw.panel_lines(), "^Pending  1 draft") ~= nil
    end)
  end)

  it("FR-075: keys.views.submit remaps the submit view's keys and the new cancel closes it without posting", function()
    review_case({ setup = { keys = { views = { submit = VIEW_REMAP.submit } } } })
    open_review("142")
    local bufs = open_submit_view()
    expect_keys("submit view", bufs, VIEW_REMAP.submit, VIEW_DEFAULTS.submit)
    focus_view(bufs)
    press("<Esc>" .. VIEW_REMAP.submit.cancel)
    wait_closed("the submit view", bufs)
    settle(SETTLE_MS)
    eq(0, gh.count("LookoutAddPullRequestReview"), "nothing posted")
  end)

  it("FR-075: keys.views.help remaps the help's close key", function()
    review_case({ setup = { keys = { views = { help = VIEW_REMAP.help } } } })
    open_review("142")
    local bufs = open_help_view()
    expect_keys("help", bufs, VIEW_REMAP.help, VIEW_DEFAULTS.help)
    focus_view(bufs)
    press(VIEW_REMAP.help.close)
    wait_closed("the help", bufs)
  end)

  it("FR-075: keys.views set to false leaves the thread view, submit view, help and composer without their keys", function()
    local views = {}
    for _, v in ipairs({ "thread", "composer", "submit", "help" }) do
      views[v] = all_false(VIEW_DEFAULTS[v])
    end
    review_case({ threads = true, setup = { keys = { views = views } } })
    open_review("142")
    for _, case in ipairs({
      { "thread", open_thread_view },
      { "submit", open_submit_view },
      { "help", open_help_view },
      { "composer", open_composer },
    }) do
      local name, open_fn = case[1], case[2]
      local bufs = open_fn()
      expect_keys(name, bufs, nil, VIEW_DEFAULTS[name])
      close_windows(bufs)
      wait_closed("the " .. name .. " view", bufs)
    end
  end)

  it("FR-075: keys.views.log remaps the log's close key", function()
    local c = overlay_case({ prs = { 142 }, config = { keys = { views = { log = VIEW_REMAP.log } } } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local bufs = open_log()
    expect_keys("log", bufs, VIEW_REMAP.log, VIEW_DEFAULTS.log)
    focus_view(bufs)
    press(VIEW_REMAP.log.close)
    wait_closed("the log", bufs)
  end)

  it("FR-075: keys.views.log set to false leaves the log without its close key", function()
    local c = overlay_case({ prs = { 142 }, config = { keys = { views = { log = all_false(VIEW_DEFAULTS.log) } } } })
    autocmd("BufEnter", c.buf)
    wait_marks(c.buf, OVERLAY_MARKS_142)
    local bufs = open_log()
    expect_keys("log", bufs, nil, VIEW_DEFAULTS.log)
    close_windows(bufs)
  end)
end)
