-- shell/object_buf: read-only object buffers on real buffers (AD-11). Without fugitive, lookout's own
-- buffer `lookout://<repo-key>/<sha>/<path>` filled through shell/safe_buf with the lines Review read;
-- with fugitive loaded (pinned vim-fugitive from tests/deps), the buffer
-- `fugitive://<common-dir>//<sha>/<path>` that fugitive reads, loaded with modelines off. Either way
-- read-only, b:lookout_safe. That object_buf itself runs no git is a dependency-direction rule, held
-- structurally by tests/architecture/dependency_spec.lua (no require chain from object_buf or fugitive
-- reaches process, git, gh or ports) and tests/architecture/owners_spec.lua (only shell/process.lua
-- starts a process).

local world = require("support.world")
local repo = require("support.repo")
local object_buf = require("lookout.shell.object_buf")

local SHA = ("ab"):rep(20)
local KEY = "github.com_lookout_demo-1a2b3c4d"

vim.o.modeline = true -- Neovim's default, so an applied modeline would show

local display = require("support.display")

---A control character other than `\t`: C0, DEL, or a UTF-8 C1 (U+0080..U+009F).
---@param s string
---@return boolean
local function has_control(s)
  return display.has_control(s, { tab = true })
end

---Makes Neovim process `buf`'s modelines, as entering it would.
---@param buf integer
local function provoke_modelines(buf)
  local group = vim.api.nvim_create_augroup("object_buf_spec_provoke", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", { group = group, callback = function() end })
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("doautocmd BufEnter")
  end)
  vim.api.nvim_del_augroup_by_id(group)
end

---@param overrides table?
---@return lookout.ObjectBufSpec
local function spec(overrides)
  return vim.tbl_extend("force", {
    repo_key = KEY,
    common_dir = "/nowhere/.git",
    sha = SHA,
    path = "src/auth.lua",
    lines = { "local M = {}", "return M" },
  }, overrides or {})
end

describe("object_buf.open without fugitive", function()
  it("names the buffer lookout://<repo-key>/<sha>/<path> and fills it, read-only, with the lines Review read", function()
    local b = object_buf.open(spec())
    eq(("lookout://%s/%s/src/auth.lua"):format(KEY, SHA), vim.api.nvim_buf_get_name(b))
    eq({ "local M = {}", "return M" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(false, vim.bo[b].modifiable, "read-only")
    eq(false, vim.bo[b].modified, "nothing to write")
    eq("nofile", vim.bo[b].buftype, "never a file on disk")
    eq(true, vim.b[b].lookout_safe, "made by safe_buf")
    eq(false, vim.bo[b].modeline)
  end)

  it("detects the filetype from the path, as for the file itself", function()
    eq("lua", vim.bo[object_buf.open(spec())].filetype)
    eq("python", vim.bo[object_buf.open(spec({ path = "tools/gen.py", lines = { "x = 1" } }))].filetype)
  end)

  it("sanitizes hostile lines and never applies their modelines", function()
    local b = object_buf.open(spec({
      path = "docs/evil.txt",
      lines = { "/* vim: set ts=3: */", "title \27[31mred\27[0m", "nul\0byte\r", "c1 \194\155csi", "# vim: set tw=77:" },
    }))
    for _, line in ipairs(vim.api.nvim_buf_get_lines(b, 0, -1, false)) do
      eq(false, has_control(line), "no control character in " .. vim.inspect(line))
    end
    provoke_modelines(b)
    truthy(vim.bo[b].tabstop ~= 3 and vim.bo[b].textwidth ~= 77, "no modeline applied")
  end)

  it("opening the same object again answers the same buffer, its lines unchanged", function()
    local first = object_buf.open(spec())
    local again = object_buf.open(spec({ lines = { "ignored: an object never changes" } }))
    eq(first, again)
    eq({ "local M = {}", "return M" }, vim.api.nvim_buf_get_lines(again, 0, -1, false))
  end)

  it("a deleted file is an empty buffer of its own, never the object the same commit and path name", function()
    local there = object_buf.open(spec())
    local gone = object_buf.open(spec({ lines = {}, deleted = true }))
    truthy(there ~= gone)
    eq({ "" }, vim.api.nvim_buf_get_lines(gone, 0, -1, false))
    eq("lua", vim.bo[gone].filetype)
    eq({ false, true }, { vim.bo[gone].modifiable, vim.b[gone].lookout_safe })
    eq({ sha = SHA, path = "src/auth.lua" }, object_buf.object_of(gone))
  end)

  it("another commit or another path is another buffer", function()
    local a = object_buf.open(spec())
    local b = object_buf.open(spec({ sha = ("cd"):rep(20) }))
    local c = object_buf.open(spec({ path = "src/user.lua" }))
    truthy(a ~= b and a ~= c and b ~= c, "three buffers")
  end)

  it("never takes over a foreign buffer holding the object's name: raises, naming it, and leaves it as it was", function()
    local name = ("lookout://%s/%s/src/foreign.lua"):format(KEY, SHA)
    local foreign = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(foreign, name)
    vim.api.nvim_buf_set_lines(foreign, 0, -1, false, { "the user's text", "-- vim: set ts=3:" })
    local before = vim.api.nvim_list_bufs()
    local ok, err = pcall(object_buf.open, spec({ path = "src/foreign.lua" }))
    eq(false, ok, "a foreign buffer is never answered as the object's")
    truthy(tostring(err):find(name, 1, true), tostring(err))
    eq(before, vim.api.nvim_list_bufs(), "no buffer added")
    eq({ "the user's text", "-- vim: set ts=3:" }, vim.api.nvim_buf_get_lines(foreign, 0, -1, false), "its lines kept")
    eq(nil, vim.b[foreign].lookout_safe, "not marked safe")
    eq(true, vim.bo[foreign].modifiable, "not made read-only")
    eq(nil, object_buf.object_of(foreign), "not an object buffer")
    vim.api.nvim_buf_delete(foreign, { force = true })
  end)

  it("an empty blob is an empty buffer", function()
    local b = object_buf.open(spec({ path = "empty.txt", lines = {} }))
    eq({ "" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(false, vim.bo[b].modifiable)
  end)

  it("a user's g:loaded_fugitive without fugitive (fugitive's disable idiom) keeps lookout's own buffer", function()
    -- An earlier spec in the same Neovim may have loaded real fugitive, so `*FugitiveFind` is hidden for
    -- this case's duration: only g:loaded_fugitive is set, as when a user disables fugitive.
    local real_exists, saved_loaded = vim.fn.exists, vim.g.loaded_fugitive
    vim.fn.exists = function(expr)
      if expr == "*FugitiveFind" then
        return 0
      end
      return real_exists(expr)
    end
    vim.g.loaded_fugitive = 1
    local ok, b = pcall(object_buf.open, spec())
    vim.fn.exists = real_exists
    vim.g.loaded_fugitive = saved_loaded
    truthy(ok, tostring(b))
    truthy(vim.startswith(vim.api.nvim_buf_get_name(b), "lookout://"), vim.api.nvim_buf_get_name(b))
  end)
end)

describe("object_buf.object_of", function()
  it("names the commit and path an object buffer shows, and nil for any other buffer", function()
    local b = object_buf.open(spec())
    eq({ sha = SHA, path = "src/auth.lua" }, object_buf.object_of(b))
    eq(nil, object_buf.object_of(vim.api.nvim_create_buf(true, false)))
  end)
end)

describe("object_buf.open with fugitive loaded", function()
  it("names the buffer fugitive://<common-dir>//<sha>/<path>, read by fugitive, read-only and safe", function()
    local r = repo.new()
    local sha = r:commit({ ["src/auth.lua"] = "local M = {}\n-- vim: set ts=3:\nreturn M\n" }, "add auth")
    world.use_deps({ "vim-fugitive" })
    local common = r.dir .. "/.git"
    local b = object_buf.open(spec({ repo_key = KEY, common_dir = common, sha = sha, lines = { "not read: fugitive reads" } }))
    eq(("fugitive://%s//%s/src/auth.lua"):format(common, sha), vim.api.nvim_buf_get_name(b))
    eq({ "local M = {}", "-- vim: set ts=3:", "return M" }, vim.api.nvim_buf_get_lines(b, 0, -1, false), "fugitive read the blob")
    eq(false, vim.bo[b].modifiable, "read-only")
    eq(true, vim.b[b].lookout_safe)
    eq(false, vim.bo[b].modeline)
    truthy(vim.bo[b].tabstop ~= 3, "the blob's modeline not applied while loading")
    eq({ sha = sha, path = "src/auth.lua" }, object_buf.object_of(b))
  end)

  it("keeps its protection after its review tab closes (as :Review close does) and the object opens again", function()
    local r = repo.new()
    local sha = r:commit({ ["src/auth.lua"] = "local M = {}\n-- vim: set ts=3:\nreturn M\n" }, "add auth")
    world.use_deps({ "vim-fugitive" })
    local common = r.dir .. "/.git"
    local name = ("fugitive://%s//%s/src/auth.lua"):format(common, sha)
    local b = object_buf.open(spec({ common_dir = common, sha = sha }))
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, b)
    vim.cmd("tabclose")
    local left = vim.fn.bufnr(name)
    truthy(left == -1 or (vim.b[left].lookout_safe == true and vim.bo[left].modeline == false), "no unprotected buffer holds the object's name")

    local again = object_buf.open(spec({ common_dir = common, sha = sha }))
    vim.cmd("tabnew")
    vim.api.nvim_win_set_buf(0, again)
    provoke_modelines(again)
    eq(true, vim.b[again].lookout_safe)
    eq(false, vim.bo[again].modeline)
    eq(false, vim.bo[again].modifiable, "read-only")
    truthy(vim.bo[again].tabstop ~= 3, "no modeline applied")
    eq({ sha = sha, path = "src/auth.lua" }, object_buf.object_of(again))
  end)

  it("raises fugitive's local_failed line for an object fugitive cannot read, leaving no buffer behind", function()
    local r = repo.new()
    r:commit({ ["src/auth.lua"] = "local M = {}\n" }, "add auth")
    world.use_deps({ "vim-fugitive" })
    local missing = ("ef"):rep(20)
    local common = r.dir .. "/.git"
    local before = #vim.api.nvim_list_bufs()
    local ok, msg = pcall(object_buf.open, spec({ common_dir = common, sha = missing }))
    eq(false, ok, "an unreadable object is never an empty buffer")
    truthy(tostring(msg):find("lookout: local operation fugitive.open_object failed", 1, true), tostring(msg))
    truthy(tostring(msg):find(missing .. ":src/auth.lua", 1, true), tostring(msg))
    eq(before, #vim.api.nvim_list_bufs(), "no buffer added")
    eq(0, vim.fn.bufexists(("fugitive://%s//%s/src/auth.lua"):format(common, missing)))
  end)
end)
