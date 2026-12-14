-- shell/buffers: BufferSnapshot over real buffers (repo-relative paths, unsaved edits) and the
-- per-buffer edit debounce on the real event loop.

local buffers = require("lookout.shell.buffers")

---A fresh directory with the given files written to disk; returns its absolute, resolved path.
---@param files string[]?
---@return string
local function tmpdir(files)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  for _, rel in ipairs(files or {}) do
    vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. rel), "p")
    vim.fn.writefile({ "one", "two" }, dir .. "/" .. rel)
  end
  return assert(vim.uv.fs_realpath(dir))
end

---A loaded buffer named `name` holding `lines` (not written to disk).
---@param name string
---@param lines string[]?
---@return integer
local function buf_named(name, lines)
  local bufnr = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(bufnr, name)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines or { "one", "two" })
  return bufnr
end

---@param bufnr integer
local function wipe(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end
end

describe("buffers.snapshot", function()
  it("takes the buffer's lines with unsaved edits, its changedtick and its repo-relative path", function()
    local root = tmpdir({ "src/auth/login.lua" })
    vim.cmd.edit(vim.fn.fnameescape(root .. "/src/auth/login.lua"))
    local bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "ONE", "inserted" })

    local snap = buffers.snapshot(root, bufnr)

    eq({
      bufnr = bufnr,
      path = "src/auth/login.lua",
      lines = { "ONE", "inserted", "two" },
      changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
    }, snap)
    wipe(bufnr)
  end)

  it("tracks the changedtick across edits", function()
    local root = tmpdir({ "a.txt" })
    local bufnr = buf_named(root .. "/a.txt")
    local before = buffers.snapshot(root, bufnr).changedtick
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "three" })
    local after = buffers.snapshot(root, bufnr)
    truthy(after.changedtick > before, "changedtick grows with an edit")
    eq({ "one", "two", "three" }, after.lines)
    wipe(bufnr)
  end)

  it("names a file not yet written to disk by its repo-relative path", function()
    local root = tmpdir()
    local bufnr = buf_named(root .. "/new/file.lua")
    eq("new/file.lua", buffers.snapshot(root, bufnr).path)
    wipe(bufnr)
  end)

  it("accepts the root with a trailing slash or through a symlink", function()
    local root = tmpdir({ "lib/x.lua" })
    local link = vim.fn.tempname()
    assert(vim.uv.fs_symlink(root, link))
    local bufnr = buf_named(root .. "/lib/x.lua")
    eq("lib/x.lua", buffers.snapshot(root .. "/", bufnr).path)
    eq("lib/x.lua", buffers.snapshot(link, bufnr).path)
    wipe(bufnr)
    local via_link = buf_named(link .. "/lib/x.lua")
    eq("lib/x.lua", buffers.snapshot(root, via_link).path)
    wipe(via_link)
  end)

  it("gives no path for a file outside the root, a sibling sharing its prefix included", function()
    local parent = tmpdir({ "repo/in.lua", "repo2/out.lua", "elsewhere.lua" })
    local root = parent .. "/repo"
    local sibling = buf_named(parent .. "/repo2/out.lua")
    local above = buf_named(parent .. "/elsewhere.lua")
    local snap = buffers.snapshot(root, sibling)
    eq(nil, snap.path)
    eq({ "one", "two" }, snap.lines, "a file outside the repository still has its lines")
    eq(nil, buffers.snapshot(root, above).path)
    wipe(sibling)
    wipe(above)
  end)

  it("gives no path for the root itself or a file inside .git", function()
    local root = tmpdir({ ".git/COMMIT_EDITMSG" })
    local git_file = buf_named(root .. "/.git/COMMIT_EDITMSG")
    eq(nil, buffers.snapshot(root, git_file).path)
    wipe(git_file)
    local dir_buf = buf_named(root)
    eq(nil, buffers.snapshot(root, dir_buf).path)
    wipe(dir_buf)
  end)

  it("keeps the path of a file whose name only starts with .git: .github/ and .gitignore", function()
    local root = tmpdir({ ".git/HEAD", ".github/ci.yml", ".github/workflows/ci.yml", ".gitignore" })
    for _, rel in ipairs({ ".github/ci.yml", ".github/workflows/ci.yml", ".gitignore" }) do
      local bufnr = buf_named(root .. "/" .. rel)
      eq(rel, buffers.snapshot(root, bufnr).path)
      wipe(bufnr)
    end
  end)

  it("gives no path for an in-root symlink whose target lies outside the root", function()
    local parent = tmpdir({ "repo/in.lua", "outside/secret.lua", "outside/other.lua" })
    local root = parent .. "/repo"
    assert(vim.uv.fs_symlink(parent .. "/outside/secret.lua", root .. "/link.lua"))
    assert(vim.uv.fs_symlink(parent .. "/outside", root .. "/ext"))
    local file_link = buf_named(root .. "/link.lua")
    local through_dir_link = buf_named(root .. "/ext/other.lua")
    local snap = buffers.snapshot(root, file_link)
    eq(nil, snap.path)
    eq({ "one", "two" }, snap.lines, "the escaping buffer still has its lines")
    eq(nil, buffers.snapshot(root, through_dir_link).path)
    wipe(file_link)
    wipe(through_dir_link)
  end)

  it("gives no path for a name no RepoPath can hold: a segment starting with '-' or a control character", function()
    local root = tmpdir()
    local dashed = buf_named(root .. "/src/-rf")
    local control = buf_named(root .. "/src/a\27[31mb.lua")
    eq(nil, buffers.snapshot(root, dashed).path)
    eq(nil, buffers.snapshot(root, control).path)
    wipe(dashed)
    wipe(control)
  end)

  it("gives no path for unnamed, URI-named or special buffers", function()
    local root = tmpdir({ "a.lua" })
    local unnamed = vim.api.nvim_create_buf(true, false)
    local uri = buf_named("fugitive://" .. root .. "/.git//0123456789abcdef0123456789abcdef01234567/a.lua")
    local scratch = buf_named(root .. "/a.lua")
    vim.bo[scratch].buftype = "nofile"
    eq(nil, buffers.snapshot(root, unnamed).path)
    eq(nil, buffers.snapshot(root, uri).path)
    eq(nil, buffers.snapshot(root, scratch).path)
    eq({ "one", "two" }, buffers.snapshot(root, scratch).lines)
    wipe(unnamed)
    wipe(uri)
    wipe(scratch)
  end)

  it("gives no snapshot for a wiped or unloaded buffer", function()
    local root = tmpdir({ "a.lua" })
    local wiped = buf_named(root .. "/a.lua")
    wipe(wiped)
    eq(nil, buffers.snapshot(root, wiped))

    local unloaded = vim.fn.bufadd(root .. "/a.lua")
    eq(false, vim.api.nvim_buf_is_loaded(unloaded))
    eq(nil, buffers.snapshot(root, unloaded))
    wipe(unloaded)
  end)
end)

describe("buffers.debounce", function()
  ---A debounce whose firings are recorded as { bufnr, at (ns), fast }.
  local function recording(ms)
    local fired = {}
    local d = buffers.debounce(ms, function(bufnr)
      fired[#fired + 1] = { bufnr = bufnr, at = vim.uv.hrtime(), fast = vim.in_fast_event() }
    end)
    return d, fired
  end

  it("fires once per pause, 150 ms after the last touch, outside fast-event context", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(150)
    local last
    for _ = 1, 5 do
      d:touch(bufnr)
      last = vim.uv.hrtime()
      vim.wait(40)
    end
    eq({}, fired, "no firing while edits keep coming")
    await(function()
      return #fired > 0
    end, 1000, "the debounced call")
    vim.wait(300)
    eq(1, #fired, "one firing for the whole burst")
    eq(bufnr, fired[1].bufnr)
    eq(false, fired[1].fast)
    local after_ms = (fired[1].at - last) / 1e6
    truthy(after_ms >= 145, ("fired %.0f ms after the last touch"):format(after_ms))
    wipe(bufnr)
  end)

  it("debounces each buffer on its own", function()
    local root = tmpdir()
    local a, b = buf_named(root .. "/a.lua"), buf_named(root .. "/b.lua")
    local d, fired = recording(60)
    d:touch(a)
    vim.wait(30)
    d:touch(b)
    d:touch(a)
    await(function()
      return #fired == 2
    end, 1000, "both buffers' firings")
    vim.wait(150)
    eq(2, #fired)
    eq({ a, b }, { math.min(fired[1].bufnr, fired[2].bufnr), math.max(fired[1].bufnr, fired[2].bufnr) })
    wipe(a)
    wipe(b)
  end)

  it("fires again after a later pause", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(30)
    d:touch(bufnr)
    await(function()
      return #fired == 1
    end, 1000, "the first firing")
    d:touch(bufnr)
    await(function()
      return #fired == 2
    end, 1000, "the second firing")
    wipe(bufnr)
  end)

  it("cancel drops one buffer's pending firing, cancel_all every one", function()
    local root = tmpdir()
    local a, b, c = buf_named(root .. "/a.lua"), buf_named(root .. "/b.lua"), buf_named(root .. "/c.lua")
    local d, fired = recording(30)
    d:touch(a)
    d:touch(b)
    d:cancel(a)
    await(function()
      return #fired == 1
    end, 1000, "b's firing")
    vim.wait(100)
    eq({ b }, vim.tbl_map(function(f)
      return f.bufnr
    end, fired))

    d:touch(a)
    d:touch(c)
    d:cancel_all()
    vim.wait(150)
    eq(1, #fired, "nothing fires after cancel_all")
    d:touch(c)
    await(function()
      return #fired == 2
    end, 1000, "a touch after cancel_all still fires")
    for _, bufnr in ipairs({ a, b, c }) do
      wipe(bufnr)
    end
  end)

  it("a cancel queued after the timer expired but before its firing ran still drops the firing", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(10)
    d:touch(bufnr)
    -- Block the main loop past the expiry, then queue the cancel: the loop runs the expired timer
    -- (which schedules the firing) and the queued cancel before that firing.
    vim.uv.sleep(40)
    vim.schedule(function()
      d:cancel(bufnr)
    end)
    vim.wait(100)
    eq({}, fired)
    wipe(bufnr)
  end)

  it("a touch queued after the timer expired but before its firing ran restarts the quiet period", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(60)
    d:touch(bufnr)
    vim.uv.sleep(90)
    local retouched
    vim.schedule(function()
      d:touch(bufnr)
      retouched = vim.uv.hrtime()
    end)
    await(function()
      return #fired > 0
    end, 1000, "the restarted firing")
    vim.wait(150)
    eq(1, #fired, "the expired timer's firing was superseded")
    local after_ms = (fired[1].at - retouched) / 1e6
    truthy(after_ms >= 55, ("fired %.0f ms after the re-touch"):format(after_ms))
    wipe(bufnr)
  end)

  it("does not fire for a buffer wiped during the pause", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(30)
    d:touch(bufnr)
    wipe(bufnr)
    vim.wait(120)
    eq({}, fired)
  end)
end)
