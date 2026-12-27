-- shell/fugitive: the optional vim-fugitive bridge (AD-11, FR-154) on real buffers. Object buffers are
-- fugitive's `fugitive://<common-dir>//<sha>/<path>`, loaded through safe_buf.load_named (modelines off
-- while they load) once Review's own read answered; a fugitiveblame buffer gets lookout's blame key,
-- which hands the commit core/history's parser reads off the cursor line to the caller, with the git dir
-- fugitive blamed in as it names it and as its real path (core/history.foreign_blame compares). The pinned
-- vim-fugitive comes from tests/deps; without it, fugitive's blame buffers are stood in for by a buffer
-- with filetype fugitiveblame. world's after-each cleanup unloads lookout, deletes its augroups and maps
-- and removes the deps, so each testcase requires the module afresh.

local world = require("support.world")
local repo = require("support.repo")

vim.o.modeline = true -- Neovim's default, so an applied modeline would show

---@return table
local function fugitive()
  return require("lookout.shell.fugitive")
end

local UNREADABLE = { kind = "local_failed", op = "blame", detail = "no commit here" }

---The parser core/history provides, as far as these tests need one: the commit a blame line starts with.
---@param line string
---@return lookout.Result
local function parse(line)
  local rev = line:match("^%^?(%x+)%s")
  if rev then
    return { ok = true, value = rev:find("^0+$") and { kind = "uncommitted" } or { kind = "commit", rev = rev } }
  end
  return { ok = false, error = UNREADABLE }
end

local press = require("support.driver").press

---lookout's normal-mode map of `lhs` in buffer `b`, or nil.
---@param b integer
---@param lhs string
---@return table?
local function our_map(b, lhs)
  return require("support.keymap").lookout_map(b, "n", lhs)
end

---A shown buffer with filetype fugitiveblame and these lines, the cursor on `row`.
---@param lines string[]
---@param row integer?
---@return integer bufnr
local function blame_buffer(lines, row)
  local b = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, true, lines)
  vim.api.nvim_win_set_buf(0, b)
  vim.bo[b].filetype = "fugitiveblame"
  vim.api.nvim_win_set_cursor(0, { row or 1, 0 })
  return b
end

---A hook capturing every pick.
---@param over table?
---@return table hook, table[] picks
local function capturing(over)
  local picks = {}
  local hook = vim.tbl_extend("force", {
    lhs = "<leader>rb",
    parse = parse,
    on_pick = function(p)
      picks[#picks + 1] = p
    end,
  }, over or {})
  return hook, picks
end

---A line of a fugitive blame buffer: commit edab417f's line 1, holding `a`.
local BLAME_LINE = "edab417f 1 (T 2026-12-13 11:16:18 +0100 1) a"

---Runs `fn` in a Neovim whose vim.fn.exists answers `answers[expr]` for each expression named there (any
---other as the real exists) and whose vim.fn holds `functions` (name → function). However `fn` ends, it
---puts exists, those functions and g:loaded_fugitive back as they were.
---@param answers table<string, integer>
---@param fn fun()
---@param functions table<string, function>?
local function with_exists(answers, fn, functions)
  local exists, loaded, saved = vim.fn.exists, vim.g.loaded_fugitive, {}
  vim.fn.exists = function(expr)
    local answer = answers[expr]
    if answer ~= nil then
      return answer
    end
    return exists(expr)
  end
  for name, f in pairs(functions or {}) do
    saved[name] = rawget(vim.fn, name)
    rawset(vim.fn, name, f)
  end
  require("support.patch").restoring(function()
    vim.fn.exists = exists
    vim.g.loaded_fugitive = loaded
    for name in pairs(functions or {}) do
      rawset(vim.fn, name, saved[name])
    end
  end, fn)
end

---A repository with src/auth.lua committed: the repo and the commit.
---@param content string?
---@return lookout.test.Repo, string
local function auth_repo(content)
  local r = repo.new()
  local sha = r:commit({ ["src/auth.lua"] = content or "local M = {}\nreturn M\n" }, "add auth")
  return r, sha
end

describe("fugitive.active", function()
  it("is false without fugitive, and with only a user's g:loaded_fugitive (fugitive's disable idiom)", function()
    -- an earlier spec in the same Neovim may have sourced real vim-fugitive, leaving *FugitiveFind
    -- defined after world removed the dep: stand in a Neovim where fugitive's functions do not exist
    with_exists({ ["*FugitiveFind"] = 0 }, function()
      vim.g.loaded_fugitive = nil
      eq(false, fugitive().active(), "no g:loaded_fugitive, no FugitiveFind")
      vim.g.loaded_fugitive = 1
      eq(false, fugitive().active(), "g:loaded_fugitive alone")
    end)
  end)

  it("is true once vim-fugitive is loaded", function()
    world.use_deps({ "vim-fugitive" })
    eq(true, fugitive().active())
  end)
end)

describe("fugitive.open_object", function()
  it("loads fugitive's buffer fugitive://<common-dir>//<sha>/<path> with the object's content, marked safe", function()
    local r, sha = auth_repo()
    world.use_deps({ "vim-fugitive" })
    local common = r.dir .. "/.git"
    local res = fugitive().open_object({ common_dir = common, sha = sha, path = "src/auth.lua" })
    truthy(res.ok, vim.inspect(res))
    local b = res.value
    eq(("fugitive://%s//%s/src/auth.lua"):format(common, sha), vim.api.nvim_buf_get_name(b))
    eq({ "local M = {}", "return M" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(true, vim.b[b].lookout_safe, "loaded through safe_buf.load_named")
    eq(false, vim.bo[b].modeline)
    eq(false, vim.bo[b].modifiable, "fugitive's objects are read-only")
  end)

  it("a common dir given with a trailing slash names the same buffer", function()
    local r, sha = auth_repo()
    world.use_deps({ "vim-fugitive" })
    local common = r.dir .. "/.git"
    local a = fugitive().open_object({ common_dir = common .. "/", sha = sha, path = "src/auth.lua" })
    local b = fugitive().open_object({ common_dir = common, sha = sha, path = "src/auth.lua" })
    truthy(a.ok and b.ok, vim.inspect({ a, b }))
    eq(("fugitive://%s//%s/src/auth.lua"):format(common, sha), vim.api.nvim_buf_get_name(a.value))
    eq(a.value, b.value, "opening the same object again answers the same buffer")
  end)

  it("never applies a modeline the object carries", function()
    local r, sha = auth_repo("local M = {}\n-- vim: set ts=3 tw=77:\nreturn M\n")
    world.use_deps({ "vim-fugitive" })
    local res = fugitive().open_object({ common_dir = r.dir .. "/.git", sha = sha, path = "src/auth.lua" })
    truthy(res.ok, vim.inspect(res))
    local b = res.value
    vim.api.nvim_buf_call(b, function()
      vim.cmd("doautocmd BufEnter")
    end)
    truthy(vim.bo[b].tabstop ~= 3 and vim.bo[b].textwidth ~= 77, "no modeline applied")
  end)

  it("a loaded object is wiped once no window shows it, so nothing reloads it without lookout's protection", function()
    local r, sha = auth_repo("local M = {}\n-- vim: set ts=3 tw=77:\nreturn M\n")
    world.use_deps({ "vim-fugitive" })
    local object = { common_dir = r.dir .. "/.git", sha = sha, path = "src/auth.lua" }
    local name = ("fugitive://%s/.git//%s/src/auth.lua"):format(r.dir, sha)
    local b = fugitive().open_object(object).value
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, b)
    eq("wipe", vim.bo[b].bufhidden, "shown, it stays set to be wiped")
    vim.cmd("tabclose")
    eq(false, vim.api.nvim_buf_is_valid(b), "wiped with its last window, not left unloaded and unmarked")
    eq(-1, vim.fn.bufnr(name), "no buffer holds the object's name")

    local again = fugitive().open_object(object)
    truthy(again.ok, vim.inspect(again))
    vim.api.nvim_win_set_buf(0, again.value)
    eq(true, vim.b[again.value].lookout_safe, "opened again: marked safe")
    eq(false, vim.bo[again.value].modeline, "opened again: modelines off")
    truthy(vim.bo[again.value].tabstop ~= 3 and vim.bo[again.value].textwidth ~= 77, "opened again: no modeline applied")
  end)

  it("an object fugitive cannot read is local_failed naming it, leaving no buffer behind", function()
    local r = auth_repo()
    world.use_deps({ "vim-fugitive" })
    local missing = ("ab"):rep(20)
    local before = #vim.api.nvim_list_bufs()
    local res = fugitive().open_object({ common_dir = r.dir .. "/.git", sha = missing, path = "src/auth.lua" })
    eq(false, res.ok)
    eq("local_failed", res.error.kind)
    eq("fugitive.open_object", res.error.op)
    truthy(res.error.detail:find(missing .. ":src/auth.lua", 1, true), res.error.detail)
    eq(before, #vim.api.nvim_list_bufs(), "no buffer added")
    eq(0, vim.fn.bufexists(("fugitive://%s/.git//%s/src/auth.lua"):format(r.dir, missing)))
  end)

  it("an object fugitive cannot read leaves a buffer that already held its name in place", function()
    local r = auth_repo()
    world.use_deps({ "vim-fugitive" })
    local missing = ("ab"):rep(20)
    local name = ("fugitive://%s/.git//%s/src/auth.lua"):format(r.dir, missing)
    local held = vim.fn.bufadd(name)
    local res = fugitive().open_object({ common_dir = r.dir .. "/.git", sha = missing, path = "src/auth.lua" })
    eq(false, res.ok)
    eq("local_failed", res.error.kind)
    truthy(vim.api.nvim_buf_is_valid(held), "the buffer that held the name is not deleted")
    eq(held, vim.fn.bufnr(name))
  end)

  for _, case in ipairs({
    { what = "an empty common dir", dir = "" },
    { what = "a relative common dir", dir = "relative/.git" },
    { what = "the root alone", dir = "/" },
  }) do
    it(("%s is local_failed before any fugitive:// name is built, loading nothing"):format(case.what), function()
      local _, sha = auth_repo()
      world.use_deps({ "vim-fugitive" })
      local before = vim.api.nvim_list_bufs()
      local res = fugitive().open_object({ common_dir = case.dir, sha = sha, path = "src/auth.lua" })
      eq(false, res.ok)
      eq("local_failed", res.error.kind)
      eq("fugitive.open_object", res.error.op)
      truthy(res.error.detail:find(("common dir %q is not an absolute path"):format(case.dir), 1, true), res.error.detail)
      eq(before, vim.api.nvim_list_bufs(), "no buffer added")
      for _, b in ipairs(vim.api.nvim_list_bufs()) do
        eq(nil, vim.api.nvim_buf_get_name(b):find(sha, 1, true), "no buffer names the object")
      end
    end)
  end

  it("without fugitive is local_failed saying so, and loads nothing", function()
    local before = #vim.api.nvim_list_bufs()
    local res = fugitive().open_object({ common_dir = "/nowhere/.git", sha = ("cd"):rep(20), path = "a.lua" })
    eq(false, res.ok)
    eq("local_failed", res.error.kind)
    eq("fugitive.open_object", res.error.op)
    truthy(res.error.detail:find("vim-fugitive is not active", 1, true), res.error.detail)
    eq(before, #vim.api.nvim_list_bufs(), "no buffer added")
  end)
end)

describe("fugitive.attach_blame", function()
  it("maps the key buffer-locally in a fugitiveblame buffer, described as lookout's", function()
    fugitive().attach_blame((capturing()))
    local b = blame_buffer({ BLAME_LINE })
    truthy(our_map(b, "<leader>rb"), "lookout's buffer-local <leader>rb")
  end)

  it("maps no other buffer, and no global key", function()
    fugitive().attach_blame((capturing()))
    local other = vim.api.nvim_create_buf(true, true)
    vim.api.nvim_win_set_buf(0, other)
    vim.bo[other].filetype = "lua"
    eq(nil, our_map(other, "<leader>rb"))
    local global = vim.fn.maparg("<leader>rb", "n", false, true)
    truthy(type(global) ~= "table" or global.lhs == nil or global.buffer == 1, vim.inspect(global))
  end)

  it("pressing it hands on_pick the commit the parser reads off the cursor line", function()
    local hook, picks = capturing()
    local lines = {}
    hook.parse = function(line)
      lines[#lines + 1] = line
      return parse(line)
    end
    fugitive().attach_blame(hook)
    blame_buffer({ "^fb407a2 1 (T 2026-12-13 11:16:18 +0100 1) a", "edab417f 2 (T 2026-12-13 11:16:18 +0100 2) B" }, 2)
    press("<leader>rb")
    eq({ "edab417f 2 (T 2026-12-13 11:16:18 +0100 2) B" }, lines, "the cursor line, as the buffer holds it")
    eq(1, #picks)
    eq("commit", picks[1].kind)
    eq("edab417f", picks[1].rev)
  end)

  it("the zero id is an uncommitted pick, and a line the parser cannot read an unreadable one carrying its error", function()
    local hook, picks = capturing()
    fugitive().attach_blame(hook)
    blame_buffer({ "00000000 (Not Committed Yet 2026-12-13 11:16:18 +0100 1) a", "not a blame line" })
    press("<leader>rb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    press("<leader>rb")
    eq({ { kind = "uncommitted" }, { kind = "unreadable", error = UNREADABLE } }, picks)
  end)

  it("a commit pick carries no dir when FugitiveGitDir is not defined", function()
    with_exists({ ["*FugitiveGitDir"] = 0 }, function()
      local hook, picks = capturing()
      fugitive().attach_blame(hook)
      blame_buffer({ BLAME_LINE })
      press("<leader>rb")
      eq(1, #picks)
      eq("commit", picks[1].kind)
      eq("edab417f", picks[1].rev)
      eq(nil, picks[1].dir)
    end)
  end)

  it("a commit pick carries no dir when FugitiveGitDir answers ''", function()
    local asked = {}
    with_exists({ ["*FugitiveGitDir"] = 1 }, function()
      local hook, picks = capturing()
      fugitive().attach_blame(hook)
      local b = blame_buffer({ BLAME_LINE })
      press("<leader>rb")
      eq({ b }, asked, "fugitive was asked about the blame buffer")
      eq(1, #picks)
      eq("commit", picks[1].kind)
      eq("edab417f", picks[1].rev)
      eq(nil, picks[1].dir)
    end, {
      FugitiveGitDir = function(bufnr)
        asked[#asked + 1] = bufnr
        return ""
      end,
    })
  end)

  ---Presses the blame key on BLAME_LINE with FugitiveGitDir answering `dir`: the one pick it made.
  ---@param dir string
  ---@return table
  local function pick_in(dir)
    local picks
    with_exists({ ["*FugitiveGitDir"] = 1 }, function()
      local hook
      hook, picks = capturing()
      fugitive().attach_blame(hook)
      blame_buffer({ BLAME_LINE })
      press("<leader>rb")
    end, {
      FugitiveGitDir = function()
        return dir
      end,
    })
    eq(1, #picks)
    return picks[1]
  end

  it("a commit pick in a symlinked repository carries the dir fugitive names and its real path", function()
    local target = world.tmpdir("fugitive-real") .. "/.git"
    vim.fn.mkdir(target, "p")
    local link = world.tmpdir("fugitive-link") .. "/.git"
    assert(vim.uv.fs_symlink(target, link))
    local pick = pick_in(link)
    eq({ kind = "commit", rev = "edab417f", dir = { raw = link, real = assert(vim.uv.fs_realpath(target)) } }, pick)
  end)

  it("a commit pick whose dir has no real path (fs_realpath fails) carries the dir fugitive names as both", function()
    local missing = world.tmpdir("fugitive-missing") .. "/.git"
    eq({ kind = "commit", rev = "edab417f", dir = { raw = missing, real = missing } }, pick_in(missing))
  end)

  it("maps the fugitiveblame buffers that already exist when it attaches", function()
    local b = blame_buffer({ BLAME_LINE })
    local hook, picks = capturing()
    fugitive().attach_blame(hook)
    truthy(our_map(b, "<leader>rb"), "mapped on attach")
    press("<leader>rb")
    eq(1, #picks)
  end)

  it("takes the remapped key, and false maps nothing", function()
    fugitive().attach_blame((capturing({ lhs = "gp" })))
    local b = blame_buffer({ BLAME_LINE })
    truthy(our_map(b, "gp"), "the remapped key")
    eq(nil, our_map(b, "<leader>rb"), "not the default")

    fugitive().attach_blame((capturing({ lhs = false })))
    local c = blame_buffer({ BLAME_LINE })
    eq(nil, our_map(b, "gp"), "disabled: the earlier map is gone")
    eq(nil, our_map(c, "gp"))
    eq(nil, our_map(c, "<leader>rb"))
  end)

  it("attaching again replaces the earlier hook: one pick per press, the earlier key unmapped", function()
    local first, first_picks = capturing()
    fugitive().attach_blame(first)
    local b = blame_buffer({ BLAME_LINE })
    local second, second_picks = capturing({ lhs = "gp" })
    fugitive().attach_blame(second)
    eq(nil, our_map(b, "<leader>rb"), "the earlier key is unmapped")
    press("gp")
    eq(0, #first_picks)
    eq(1, #second_picks)
    local c = blame_buffer({ BLAME_LINE })
    press("gp")
    eq(0, #first_picks, "the earlier hook no longer sees new buffers")
    eq(2, #second_picks)
    truthy(our_map(c, "gp"))
  end)

  it("detach_blame unmaps every blame buffer and stops mapping new ones", function()
    fugitive().attach_blame((capturing()))
    local b = blame_buffer({ BLAME_LINE })
    fugitive().detach_blame()
    eq(nil, our_map(b, "<leader>rb"))
    local c = blame_buffer({ BLAME_LINE })
    eq(nil, our_map(c, "<leader>rb"))
  end)

  it("detach_blame leaves a user's own map of the same key in place", function()
    local b = blame_buffer({ BLAME_LINE })
    vim.keymap.set("n", "<leader>rb", "<Nop>", { buffer = b, desc = "mine" })
    fugitive().detach_blame()
    eq("mine", vim.api.nvim_buf_call(b, function()
      return vim.fn.maparg("<leader>rb", "n", false, true).desc
    end))
  end)

  it("in fugitive's own :Git blame buffer, hands on_pick the line's commit and the repository's git dir, raw and real", function()
    local r = repo.new()
    local one = r:commit({ ["f.txt"] = "a\nb\nc\n" }, "one")
    local two = r:commit({ ["f.txt"] = "a\nB\nc\nd\n" }, "two")
    world.use_deps({ "vim-fugitive" })
    local hook, picks = capturing()
    fugitive().attach_blame(hook)
    vim.cmd.edit(vim.fn.fnameescape(r:path("f.txt")))
    vim.cmd("Git blame")
    local blame
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "fugitiveblame" then
        blame = w
      end
    end
    truthy(blame, "fugitive's blame window")
    vim.api.nvim_set_current_win(blame)
    local mapped = our_map(vim.api.nvim_win_get_buf(blame), "<leader>rb")
    vim.api.nvim_win_set_cursor(blame, { 2, 0 })
    press("<leader>rb")
    vim.api.nvim_win_set_cursor(blame, { 1, 0 })
    press("<leader>rb")
    -- fugitive's blame window is 'winfixbuf': close it before world's cleanup reuses the current window
    vim.api.nvim_win_close(blame, true)
    truthy(mapped, "mapped in fugitive's blame buffer")
    eq(2, #picks)
    eq("commit", picks[1].kind)
    truthy(vim.startswith(two, picks[1].rev), ("line 2 is %s's: %s"):format(two, picks[1].rev))
    truthy(vim.startswith(one, picks[2].rev), ("line 1 is %s's: %s"):format(one, picks[2].rev))
    -- by real path on both sides: fugitive may resolve the macOS /var → /private/var symlink
    eq(vim.uv.fs_realpath(r.dir .. "/.git"), vim.uv.fs_realpath(picks[1].dir.raw))
    eq(vim.uv.fs_realpath(r.dir .. "/.git"), picks[1].dir.real, "the real path, resolved by the bridge")
  end)
end)
