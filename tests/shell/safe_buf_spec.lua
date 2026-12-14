-- shell/safe_buf: the single way lookout puts text in buffers it creates (AD-8). Real buffers, windows and
-- extmarks: buffer options on create and load_named, sanitized lines, chunks and virtual lines, and
-- modelines never applied (a control buffer without safe_buf proves each provocation applies them);
-- load_file's real worktree files, which follow the user's 'modeline' and keep their unsaved edits.

local safe_buf = require("lookout.shell.safe_buf")

---A control character other than `\t`: C0, DEL, or a UTF-8 C1 (U+0080..U+009F).
---@param s string
---@return boolean
local function has_control(s)
  return s:find("[%z\1-\8\10-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

---Makes Neovim process `buf`'s modelines, as entering it would: `:doautocmd BufEnter` with the buffer
---current applies them when any BufEnter autocommand ran.
---@param buf integer
local function provoke_modelines(buf)
  local group = vim.api.nvim_create_augroup("safe_buf_spec_provoke", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", { group = group, callback = function() end })
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("doautocmd BufEnter")
  end)
  vim.api.nvim_del_augroup_by_id(group)
end

local MODELINED = { "/* vim: set ts=3: */", "body", "# vim: set tw=77:" }

---@param buf integer
---@return boolean
local function modeline_applied(buf)
  return vim.bo[buf].tabstop == 3 or vim.bo[buf].textwidth == 77
end

---@param buf integer
local function wipe(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

---Closes every float, leaving the current tab's first normal window current.
local function close_floats()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_get_config(win).relative ~= "" then
      vim.api.nvim_win_close(win, true)
    end
  end
end

---The buffers of `before`'s complement: those created since `before = vim.api.nvim_list_bufs()`.
---@param before integer[]
---@return integer[]
local function new_buffers(before)
  local old = {}
  for _, b in ipairs(before) do
    old[b] = true
  end
  return vim.tbl_filter(function(b)
    return not old[b]
  end, vim.api.nvim_list_bufs())
end

vim.o.modeline = true -- Neovim's default; `nvim -l` keeps it, set here so the controls below mean something

describe("safe_buf.create", function()
  it("makes a scratch buffer: nofile, wiped when hidden, no swapfile, modelines off, unlisted, marked safe", function()
    local made = safe_buf.create({ kind = "scratch" })
    local b = made.bufnr
    eq(nil, made.win)
    eq("nofile", vim.bo[b].buftype)
    eq("wipe", vim.bo[b].bufhidden)
    eq(false, vim.bo[b].swapfile)
    eq(false, vim.bo[b].modeline)
    eq(false, vim.bo[b].buflisted)
    eq(true, vim.b[b].lookout_safe)
    wipe(b)
  end)

  it("makes an acwrite buffer with the same safety options", function()
    local b = safe_buf.create({ kind = "acwrite", name = "lookout://spec/composer" }).bufnr
    eq("acwrite", vim.bo[b].buftype)
    eq("wipe", vim.bo[b].bufhidden)
    eq(false, vim.bo[b].swapfile)
    eq(false, vim.bo[b].modeline)
    eq(true, vim.b[b].lookout_safe)
    eq("lookout://spec/composer", vim.api.nvim_buf_get_name(b))
    wipe(b)
  end)

  it("sets the filetype after the safety options, so FileType handlers already see them", function()
    local seen
    local group = vim.api.nvim_create_augroup("safe_buf_spec_ft", { clear = true })
    vim.api.nvim_create_autocmd("FileType", {
      group = group,
      pattern = "lookoutspec",
      callback = function(ev)
        seen = { safe = vim.b[ev.buf].lookout_safe, modeline = vim.bo[ev.buf].modeline, buftype = vim.bo[ev.buf].buftype }
      end,
    })
    local b = safe_buf.create({ kind = "scratch", filetype = "lookoutspec" }).bufnr
    vim.api.nvim_del_augroup_by_id(group)
    eq("lookoutspec", vim.bo[b].filetype)
    eq({ safe = true, modeline = false, buftype = "nofile" }, seen)
    wipe(b)
  end)

  it("opens a float holding the buffer and enters it", function()
    local before = vim.api.nvim_get_current_win()
    local made = safe_buf.create({ kind = "scratch", float = { relative = "editor", row = 1, col = 1, width = 20, height = 3 } })
    truthy(made.win, "a float window")
    eq(made.bufnr, vim.api.nvim_win_get_buf(made.win))
    eq("editor", vim.api.nvim_win_get_config(made.win).relative)
    eq(made.win, vim.api.nvim_get_current_win())
    truthy(made.win ~= before, "a new window")
    close_floats()
    eq(false, vim.api.nvim_buf_is_valid(made.bufnr), "closing the float wipes the buffer")
  end)

  it("leaves the current window current when the float is opened with enter = false", function()
    local before = vim.api.nvim_get_current_win()
    local made = safe_buf.create({ kind = "scratch", enter = false, float = { relative = "editor", row = 1, col = 1, width = 20, height = 3 } })
    eq(before, vim.api.nvim_get_current_win())
    eq(made.bufnr, vim.api.nvim_win_get_buf(made.win))
    close_floats()
  end)

  it("is wiped once no window shows it", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    vim.cmd("split")
    vim.api.nvim_win_set_buf(0, b)
    vim.cmd("close")
    eq(false, vim.api.nvim_buf_is_valid(b))
  end)

  it("never applies a modeline in its lines, shown or hidden (a plain buffer does)", function()
    local control = vim.api.nvim_create_buf(false, false)
    vim.b[control].lookout_test_control = true
    vim.api.nvim_buf_set_lines(control, 0, -1, false, MODELINED)
    provoke_modelines(control)
    truthy(modeline_applied(control), "the provocation applies a plain buffer's modelines")
    wipe(control)

    local b = safe_buf.create({ kind = "scratch" }).bufnr
    safe_buf.set_lines(b, 0, -1, MODELINED)
    provoke_modelines(b)
    vim.cmd("split")
    vim.api.nvim_win_set_buf(0, b)
    provoke_modelines(b)
    eq(false, modeline_applied(b))
    eq(false, vim.bo[b].modeline, "showing it in a window keeps modelines off")
    vim.cmd("close")
  end)

  it("raises on an unknown kind and creates no buffer", function()
    local before = vim.api.nvim_list_bufs()
    local ok, err = pcall(safe_buf.create, { kind = "file" })
    eq(false, ok)
    truthy(tostring(err):find("kind", 1, true), "names the bad kind: " .. tostring(err))
    eq({}, new_buffers(before))
  end)

  it("raises on a name another buffer holds and leaves no stray buffer behind", function()
    local first = safe_buf.create({ kind = "scratch", name = "lookout://spec/taken" }).bufnr
    local before = vim.api.nvim_list_bufs()
    local ok = pcall(safe_buf.create, { kind = "scratch", name = "lookout://spec/taken" })
    eq(false, ok)
    eq({}, new_buffers(before))
    wipe(first)
  end)
end)

describe("safe_buf.set_lines", function()
  it("strips every control character but \\t from each line; line breaks inside an item become spaces", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    safe_buf.set_lines(b, 0, -1, {
      "esc \27[31mred\27[0m",
      "osc \27]8;;https://evil\27\\link\27]8;;\27\\",
      "cr\rhere",
      "nul\0byte",
      "del\127x",
      "c1 \194\155csi",
      "tab\tkept",
      "two\nlines",
      "unicode ✓ kept",
    })
    eq({
      "esc [31mred[0m",
      "osc ]8;;https://evil\\link]8;;\\",
      "crhere",
      "nulbyte",
      "delx",
      "c1 csi",
      "tab\tkept",
      "two lines",
      "unicode ✓ kept",
    }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    wipe(b)
  end)

  it("replaces the given range like nvim_buf_set_lines", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    safe_buf.set_lines(b, 0, -1, { "a", "b", "c" })
    safe_buf.set_lines(b, 1, 2, { "B1\r", "B2" })
    eq({ "a", "B1", "B2", "c" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    safe_buf.set_lines(b, -1, -1, { "end" })
    eq({ "a", "B1", "B2", "c", "end" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    wipe(b)
  end)

  it("writes into a buffer made read-only and leaves it read-only", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    vim.bo[b].modifiable = false
    safe_buf.set_lines(b, 0, -1, { "object line" })
    eq({ "object line" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(false, vim.bo[b].modifiable)
    wipe(b)
  end)

  it("restores a read-only buffer's state when the write fails", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    vim.bo[b].modifiable = false
    local ok = pcall(safe_buf.set_lines, b, 5, 9, { "out of range" })
    eq(false, ok)
    eq(false, vim.bo[b].modifiable)
    wipe(b)
  end)

  it("raises on a buffer lookout did not make or load and leaves its lines untouched", function()
    local plain = vim.api.nvim_create_buf(false, true)
    vim.b[plain].lookout_test_control = true
    vim.api.nvim_buf_set_lines(plain, 0, -1, false, { "theirs" })
    local ok, err = pcall(safe_buf.set_lines, plain, 0, -1, { "ours" })
    eq(false, ok)
    truthy(tostring(err):find("lookout_safe", 1, true), "names the missing mark: " .. tostring(err))
    eq({ "theirs" }, vim.api.nvim_buf_get_lines(plain, 0, -1, false))
    wipe(plain)
  end)

  it("raises on a buffer whose b:lookout_safe is anything but true", function()
    local plain = vim.api.nvim_create_buf(false, true)
    vim.b[plain].lookout_test_control = true
    vim.b[plain].lookout_safe = 1
    eq(false, (pcall(safe_buf.set_lines, plain, 0, -1, { "ours" })))
    eq({ "" }, vim.api.nvim_buf_get_lines(plain, 0, -1, false))
    wipe(plain)
  end)

  it("raises on a stale handle, a buffer already wiped", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    wipe(b)
    local ok, err = pcall(safe_buf.set_lines, b, 0, -1, { "late" })
    eq(false, ok)
    truthy(tostring(err):find("safe_buf.set_lines", 1, true), "says who refused: " .. tostring(err))
  end)

  it("writes into a buffer load_named loaded", function()
    local group = vim.api.nvim_create_augroup("safe_buf_spec_writable", { clear = true })
    vim.api.nvim_create_autocmd("BufReadCmd", {
      group = group,
      pattern = "lookoutwritable://*",
      callback = function(ev)
        vim.fn.setbufline(ev.buf, 1, { "loaded" })
        vim.bo[ev.buf].modifiable = false
      end,
    })
    local b = safe_buf.load_named("lookoutwritable://object")
    safe_buf.set_lines(b, 0, -1, { "redrawn\27" })
    eq({ "redrawn" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(false, vim.bo[b].modifiable)
    wipe(b)
    vim.api.nvim_del_augroup_by_id(group)
  end)

  it("leaves no control character but \\t in any line, whatever the bytes (property)", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    property(function(rand)
      local lines = {}
      for i = 1, rand(1, 4) do
        local bytes = {}
        for j = 1, rand(0, 24) do
          bytes[j] = string.char(rand(0, 255))
        end
        lines[i] = table.concat(bytes)
      end
      return lines
    end, function(lines)
      safe_buf.set_lines(b, 0, -1, lines)
      local got = vim.api.nvim_buf_get_lines(b, 0, -1, false)
      eq(#lines, #got, "one buffer line per item")
      for _, line in ipairs(got) do
        truthy(not has_control(line), ("control character left in %q"):format(line))
      end
    end)
    wipe(b)
  end)
end)

describe("safe_buf.chunks", function()
  it("sanitizes each chunk's text, keeps its highlight and leaves the input untouched", function()
    local parts = { { "#142 \27[1mrefactor\r\n", "LookoutTitle" }, { "\tby\194\133me" }, { "x\0", { "A", "B" } } }
    local copy = vim.deepcopy(parts)
    eq({ { "#142 [1mrefactor ", "LookoutTitle" }, { "\tby me" }, { "x", { "A", "B" } } }, safe_buf.chunks(parts))
    eq(copy, parts)
  end)

  it("gives chunks an extmark shows as they are", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    safe_buf.set_lines(b, 0, -1, { "line" })
    local ns = vim.api.nvim_create_namespace("lookout.safe_buf_spec")
    vim.api.nvim_buf_set_extmark(b, ns, 0, 0, { virt_text = safe_buf.chunks({ { "a\27b", "Comment" } }) })
    local mark = vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, { details = true })[1]
    eq({ { "ab", "Comment" } }, mark[4].virt_text)
    wipe(b)
  end)
end)

describe("safe_buf.virt_lines", function()
  it("turns each string into a one-chunk line in the given highlight, sanitized", function()
    eq({ { { "old\tline", "DiffDelete" } }, { { "gone ", "DiffDelete" } } }, safe_buf.virt_lines({ "old\tline", "gone\r\n" }, "DiffDelete"))
    eq({ { { "plain" } } }, safe_buf.virt_lines({ "plain" }))
  end)

  it("sanitizes lines given as chunk lists", function()
    local lines = { { { "a\27", "X" }, { "b\127" } }, "c\0" }
    local copy = vim.deepcopy(lines)
    eq({ { { "a", "X" }, { "b" } }, { { "c", "Hl" } } }, safe_buf.virt_lines(lines, "Hl"))
    eq(copy, lines)
  end)

  it("gives virtual lines an extmark shows as they are", function()
    local b = safe_buf.create({ kind = "scratch" }).bufnr
    safe_buf.set_lines(b, 0, -1, { "line" })
    local ns = vim.api.nvim_create_namespace("lookout.safe_buf_spec")
    vim.api.nvim_buf_set_extmark(b, ns, 0, 0, { virt_lines = safe_buf.virt_lines({ "del\r", "x\194\155" }, "DiffDelete") })
    local mark = vim.api.nvim_buf_get_extmarks(b, ns, 0, -1, { details = true })[1]
    eq({ { { "del", "DiffDelete" } }, { { "x", "DiffDelete" } } }, mark[4].virt_lines)
    wipe(b)
  end)
end)

describe("safe_buf.load_named", function()
  -- A stand-in for fugitive: a scheme whose BufReadCmd fills the buffer and fires BufReadPost the way
  -- fugitive does, which applies modelines when they are on.
  local SCHEME = "lookoutspec"
  local group = vim.api.nvim_create_augroup("safe_buf_spec_scheme", { clear = true })
  vim.api.nvim_create_autocmd("BufReadCmd", {
    group = group,
    pattern = SCHEME .. "://*",
    callback = function(ev)
      if ev.match:find("fail", 1, true) then
        error("stand-in load failed")
      end
      vim.api.nvim_buf_call(ev.buf, function()
        vim.cmd("setlocal buftype=nowrite")
      end)
      vim.fn.setbufline(ev.buf, 1, MODELINED)
      vim.cmd("doautocmd BufReadPost")
    end,
  })

  it("the stand-in applies a modeline when loaded without safe_buf", function()
    local b = vim.fn.bufadd(SCHEME .. "://control")
    vim.fn.bufload(b)
    vim.b[b].lookout_test_control = true
    truthy(modeline_applied(b), "the stand-in's load applies modelines")
    wipe(b)
  end)

  it("loads a scheme-named buffer without applying its modelines, now or when entered", function()
    local b = safe_buf.load_named(SCHEME .. "://object")
    eq(MODELINED, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(false, modeline_applied(b))
    eq(false, vim.bo[b].modeline)
    eq(true, vim.b[b].lookout_safe)
    provoke_modelines(b)
    eq(false, modeline_applied(b))
    wipe(b)
  end)

  it("restores the global 'modeline' afterwards, on or off", function()
    local b = safe_buf.load_named(SCHEME .. "://on")
    eq(true, vim.o.modeline)
    vim.o.modeline = false
    local c = safe_buf.load_named(SCHEME .. "://off")
    eq(false, vim.o.modeline)
    vim.o.modeline = true
    wipe(b)
    wipe(c)
  end)

  it("returns the same buffer for a name already loaded", function()
    local b = safe_buf.load_named(SCHEME .. "://again")
    eq(b, safe_buf.load_named(SCHEME .. "://again"))
    wipe(b)
  end)

  it("raises the load's error, restores the global 'modeline' and leaves no half-loaded buffer", function()
    local ok, err = pcall(safe_buf.load_named, SCHEME .. "://fail")
    eq(false, ok)
    truthy(tostring(err):find("stand-in load failed", 1, true), tostring(err))
    eq(true, vim.o.modeline)
    eq(-1, vim.fn.bufnr(SCHEME .. "://fail"))
  end)

  it("raises a failed load of a buffer that existed before the call and keeps that buffer, unmarked", function()
    local name = SCHEME .. "://fail-existing"
    local pre = vim.fn.bufadd(name)
    local ok, err = pcall(safe_buf.load_named, name)
    eq(false, ok)
    truthy(tostring(err):find("stand-in load failed", 1, true), tostring(err))
    eq(true, vim.o.modeline, "the global 'modeline' is restored")
    eq(true, vim.api.nvim_buf_is_valid(pre), "the caller's buffer is not deleted")
    eq(pre, vim.fn.bufnr(name))
    eq(nil, vim.b[pre].lookout_safe, "a buffer whose load failed is not marked safe")
    wipe(pre)
  end)
end)

describe("safe_buf.load_file", function()
  -- Real worktree files are the user's, not lookout's buffers: they follow the user's 'modeline', keep
  -- their unsaved edits and are never marked b:lookout_safe.

  ---A fresh file on disk holding `lines` (default MODELINED); answers its absolute path.
  ---@param lines string[]?
  ---@return string
  local function real_file(lines)
    local abs = vim.fn.tempname() .. "_worktree.c"
    vim.fn.writefile(lines or MODELINED, abs)
    return abs
  end

  ---Makes Neovim refuse to load `abs`, as a user's BufReadPre autocommand that raises does.
  ---@param abs string
  ---@return fun() undo
  local function refuse_load(abs)
    local group = vim.api.nvim_create_augroup("safe_buf_spec_refuse", { clear = true })
    vim.api.nvim_create_autocmd("BufReadPre", {
      group = group,
      pattern = abs,
      callback = function()
        error("user refused the load")
      end,
    })
    return function()
      vim.api.nvim_del_augroup_by_id(group)
    end
  end

  it("loads the file off-screen into a listed buffer named by its path, unmarked", function()
    local abs = real_file({ "one", "two" })
    local wins = vim.api.nvim_list_wins()
    local shown = vim.api.nvim_win_get_buf(0)
    local b = safe_buf.load_file(abs)
    -- by its real path on both sides: on macOS the temp directory /var/folders/… is /private/var/folders/…
    eq(vim.uv.fs_realpath(abs), vim.uv.fs_realpath(vim.api.nvim_buf_get_name(b)))
    eq(true, vim.api.nvim_buf_is_loaded(b))
    eq({ "one", "two" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(true, vim.bo[b].buflisted)
    eq("", vim.bo[b].buftype)
    eq(nil, vim.b[b].lookout_safe, "a real file is not lookout's buffer")
    eq(wins, vim.api.nvim_list_wins(), "no window opened")
    eq(shown, vim.api.nvim_win_get_buf(0), "the current window shows what it showed")
    eq(false, (pcall(safe_buf.set_lines, b, 0, -1, { "ours" })), "set_lines refuses it")
    wipe(b)
  end)

  it("applies the file's modeline when the user's 'modeline' is on", function()
    vim.o.modeline = true
    local b = safe_buf.load_file(real_file())
    truthy(modeline_applied(b), "the user's modeline setting is followed")
    eq(true, vim.bo[b].modeline)
    eq(true, vim.o.modeline, "the global 'modeline' is left as the user set it")
    wipe(b)
  end)

  it("leaves the file's modeline unapplied when the user's 'modeline' is off", function()
    vim.o.modeline = false
    local b = safe_buf.load_file(real_file())
    local applied, local_modeline, global = modeline_applied(b), vim.bo[b].modeline, vim.o.modeline
    vim.o.modeline = true
    eq(false, applied)
    eq(false, local_modeline)
    eq(false, global, "the global 'modeline' is left as the user set it")
    wipe(b)
  end)

  it("returns an already-loaded buffer for the path untouched, unsaved edits included", function()
    local abs = real_file({ "on disk" })
    local b = safe_buf.load_file(abs)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "unsaved edit" })
    vim.bo[b].buflisted = false
    eq(b, safe_buf.load_file(abs))
    eq({ "unsaved edit" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(true, vim.bo[b].modified)
    eq(false, vim.bo[b].buflisted, "its options are the user's")
    eq(nil, vim.b[b].lookout_safe)
    wipe(b)
  end)

  it("loads a buffer that existed unloaded for the path, keeping its number", function()
    local abs = real_file({ "from disk" })
    local pre = vim.fn.bufadd(abs)
    vim.b[pre].lookout_test_control = true
    eq(pre, safe_buf.load_file(abs))
    eq(true, vim.api.nvim_buf_is_loaded(pre))
    eq({ "from disk" }, vim.api.nvim_buf_get_lines(pre, 0, -1, false))
    eq(true, vim.bo[pre].buflisted)
    wipe(pre)
  end)

  it("raises the load's error and leaves no buffer it added", function()
    local abs = real_file()
    local undo = refuse_load(abs)
    local before = vim.api.nvim_list_bufs()
    local ok, err = pcall(safe_buf.load_file, abs)
    undo()
    eq(false, ok)
    truthy(tostring(err):find("user refused the load", 1, true), tostring(err))
    eq({}, new_buffers(before))
    eq(-1, vim.fn.bufnr(abs))
    eq(true, vim.o.modeline, "the global 'modeline' is untouched")
  end)

  it("raises a failed load of a buffer that existed before the call and keeps that buffer", function()
    local abs = real_file()
    local pre = vim.fn.bufadd(abs)
    vim.b[pre].lookout_test_control = true
    local undo = refuse_load(abs)
    local ok, err = pcall(safe_buf.load_file, abs)
    undo()
    eq(false, ok)
    truthy(tostring(err):find("user refused the load", 1, true), tostring(err))
    eq(true, vim.api.nvim_buf_is_valid(pre), "the caller's buffer is not deleted")
    eq(pre, vim.fn.bufnr(abs))
    eq(nil, vim.b[pre].lookout_safe)
    wipe(pre)
  end)

  it("raises on a relative path and creates no buffer", function()
    local before = vim.api.nvim_list_bufs()
    local ok, err = pcall(safe_buf.load_file, "relative/file.c")
    eq(false, ok)
    truthy(tostring(err):find("absolute", 1, true), "says what it needs: " .. tostring(err))
    eq({}, new_buffers(before))
  end)

  ---Calls load_file on `abs`, which must refuse it as no readable file: raises naming the path and
  ---creates no buffer.
  ---@param abs string
  local function refuses_unreadable(abs)
    local before = vim.api.nvim_list_bufs()
    local ok, err = pcall(safe_buf.load_file, abs)
    eq(false, ok, "load_file returned a buffer for " .. abs)
    truthy(tostring(err):find("not a readable file", 1, true), "says what is wrong: " .. tostring(err))
    truthy(tostring(err):find(abs, 1, true), "names the path: " .. tostring(err))
    eq({}, new_buffers(before))
    eq(-1, vim.fn.bufnr(abs))
  end

  it("raises on a path missing from disk, such as a file deleted from the worktree, and creates no buffer", function()
    local abs = real_file()
    vim.fn.delete(abs)
    refuses_unreadable(abs)
  end)

  it("raises on a file it may not read and creates no buffer", function()
    local abs = real_file()
    vim.fn.setfperm(abs, "---------")
    eq(0, vim.fn.filereadable(abs), "the file is unreadable to this user (not root)")
    refuses_unreadable(abs)
    vim.fn.delete(abs)
  end)

  it("raises on a directory and creates no buffer", function()
    local abs = vim.fn.tempname() .. "_dir"
    vim.fn.mkdir(abs, "p")
    refuses_unreadable(abs)
    vim.fn.delete(abs, "d")
  end)

  it("raises on a missing path with an unloaded buffer and keeps that buffer, unloaded", function()
    local abs = vim.fn.tempname() .. "_gone.c"
    local pre = vim.fn.bufadd(abs)
    vim.b[pre].lookout_test_control = true
    local ok, err = pcall(safe_buf.load_file, abs)
    eq(false, ok)
    truthy(tostring(err):find("not a readable file", 1, true), tostring(err))
    eq(true, vim.api.nvim_buf_is_valid(pre), "the caller's buffer is not deleted")
    eq(false, vim.api.nvim_buf_is_loaded(pre), "nor loaded empty")
    eq(pre, vim.fn.bufnr(abs))
    wipe(pre)
  end)

  it("returns an already-loaded buffer whose file is gone from disk as is, unsaved edits included", function()
    local abs = real_file({ "on disk" })
    local b = safe_buf.load_file(abs)
    vim.api.nvim_buf_set_lines(b, 0, -1, false, { "unsaved edit" })
    vim.fn.delete(abs)
    eq(b, safe_buf.load_file(abs))
    eq({ "unsaved edit" }, vim.api.nvim_buf_get_lines(b, 0, -1, false))
    eq(true, vim.bo[b].modified)
    wipe(b)
  end)
end)
