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

-- The debounce cases wait for positive signals only: a firing they expect, or a sentinel's. To show that
-- nothing more fires, a case touches a sentinel buffer last and awaits its firing (`settled`): timers of
-- one quiet period fire in the order they were started and their firings are scheduled in order, so
-- once the sentinel fired, every firing due before it has run. No case sleeps a fixed settle window, and
-- every await uses the runner's LOOKOUT_WAIT_MS budget. The one fixed block is vim.uv.sleep in the
-- expiry races, which must hold the loop past a timer's expiry and only ever errs long.
describe("buffers.debounce", function()
  ---A debounce whose firings are recorded as { bufnr, at (ns), fast }.
  local function recording(ms)
    local fired = {}
    local d = buffers.debounce(ms, function(bufnr)
      fired[#fired + 1] = { bufnr = bufnr, at = vim.uv.hrtime(), fast = vim.in_fast_event() }
    end)
    return d, fired
  end

  ---Touches a fresh sentinel buffer through `d` and waits for its firing, so every firing due before it
  ---has run; then forgets the sentinel and its record. Answers the buffers `fired` holds, in order.
  ---@param d lookout.Debounce
  ---@param fired { bufnr: integer }[]
  ---@return integer[]
  local function settled(d, fired)
    local sentinel = buf_named(tmpdir() .. "/sentinel.lua")
    d:touch(sentinel)
    await(function()
      return vim.iter(fired):any(function(f)
        return f.bufnr == sentinel
      end)
    end, nil, "the sentinel's firing")
    for i = #fired, 1, -1 do
      if fired[i].bufnr == sentinel then
        table.remove(fired, i)
      end
    end
    wipe(sentinel)
    return vim.tbl_map(function(f)
      return f.bufnr
    end, fired)
  end

  it("fires once per pause, 150 ms after the last touch, outside fast-event context", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(150)
    local touches = {}
    for _ = 1, 5 do
      d:touch(bufnr)
      touches[#touches + 1] = vim.uv.hrtime()
      vim.wait(40)
    end
    -- a loaded machine can stretch a 40 ms wait past the quiet period: such a gap may end its own pause
    local surely, maybe = 0, 0
    for i = 2, #touches do
      local gap_ms = (touches[i] - touches[i - 1]) / 1e6
      surely = surely + (gap_ms >= 200 and 1 or 0)
      maybe = maybe + (gap_ms >= 150 and 1 or 0)
    end
    await(function()
      return #fired > 0 and fired[#fired].at > touches[#touches]
    end, nil, "the firing after the last touch")
    local got = settled(d, fired)
    eq(vim.tbl_map(function()
      return bufnr
    end, got), got, "only the touched buffer fired")
    truthy(#fired >= 1 + surely and #fired <= 1 + maybe, ("%d firings for a burst with %d to %d long gaps"):format(#fired, surely, maybe))
    for _, f in ipairs(fired) do
      eq(false, f.fast, "fired outside fast-event context")
      local before = vim.iter(touches):filter(function(t)
        return t <= f.at
      end):totable()
      local after_ms = (f.at - before[#before]) / 1e6
      truthy(after_ms >= 145, ("fired %.0f ms after the touch before it"):format(after_ms))
    end
    wipe(bufnr)
  end)

  it("debounces each buffer on its own", function()
    local root = tmpdir()
    local a, b = buf_named(root .. "/a.lua"), buf_named(root .. "/b.lua")
    local d, fired = recording(60)
    d:touch(a)
    vim.wait(30) -- spacing, not a settle: a's second touch restarts a's quiet period alone
    d:touch(b)
    d:touch(a)
    local got = settled(d, fired)
    table.sort(got)
    eq({ math.min(a, b), math.max(a, b) }, got, "one firing each")
    wipe(a)
    wipe(b)
  end)

  it("fires again after a later pause", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(30)
    d:touch(bufnr)
    await(function()
      return #fired == 1
    end, nil, "the first firing")
    d:touch(bufnr)
    await(function()
      return #fired == 2
    end, nil, "the second firing")
    eq({ bufnr, bufnr }, settled(d, fired))
    wipe(bufnr)
  end)

  it("cancel drops one buffer's pending firing, cancel_all every one", function()
    local root = tmpdir()
    local a, b, c = buf_named(root .. "/a.lua"), buf_named(root .. "/b.lua"), buf_named(root .. "/c.lua")
    local d, fired = recording(30)
    d:touch(a)
    d:touch(b)
    d:cancel(a)
    eq({ b }, settled(d, fired))

    d:touch(a)
    d:touch(c)
    d:cancel_all()
    eq({ b }, settled(d, fired), "nothing fires after cancel_all")
    d:touch(c)
    await(function()
      return #fired == 2
    end, nil, "a touch after cancel_all still fires")
    eq({ b, c }, settled(d, fired))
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
    eq({}, settled(d, fired))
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
    end, nil, "the restarted firing")
    eq({ bufnr }, settled(d, fired), "the expired timer's firing was superseded")
    local after_ms = (fired[1].at - retouched) / 1e6
    truthy(after_ms >= 55, ("fired %.0f ms after the re-touch"):format(after_ms))
    wipe(bufnr)
  end)

  it("does not fire for a buffer wiped during the pause", function()
    local bufnr = buf_named(tmpdir() .. "/a.lua")
    local d, fired = recording(30)
    d:touch(bufnr)
    wipe(bufnr)
    eq({}, settled(d, fired))
  end)
end)


describe("buffers.unsaved_under", function()
  it("is whether a loaded buffer of a file under the directory has unsaved edits, a file not written yet and a symlinked name included", function()
    local dir, beside = tmpdir({ "src/a.lua" }), tmpdir({ "b.lua" })
    eq(false, buffers.unsaved_under(dir), "no buffer")
    vim.cmd.edit(vim.fn.fnameescape(dir .. "/src/a.lua"))
    local saved = vim.api.nvim_get_current_buf()
    eq(false, buffers.unsaved_under(dir), "nothing changed in it")
    vim.api.nvim_buf_set_lines(saved, 0, 1, false, { "ONE" })
    eq({ true, true, false }, { buffers.unsaved_under(dir), buffers.unsaved_under(dir .. "/"), buffers.unsaved_under(beside) })
    vim.cmd("silent write")
    eq(false, buffers.unsaved_under(dir), "written")

    local link = vim.fn.tempname()
    assert(vim.uv.fs_symlink(dir, link))
    local new = buf_named(link .. "/src/new.lua")
    eq({ true, true }, { buffers.unsaved_under(dir), buffers.unsaved_under(link) }, "through a symlink")
    wipe(new)
    wipe(saved)
  end)

  it("counts the unsaved edits of another Neovim, read from its swap file, until they are written", function()
    local dir, swaps, beside = tmpdir({ "src/a.lua" }), tmpdir({ "none" }), tmpdir({ "b.lua" })
    local before = vim.o.directory
    vim.o.directory = ".," .. swaps .. "//"
    local child = vim.fn.jobstart({ vim.v.progpath, "--clean", "--embed", "--headless" }, { rpc = true })
    local fine, why = pcall(function()
      vim.rpcrequest(child, "nvim_command", "set swapfile directory=" .. vim.fn.fnameescape(swaps) .. "//")
      vim.rpcrequest(child, "nvim_command", "edit " .. vim.fn.fnameescape(dir .. "/src/a.lua"))
      eq(false, buffers.unsaved_under(dir), "nothing changed in it")
      vim.rpcrequest(child, "nvim_buf_set_lines", 0, 0, 1, false, { "ONE" })
      vim.rpcrequest(child, "nvim_command", "preserve")
      eq({ true, false }, { buffers.unsaved_under(dir), buffers.unsaved_under(beside) })
      vim.rpcrequest(child, "nvim_command", "silent write")
      eq(false, buffers.unsaved_under(dir), "written")
    end)
    vim.fn.jobstop(child)
    vim.o.directory = before
    truthy(fine, why)
  end)

  it("does not count a directory whose name only starts the same, nor a buffer that is no file on disk", function()
    local dir = tmpdir({ "a.lua" })
    local made = { buf_named(dir .. "0/a.lua"), buf_named("lookout://x/" .. dir .. "/a.lua"), buf_named(dir .. "/scratch") }
    vim.bo[made[3]].buftype = "nofile"
    eq(false, buffers.unsaved_under(dir))
    for _, bufnr in ipairs(made) do
      wipe(bufnr)
    end
  end)
end)
