-- Owned rule (AD-8): text lookout puts on screen in buffers it creates is sanitized and shown with
-- modelines off. Owner: lua/lookout/shell/safe_buf.lua.
--
-- Rows:
--   owner        safe_buf: scratch, acwrite and float buffers and a load_named buffer, fed the HOSTILE
--                fixtures as lines, virt-text chunks and virtual lines: no line or virt-text chunk in a
--                lookout namespace holds a control character but \t (`screen_offences`); no modeline is
--                applied (`modeline_applied` after `provoke_modelines`); set_lines refuses a buffer
--                without b:lookout_safe.
--   siblings     each drives its view with HOSTILE inside `record_extmarks` and asserts `screen_offences`
--                is empty, no modeline applied after `provoke_modelines` in every buffer it made, and
--                every float title and footer clean (`float_offences`):
--                overlay_view, peek, picker: a hostile PR (title, author, its version of the lines)
--                through the real Overlay orchestrator over a fake Session and HunkCache: overlay_view's
--                signs and labels on a file buffer; peek's float on the PR's diff, and both blame
--                answers (a PR, a commit) in that float; the native picker's vim.ui.select labels and
--                prompt and its `lookout preview` float.
--                picker_telescope: the same entries with telescope loaded (tests/deps): the prompt
--                title, the results lines and the safe_buf preview buffer; telescope's and plenary's own
--                buffers are theirs, not lookout's (`with_foreign_buffers`).
--                log_view: log entries with a hostile op, argv summary and error kind, modelines in the
--                first and last rows.
--                help_view: HOSTILE as the help lines.
--                tab: HOSTILE as the panel's lines and the tab's label (t:lookout_label and the panel's
--                status line).
--                file_pane: an object file whose head and base are HOSTILE, inline (the head's
--                shell/object_buf buffer and the base's virtual lines) and split (the base buffer).
--                the review tab through setup (tab, file_pane, object_buf as orchestrator/review draws
--                them): `:Review 142` in a copy of the CT-5 review world whose PR has a HOSTILE_TEXT
--                title, HOSTILE as its body, a hostile commit subject and a file holding HOSTILE (but
--                its NUL line, which git takes for binary): the panel (header, unfolded description
--                and commits), the tab's label and status line, and the pane's object buffer; and
--                `:Review pick` (Review's pick list through shell/picker) over open PRs titled
--                HOSTILE_TEXT: vim.ui.select's labels, in AS-023's order, and its preview float.
--                thread_view: a thread whose path, author and conversation are HOSTILE, shown with a
--                refused reply of HOSTILE restored in its reply area (both floats and their titles), and
--                peeked under a line, without and with its NUL (the float opens, it and its title clean).
--                composer: a composer titled HOSTILE_TEXT, showing HOSTILE code as virtual lines and
--                holding HOSTILE as its text.
--                submit_view: drafts whose bodies and code are HOSTILE, inline and into the body (the
--                summary, the body editor and both titles).
--                start_picker: merges whose subject is HOSTILE_TEXT, through vim.ui.select (its labels
--                and prompt) and through telescope (prompt title and results lines).
--                the comments in the review tab through setup: `:Review 142` in the CT-5 review world
--                with a file holding HOSTILE (but its NUL line, which git takes for binary) and a thread
--                whose comment is HOSTILE, NUL included: K's peek float, the panel's thread entry and the
--                thread view it opens, the composers of `c` and `S` on a plain line of that file, a draft
--                whose text is HOSTILE in the panel's Pending section, and the submit view `s` opens on
--                it; and `c` on a line and on a range whose every line holds a control character: the
--                composer opens showing that code sanitized (Comments compares the object buffer's lines
--                and git's both sanitized), clean, and the saved draft keeps git's code.
--                object_buf with fugitive loaded, through setup: the pane's head is fugitive's buffer of
--                the hostile file, lookout-safe with modelines off, and no HOSTILE modeline applies (its
--                lines are fugitive's read of the blob, not text lookout wrote); `:Review close` wipes
--                that buffer (no name survives with its protections dropped), and reopening the file
--                loads it lookout-safe with modelines off again.
--                shell/fugitive's browse and blame paths, through setup: `:GBrowse!` over every line of
--                that buffer hands fugitive's browse handlers (a provider stand-in) the head's blob of
--                the hostile file and leaves the buffer lookout-safe, its lines unchanged and no HOSTILE
--                modeline applied; `<leader>rb` on a line of fugitive's `:Git blame` buffer, and without
--                fugitive on the file itself, shows the line's PR, titled HOSTILE_TEXT, in the peek
--                float: the float, its buffer and its title clean, modelines unapplied.
--                start_picker through setup: the first `:Review` on main, whose history holds a merge with
--                a hostile subject, lists it clean in vim.ui.select.
--   not covered  the static catch-all holds every view's source (buffers are made and written only
--                through safe_buf); the dynamic catch-all holds their buffers only in testcases of this
--                file.
--   catch-all    static: nvim_create_buf, nvim_buf_set_lines, nvim_buf_set_text (and their vim.fn
--                doors setbufline, appendbufline, bufadd) appear only in shell/safe_buf.lua; every
--                `virt_text =` / `virt_lines =` in lua/lookout/shell/ takes a `safe_buf.` call.
--                dynamic: every non-file buffer created during any testcase of this file has
--                b:lookout_safe == true and modeline == false (checked when it is wiped and at the end
--                of the testcase's body), so each sibling row is held to it without asking.

local safe_buf = require("lookout.shell.safe_buf")
local world = require("support.world")

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))
local OWNER = "lua/lookout/shell/safe_buf.lua"

vim.o.modeline = true -- Neovim's default, so an applied modeline would show

-- The hostile fixtures ---------------------------------------------------------------------------------

---Lines a PR body, title, comment or file could carry: modelines at the top and the bottom (within
---Neovim's 'modelines' reach), terminal escape sequences, CR, NUL, DEL, C1 controls and a bell.
local HOSTILE = {
  "/* vim: set ts=3: */",
  "title \27[31mred\27[0m \27[2J",
  "link \27]8;;https://evil.example\27\\click\27]8;;\27\\",
  "windows line\r",
  "nul\0byte",
  "del\127ete",
  "c1 \194\155csi \194\133nel \194\128pad",
  "bell\7 tab\tkept",
  "# vim: set tw=77:",
}

---HOSTILE without its NUL line: a file's content through git (which takes a file holding NUL for
---binary, and the pane then shows no lines), and the two-thread peek row (its NUL twin is the row after
---it). Every other kind of control character, and both modelines, stay.
local HOSTILE_NO_NUL = vim.tbl_filter(function(l)
  return not l:find("%z")
end, HOSTILE)

---The same text as virt-text chunks and as virtual lines (strings and chunk lists).
local HOSTILE_CHUNKS = {
  { "#142 \27[1mbold\27[0m\r", "Comment" },
  { " by\0me\194\155", "LookoutSpec" },
}
local HOSTILE_VIRT = { "-- deleted\r", { { "a\27b", "DiffDelete" }, { "\127c" } }, "nl\nbreak" }

-- Observing the screen -----------------------------------------------------------------------------------

---A control character other than `\t`: C0, DEL, or a UTF-8 C1 (U+0080..U+009F).
---@param s string
---@return boolean
local function has_control(s)
  return s:find("[%z\1-\8\10-\31\127]") ~= nil or s:find("\194[\128-\159]") ~= nil
end

---@return table<integer, string> ns_id -> name
local function namespace_names()
  local names = {}
  for name, id in pairs(vim.api.nvim_get_namespaces()) do
    names[id] = name
  end
  return names
end

---Runs `fn` while recording the virt_text and virt_lines of every nvim_buf_set_extmark call, raw:
---Neovim shows a control character in virtual text as caret notation (`^[`), so reading extmarks back
---could not tell `^[` typed by a person from ESC. Returns what `fn` returned and the records.
---@param fn fun(): any
---@return any result
---@return { bufnr: integer, ns: string, virt_text: table?, virt_lines: table? }[] marks
local function record_extmarks(fn)
  local real = vim.api.nvim_buf_set_extmark
  local marks = {}
  vim.api.nvim_buf_set_extmark = function(bufnr, ns, line, col, opts)
    if opts and (opts.virt_text or opts.virt_lines) then
      marks[#marks + 1] = { bufnr = bufnr, ns = namespace_names()[ns] or "", virt_text = opts.virt_text, virt_lines = opts.virt_lines }
    end
    return real(bufnr, ns, line, col, opts)
  end
  local ok, result = pcall(fn)
  vim.api.nvim_buf_set_extmark = real
  if not ok then
    error(result, 0)
  end
  return result, marks
end

---Every place a control character but `\t` reached the screen: `bufnr`'s lines, and the virt-text
---chunks and virtual lines of `marks` in namespaces whose name starts with "lookout".
---@param bufnr integer
---@param marks { ns: string, virt_text: table?, virt_lines: table? }[]?
---@return string[]
local function screen_offences(bufnr, marks)
  local out = {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if has_control(line) then
      out[#out + 1] = ("line %d: %q"):format(i, line)
    end
  end
  for _, mark in ipairs(marks or {}) do
    if vim.startswith(mark.ns, "lookout") then
      for _, chunk in ipairs(mark.virt_text or {}) do
        if has_control(chunk[1]) then
          out[#out + 1] = ("virt_text in %s: %q"):format(mark.ns, chunk[1])
        end
      end
      for _, vline in ipairs(mark.virt_lines or {}) do
        for _, chunk in ipairs(vline) do
          if has_control(chunk[1]) then
            out[#out + 1] = ("virt_lines in %s: %q"):format(mark.ns, chunk[1])
          end
        end
      end
    end
  end
  return out
end

---Every control character but `\t` in a float's title or footer (a string or a list of chunks).
---@param win integer
---@return string[]
local function float_offences(win)
  local out = {}
  local cfg = vim.api.nvim_win_get_config(win)
  for _, field in ipairs({ "title", "footer" }) do
    local value = cfg[field]
    for _, chunk in ipairs(type(value) == "table" and value or { { value or "" } }) do
      local s = type(chunk) == "table" and chunk[1] or tostring(chunk)
      if has_control(s) then
        out[#out + 1] = ("%s: %q"):format(field, s)
      end
    end
  end
  return out
end

---Makes Neovim process `buf`'s modelines, as entering it would: `:doautocmd BufEnter` with the buffer
---current applies them when any BufEnter autocommand ran.
---@param buf integer
local function provoke_modelines(buf)
  local group = vim.api.nvim_create_augroup("safe_display_provoke", { clear = true })
  vim.api.nvim_create_autocmd("BufEnter", { group = group, callback = function() end })
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("doautocmd BufEnter")
  end)
  vim.api.nvim_del_augroup_by_id(group)
end

---True when either HOSTILE modeline took effect.
---@param buf integer
---@return boolean
local function modeline_applied(buf)
  return vim.bo[buf].tabstop == 3 or vim.bo[buf].textwidth == 77
end

-- The dynamic catch-all -----------------------------------------------------------------------------------

---A buffer holding a file on disk: a plain buftype and a path name (not empty, not `scheme://`).
---@param buf integer
---@return boolean
local function is_file_buffer(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return vim.bo[buf].buftype == "" and name ~= "" and not name:match("^%a[%w+.-]*://")
end

---Why `buf` breaks the rule, or nil: a non-file buffer must carry b:lookout_safe and modelines off.
---@param buf integer
---@return string?
local function unsafe_reason(buf)
  if is_file_buffer(buf) then
    return nil
  end
  local why = {}
  if vim.b[buf].lookout_safe ~= true then
    why[#why + 1] = "b:lookout_safe is not true"
  end
  if vim.bo[buf].modeline then
    why[#why + 1] = "'modeline' is on"
  end
  return #why > 0 and table.concat(why, ", ") or nil
end

local track_seq = 0

---Starts watching buffer creation. Each buffer created from now on is judged by `unsafe_reason` when it
---is wiped or, if still alive, when the returned stop function runs; stop returns the offences. With
---`honor_control`, a buffer marked b:lookout_test_control (a spec's deliberate control) or
---b:lookout_test_foreign (another plugin's, see `with_foreign_buffers`) is not judged.
---@param honor_control boolean
---@return fun(): string[] stop
local function track(honor_control)
  track_seq = track_seq + 1
  local seen, offences = {}, {}
  local group = vim.api.nvim_create_augroup("safe_display_track_" .. track_seq, { clear = true })
  local function judge(buf)
    if not seen[buf] then
      return
    end
    seen[buf] = nil
    if honor_control and (vim.b[buf].lookout_test_control or vim.b[buf].lookout_test_foreign) then
      return
    end
    local why = unsafe_reason(buf)
    if why then
      offences[#offences + 1] = ("buffer %d %q: %s"):format(buf, vim.api.nvim_buf_get_name(buf), why)
    end
  end
  vim.api.nvim_create_autocmd("BufNew", {
    group = group,
    callback = function(ev)
      seen[ev.buf] = true
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      judge(ev.buf)
    end,
  })
  return function()
    for buf in pairs(seen) do
      if vim.api.nvim_buf_is_valid(buf) then
        judge(buf)
      end
    end
    vim.api.nvim_del_augroup_by_id(group)
    return offences
  end
end

---Every testcase of this file runs watched: `it` is shadowed so the watch spans exactly the testcase's
---body (an after-each check would also see buffers the test harness makes between testcases).
---@param name string
---@param fn fun()
local function it(name, fn)
  _G.it(name, function()
    local stop = track(true)
    local ok, err = xpcall(fn, debug.traceback)
    local offences = stop()
    if not ok then
      error(err, 0)
    end
    if #offences > 0 then
      error("dynamic catch-all: non-file buffers created without safe_buf:\n  " .. table.concat(offences, "\n  "), 0)
    end
  end)
end

local DEPS = ROOT .. "/tests/deps/"

---Runs `body` with every buffer that code under tests/deps creates through nvim_create_buf (another
---plugin's own: telescope's prompt and results, plenary's borders) marked b:lookout_test_foreign, so the
---dynamic catch-all judges lookout's buffers alone. A buffer made by any other caller stays judged.
---@param body fun()
local function with_foreign_buffers(body)
  local real = vim.api.nvim_create_buf
  vim.api.nvim_create_buf = function(listed, scratch)
    local buf = real(listed, scratch)
    if vim.startswith(debug.getinfo(2, "S").source, "@" .. DEPS) then
      vim.b[buf].lookout_test_foreign = true
    end
    return buf
  end
  local ok, e = xpcall(body, debug.traceback)
  vim.api.nvim_create_buf = real
  if not ok then
    error(e, 0)
  end
end

-- The static catch-all -------------------------------------------------------------------------------------

---Lua files lookout ships, repo-relative.
---@return string[]
local function shipped_lua()
  local files = {}
  for _, dir in ipairs({ "lua", "plugin", "ftplugin", "after" }) do
    for _, f in ipairs(vim.fn.globpath(ROOT .. "/" .. dir, "**/*.lua", false, true)) do
      files[#files + 1] = vim.fs.normalize(f):sub(#ROOT + 2)
    end
  end
  table.sort(files)
  return files
end

local function read(rel)
  local fd = assert(io.open(ROOT .. "/" .. rel, "rb"), "cannot read " .. rel)
  local src = fd:read("*a")
  fd:close()
  return src
end

---The source with its comments blanked to spaces (same length and line breaks); strings are kept, so
---`vim.api["nvim_create_buf"]` still counts.
---@param src string
---@return string
local function strip_comments(src)
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    local c = src:sub(j, j)
    local long = src:match("^%[(=*)%[", c == "[" and j or j + 2)
    if c == "-" and src:sub(j + 1, j + 1) == "-" then
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", j + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", j, true) or n + 1) - 1
      end
      out[#out + 1] = (src:sub(j, stop):gsub("[^\n]", " "))
      i = stop + 1
    elseif c == "[" and long then
      local _, e = src:find("]" .. long .. "]", j + 2 + #long, true)
      e = e or n
      out[#out + 1] = src:sub(j, e)
      i = e + 1
    elseif c == '"' or c == "'" then
      local k = j + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      out[#out + 1] = src:sub(j, k)
      i = k + 1
    else
      out[#out + 1] = c
      i = j + 1
    end
  end
  return table.concat(out)
end

local function line_of(src, pos)
  local _, breaks = src:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

---The functions that create a buffer or put text in one: Neovim's API and their vim.fn doors.
local SCREEN_WRITERS = { "nvim_create_buf", "nvim_buf_set_lines", "nvim_buf_set_text", "setbufline", "appendbufline", "bufadd" }

---Each use of a screen writer in `src`'s code, as "line N: name".
---@param src string
---@return string[]
local function screen_writes(src)
  local code, hits = strip_comments(src), {}
  for _, name in ipairs(SCREEN_WRITERS) do
    local from = 1
    while true do
      local s, e = code:find("%f[%w_]" .. name .. "%f[^%w_]", from)
      if not s then
        break
      end
      hits[#hits + 1] = ("line %d: %s"):format(line_of(code, s), name)
      from = e + 1
    end
  end
  return hits
end

---Assignments of a `virt_text` or `virt_lines` key (`k =`, `t.k =`, `["k"] =`; not `==`).
local VIRT_KEYS = {
  "%f[%w_]virt_text%s*=%f[^=]",
  "%f[%w_]virt_lines%s*=%f[^=]",
  "%[%s*[\"']virt_text[\"']%s*%]%s*=%f[^=]",
  "%[%s*[\"']virt_lines[\"']%s*%]%s*=%f[^=]",
}

---Each `virt_text =` / `virt_lines =` in `src` whose value is not a `safe_buf.` call, as "line N: ...".
---@param src string
---@return string[]
local function unsafe_virt(src)
  local code, hits = strip_comments(src), {}
  for _, pattern in ipairs(VIRT_KEYS) do
    local from = 1
    while true do
      local s, e = code:find(pattern, from)
      if not s then
        break
      end
      if not code:find("^%s*safe_buf%.[%w_]+%s*%(", e + 1) then
        local line_end = code:find("\n", s, true) or #code + 1
        hits[#hits + 1] = ("line %d: %s"):format(line_of(code, s), vim.trim(code:sub(s, line_end - 1)))
      end
      from = e + 1
    end
  end
  return hits
end

-- Rows --------------------------------------------------------------------------------------------------------

---Feeds HOSTILE to `bufnr` through safe_buf as lines, chunks and virtual lines in a lookout namespace,
---provokes its modelines, and asserts nothing unclean reached the screen and no modeline applied.
---@param bufnr integer
local function assert_safe_display(bufnr)
  local ns = vim.api.nvim_create_namespace("lookout.safe_display_spec")
  local _, marks = record_extmarks(function()
    safe_buf.set_lines(bufnr, 0, -1, HOSTILE)
    vim.api.nvim_buf_set_extmark(bufnr, ns, 1, 0, {
      virt_text = safe_buf.chunks(HOSTILE_CHUNKS),
      virt_lines = safe_buf.virt_lines(HOSTILE_VIRT, "DiffDelete"),
    })
  end)
  eq(1, #marks, "the extmark was recorded")
  provoke_modelines(bufnr)
  eq({}, screen_offences(bufnr, marks))
  eq(#HOSTILE, vim.api.nvim_buf_line_count(bufnr), "one line per hostile line")
  eq(false, modeline_applied(bufnr), "a HOSTILE modeline was applied")
  eq(false, vim.bo[bufnr].modeline)
  eq(true, vim.b[bufnr].lookout_safe)
end

---The floating windows open now.
---@return integer[]
local function floats()
  return vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative ~= ""
  end, vim.api.nvim_list_wins())
end

---Closes every float open now, raising on one that will not close.
local function close_floats()
  for _, win in ipairs(floats()) do
    vim.api.nvim_win_close(win, true)
  end
end

---Runs `body`, then closes every float it left, failed or not: world's reset keeps the current window,
---which must not be a float. A float that will not close does not hide `body`'s own failure.
---@param body fun()
local function with_floats_closed(body)
  local ok, e = xpcall(body, debug.traceback)
  for _, win in ipairs(floats()) do
    pcall(vim.api.nvim_win_close, win, true)
  end
  if not ok then
    error(e, 0)
  end
end

describe("owner: shell/safe_buf", function()
  it("the modeline detector sees an unprotected buffer", function()
    -- The positive control of every `modeline_applied` check: a plain buffer, 'modeline' on, fed
    -- HOSTILE, takes both its modelines once provoked. A broken provoke or detector fails here instead
    -- of letting every eq(false, modeline_applied(...)) pass vacuously.
    local plain = vim.api.nvim_create_buf(false, false)
    vim.b[plain].lookout_test_control = true
    vim.api.nvim_buf_set_lines(plain, 0, -1, false, HOSTILE)
    eq(true, vim.bo[plain].modeline, "precondition: a plain buffer keeps 'modeline' on")
    eq(false, modeline_applied(plain), "precondition: nothing applied before Neovim processed the modelines")
    provoke_modelines(plain)
    eq(3, vim.bo[plain].tabstop, "the top modeline applied")
    eq(77, vim.bo[plain].textwidth, "the bottom modeline applied")
    eq(true, modeline_applied(plain))
    vim.api.nvim_buf_delete(plain, { force = true })
  end)

  it("a scratch buffer shows HOSTILE clean, modelines unapplied", function()
    local b = safe_buf.create({ kind = "scratch", name = "lookout://safe_display/scratch" }).bufnr
    assert_safe_display(b)
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  it("an acwrite buffer shows HOSTILE clean, modelines unapplied", function()
    local b = safe_buf.create({ kind = "acwrite", name = "lookout://safe_display/acwrite" }).bufnr
    assert_safe_display(b)
    vim.api.nvim_buf_delete(b, { force = true })
  end)

  it("a float shows HOSTILE clean, modelines unapplied", function()
    local made = safe_buf.create({ kind = "scratch", float = { relative = "editor", row = 1, col = 1, width = 40, height = 5 } })
    assert_safe_display(made.bufnr)
    close_floats()
  end)

  it("a buffer loaded by name shows no modeline its loader would apply", function()
    local group = vim.api.nvim_create_augroup("safe_display_scheme", { clear = true })
    vim.api.nvim_create_autocmd("BufReadCmd", {
      group = group,
      pattern = "lookoutdisplay://*",
      callback = function(ev)
        vim.api.nvim_buf_call(ev.buf, function()
          vim.cmd("setlocal buftype=nowrite")
        end)
        vim.fn.setbufline(ev.buf, 1, { HOSTILE[1], "body", HOSTILE[#HOSTILE] })
        vim.cmd("doautocmd BufReadPost")
      end,
    })
    local b = safe_buf.load_named("lookoutdisplay://object")
    eq(false, modeline_applied(b))
    provoke_modelines(b)
    eq(false, modeline_applied(b))
    eq(nil, unsafe_reason(b))
    vim.api.nvim_buf_delete(b, { force = true })
    vim.api.nvim_del_augroup_by_id(group)
  end)

  it("refuses to put HOSTILE in a buffer it did not make or load", function()
    local plain = vim.api.nvim_create_buf(false, true)
    vim.b[plain].lookout_test_control = true
    eq(false, (pcall(safe_buf.set_lines, plain, 0, -1, HOSTILE)))
    eq({ "" }, vim.api.nvim_buf_get_lines(plain, 0, -1, false))
    vim.api.nvim_buf_delete(plain, { force = true })
  end)
end)

-- Sibling rows ---------------------------------------------------------------------------------------------------

local CONFIG = require("lookout.core.config").parse({}).value

---A string carrying every kind of control character HOSTILE does, for one-line fields.
local HOSTILE_TEXT = "refactor \27[31mauth\27[0m\r\nnext\0line \127\194\155csi\7"

---Asserts the screen rule for a buffer lookout made and showed: nothing unclean in its lines or in
---`marks`, no HOSTILE modeline applied once Neovim was made to process them, modelines off, safe.
---@param bufnr integer
---@param marks table[]?
local function assert_clean_buffer(bufnr, marks)
  provoke_modelines(bufnr)
  eq({}, screen_offences(bufnr, marks))
  eq(false, modeline_applied(bufnr), "a HOSTILE modeline was applied")
  eq(false, vim.bo[bufnr].modeline)
  eq(true, vim.b[bufnr].lookout_safe)
end

---@param win integer
---@return string
local function title_of(win)
  local title = vim.api.nvim_win_get_config(win).title
  if type(title) == "table" then
    return table.concat(vim.tbl_map(function(c)
      return c[1]
    end, title))
  end
  return title or ""
end

---The open float whose title contains `needle`, or nil.
---@param needle string
---@return integer?
local function float_titled(needle)
  return vim.iter(floats()):find(function(w)
    return title_of(w):find(needle, 1, true) ~= nil
  end)
end

local function settle(ms)
  vim.wait(ms, function()
    return false
  end, 10)
end

-- The hostile overlay: a PR whose title, author and version of the lines are hostile, loaded by the real
-- Overlay orchestrator over a fake Session (one fresh index) and a fake HunkCache (answering at once),
-- drawing through the real overlay_view onto a file buffer.

local PATH = "src/hostile.lua"
local SHA = ("a"):rep(40)
local REPO = { host = "github.com", owner = "lookout", name = "display" }

local FILE_LINES = {}
for i = 1, 12 do
  FILE_LINES[i] = ("local l%02d = %d"):format(i, i)
end

---PR #142 rewriting lines 2-3 into HOSTILE, titled and authored with HOSTILE_TEXT.
---@type lookout.PrSummary
local HOSTILE_PR = {
  number = 142,
  title = HOSTILE_TEXT,
  author = { kind = "user", login = "al\27[1mice\7" },
  is_draft = false,
  head_ref = "feature/\27]0;evil\7",
  head_oid = ("b"):rep(40),
  base_ref = "main",
  updated_at = 1765411200 - 2 * 86400,
  review_requested = false,
  viewer_is_author = false,
  files = { { path = PATH, additions = #HOSTILE, deletions = 2 } },
  files_truncated = false,
}

---@type lookout.PrHunks
local HOSTILE_HUNKS = {
  merge_base = SHA,
  diff = {
    path = PATH,
    status = "M",
    binary = false,
    hunks = {
      {
        old_start = 2,
        old_count = 2,
        new_start = 2,
        new_count = #HOSTILE,
        old_lines = { FILE_LINES[2], FILE_LINES[3] },
        new_lines = HOSTILE,
      },
    },
  },
  base_lines = FILE_LINES,
}

---A file buffer holding FILE_LINES, current in the current window, and the Overlay loaded on it. The
---labels state is the world's, as it is the wiring's (CT-2 rev 8): `show_labels(on)` sets it and tells
---the Overlay through labels_changed.
---@return { overlay: lookout.OverlayOrchestrator, buf: integer, marks: table[], show_labels: fun(on: boolean) }
local function hostile_overlay()
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, world.tmpdir("display") .. "/" .. PATH)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, FILE_LINES)
  vim.api.nvim_win_set_buf(0, buf)
  local session = {}
  function session:index_state()
    return { kind = "fresh", index = { prs = { HOSTILE_PR }, total_open = 1, shown = 1 }, at = 0, tried_at = 0 }
  end
  function session:facts()
    return {
      head = { kind = "branch", name = "main", oid = SHA },
      default_branch = "main",
      github = { reason = "origin", repo = REPO, fetch = { kind = "remote", remote = "origin" } },
    }
  end
  function session:on_refreshed()
    return function() end
  end
  local cache = {}
  function cache:hunks(_, _, cb)
    cb({ ok = true, value = HOSTILE_HUNKS })
  end
  local labels = CONFIG.virt_text
  local overlay = require("lookout.orchestrator.overlay").new(session, cache, {
    view = require("lookout.shell.overlay_view"),
    labels = function()
      return labels
    end,
    snapshot = function(bufnr)
      return {
        bufnr = bufnr,
        path = PATH,
        lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
        changedtick = vim.api.nvim_buf_get_changedtick(bufnr),
      }
    end,
    config = CONFIG,
    now = function()
      return 1765411200
    end,
    log = function() end,
  })
  local _, marks = record_extmarks(function()
    overlay:buf_enter(buf)
  end)
  return {
    overlay = overlay,
    buf = buf,
    marks = marks,
    show_labels = function(on)
      labels = on
      overlay:labels_changed()
    end,
  }
end

---The virt-text records of `marks` in the overlay's namespace: its labels.
---@param marks { ns: string, virt_text: table? }[]
---@return { ns: string, virt_text: table }[]
local function overlay_labels(marks)
  return vim.tbl_filter(function(m)
    return m.ns == "lookout.overlay" and m.virt_text ~= nil
  end, marks)
end

---The text of a label record's chunks, joined.
---@param mark { virt_text: table }
---@return string
local function label_text(mark)
  return table.concat(vim.tbl_map(function(c)
    return c[1]
  end, mark.virt_text))
end

describe("sibling: shell/overlay_view", function()
  it("a hostile PR's signs and labels reach the file buffer clean", function()
    local w = hostile_overlay()
    local labels = overlay_labels(w.marks)
    eq(1, #labels, "the overlay labelled the PR's region")
    truthy(label_text(labels[1]):find("refactor", 1, true), "the label names the PR")
    eq({}, screen_offences(w.buf, w.marks))
    eq(FILE_LINES, vim.api.nvim_buf_get_lines(w.buf, 0, -1, false), "the overlay leaves the file's lines alone")
  end)

  it("labels shown again after hiding them reach the screen clean", function()
    local w = hostile_overlay()
    local _, hidden = record_extmarks(function()
      w.show_labels(false)
    end)
    eq({}, overlay_labels(hidden), "labels_changed with the labels off draws no label")
    local _, shown = record_extmarks(function()
      w.show_labels(true)
    end)
    local labels = overlay_labels(shown)
    eq(1, #labels, "labels_changed with the labels on draws the PR's label again")
    truthy(label_text(labels[1]):find("refactor", 1, true), "the label names the PR")
    eq({}, screen_offences(w.buf, shown))
  end)
end)

describe("sibling: shell/peek", function()
  local function peek_view()
    return require("lookout.shell.peek").new({ config = CONFIG, open_review = function() end })
  end

  it("the peek float shows a hostile PR's version of the lines and its title clean, modelines unapplied", function()
    local w = hostile_overlay()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    local _, marks = record_extmarks(function()
      peek_view().show(PATH, function(i)
        return w.overlay:peek(w.buf, 2, i)
      end)
    end)
    local win = truthy(float_titled("#142 refactor"), "the peek float is open")
    local buf = vim.api.nvim_win_get_buf(win)
    truthy(#vim.api.nvim_buf_get_lines(buf, 0, -1, false) > #HOSTILE, "the float shows the PR's lines and mine")
    assert_clean_buffer(buf, marks)
    eq({}, float_offences(win))
  end)

  it("the blame float shows a hostile PR and a hostile commit clean, modelines unapplied", function()
    local view = peek_view()
    local answers = {
      {
        kind = "pr",
        commit = SHA,
        pr = { number = 7, title = HOSTILE_TEXT, author = { kind = "user", login = "mal\27lory" }, base_ref = "ma\rin", state = { kind = "merged", at = 0 } },
      },
      { kind = "commit", commit = SHA, summary = HOSTILE[1] .. HOSTILE_TEXT, git_author = HOSTILE[#HOSTILE] .. "\0" },
    }
    for _, answer in ipairs(answers) do
      local _, marks = record_extmarks(function()
        view.blame(answer, REPO)
      end)
      local win = truthy(floats()[1], "the blame float is open: " .. answer.kind)
      eq(1, #floats(), "one float at a time")
      assert_clean_buffer(vim.api.nvim_win_get_buf(win), marks)
      eq({}, float_offences(win))
    end
  end)
end)

describe("sibling: shell/picker", function()
  it("without telescope, vim.ui.select's labels and prompt and the preview float are clean, modelines unapplied", function()
    local w = hostile_overlay()
    local answers = {}
    local _, marks = record_extmarks(function()
      require("lookout.shell.picker").new(function() end).pick(w.overlay:touching(w.buf), { header = HOSTILE_TEXT }, function(e)
        answers[#answers + 1] = e
      end)
    end)
    local sel = truthy(world.selects()[1], "vim.ui.select was called")
    local offences = {}
    for _, s in ipairs(vim.list_extend({ sel.opts.prompt }, vim.tbl_map(sel.opts.format_item, sel.items))) do
      if has_control(s) then
        offences[#offences + 1] = s
      end
    end
    eq({}, offences)
    eq(1, #sel.items, "the PR is offered")
    local win = truthy(float_titled("lookout preview"), "the preview float is open")
    local buf = vim.api.nvim_win_get_buf(win)
    truthy(vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1]:find("refactor", 1, true), "the preview names the PR")
    assert_clean_buffer(buf, marks)
    eq({}, float_offences(win))
    sel.cancel()
    eq(nil, float_titled("lookout preview"), "the preview closed with the pick")
  end)
end)

---Keys typed into telescope's prompt in Insert mode ("x" ends Insert mode, so "A" re-enters it).
---@param lhs string
local function prompt_keys(lhs)
  vim.api.nvim_feedkeys("", "x", false)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("A" .. lhs, true, false, true), "mx", false)
end

---Runs `body` on a 200x50 screen (telescope hides its previewer below 120 columns), its buffers
---another plugin's (`with_foreign_buffers`); then, failed or not, closes every float, leaves Insert
---mode and restores the screen size.
---@param body fun()
local function with_telescope(body)
  local columns, lines = vim.o.columns, vim.o.lines
  vim.o.columns, vim.o.lines = 200, 50
  local ok, e = pcall(with_floats_closed, function()
    with_foreign_buffers(body)
  end)
  vim.cmd("stopinsert")
  vim.o.columns, vim.o.lines = columns, lines
  if not ok then
    error(e, 0)
  end
end

describe("sibling: shell/picker_telescope", function()
  local TELESCOPE = { "plenary.nvim", "telescope.nvim" }

  it("the prompt title, the results and the preview buffer are clean, modelines unapplied", function()
    with_telescope(function()
      local w = hostile_overlay()
      world.use_deps(TELESCOPE)
      require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
      local _, marks = record_extmarks(function()
        require("lookout.shell.picker").new(function() end).pick(w.overlay:touching(w.buf), { header = HOSTILE_TEXT }, function() end)
      end)
      local prompt = await(function()
        return vim.iter(vim.api.nvim_list_bufs()):find(function(b)
          return vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt"
        end)
      end, nil, "the telescope prompt")
      local tp = require("telescope.actions.state").get_current_picker(prompt)
      local preview = await(function()
        local pw = tp.preview_win
        local b = pw and vim.api.nvim_win_is_valid(pw) and vim.api.nvim_win_get_buf(pw)
        return b and vim.b[b].lookout_safe and b
      end, nil, "the entry's preview")
      eq(false, has_control(tp.prompt_title), ("prompt title %q"):format(tp.prompt_title))
      local results = vim.api.nvim_buf_get_lines(tp.results_bufnr, 0, -1, false)
      truthy(table.concat(results, "\n"):find("refactor", 1, true), "the results list the PR")
      eq({}, screen_offences(tp.results_bufnr))
      truthy(#vim.api.nvim_buf_get_lines(preview, 0, -1, false) > #HOSTILE, "the preview shows the PR's hunk")
      assert_clean_buffer(preview, marks)
      prompt_keys("<C-c>")
      await(function()
        return #floats() == 0
      end, nil, "telescope to close")
      settle(50)
    end)
  end)
end)

describe("sibling: shell/log_view", function()
  it("hostile log entries are shown clean, modelines in the first and last rows unapplied", function()
    local function entry(op, argv)
      return { at = 1765411200, op = op, argv_summary = argv, ms = 12, timeout_ms = 10000, outcome = "failed", error_kind = HOSTILE_TEXT }
    end
    local entries = { entry("git\27[2J", HOSTILE[1]) }
    for i = 2, #HOSTILE - 1 do
      entries[#entries + 1] = entry(HOSTILE_TEXT, HOSTILE[i])
    end
    entries[#entries + 1] = entry("gh\r", HOSTILE[#HOSTILE])
    local view, marks = record_extmarks(function()
      return require("lookout.shell.log_view").open(entries, CONFIG, {})
    end)
    eq(#entries, vim.api.nvim_buf_line_count(view.bufnr), "one row per entry")
    assert_clean_buffer(view.bufnr, marks)
    eq({}, float_offences(view.win))
  end)
end)

describe("sibling: shell/help_view", function()
  it("hostile help lines are shown clean, modelines unapplied", function()
    local view, marks = record_extmarks(function()
      return require("lookout.shell.help_view").open(HOSTILE, CONFIG)
    end)
    eq(#HOSTILE, vim.api.nvim_buf_line_count(view.bufnr))
    assert_clean_buffer(view.bufnr, marks)
    eq({}, float_offences(view.win))
  end)
end)

describe("sibling: shell/tab", function()
  it("a hostile panel and label are shown clean, modelines unapplied", function()
    local tab = require("lookout.shell.tab")
    local page = tab.open()
    local _, marks = record_extmarks(function()
      tab.draw_panel(page, vim.tbl_map(function(l)
        return { text = l, spans = { { col = 0, end_col = 4, hl = "Title" } }, action = { kind = "file", path = PATH } }
      end, HOSTILE), 1)
      tab.set_label(page, HOSTILE_TEXT)
    end)
    local win, buf = tab.panel(page)
    eq(#HOSTILE, vim.api.nvim_buf_line_count(buf))
    assert_clean_buffer(buf, marks)
    eq(false, has_control(tab.label(page)), ("label %q"):format(tab.label(page)))
    local statusline = vim.api.nvim_get_option_value("statusline", { scope = "local", win = win })
    eq(false, has_control(statusline), ("status line %q"):format(statusline))
  end)
end)

describe("sibling: shell/file_pane (and shell/object_buf)", function()
  local OBJECTS = { repo_key = "github.com/lookout/display", common_dir = "/tmp/lookout-safe-display-git" }

  ---An object file whose head is HOSTILE and whose base is HOSTILE, each line prefixed, so every line
  ---differs: the inline render shows every base line as a deleted virtual line.
  ---@return lookout.PaneFile
  local function hostile_file()
    local base = vim.tbl_map(function(l)
      return "old " .. l
    end, HOSTILE)
    return {
      kind = "object",
      path = PATH,
      sha = SHA,
      lines = HOSTILE,
      base_lines = base,
      render = require("lookout.core.inline").render(base, HOSTILE),
    }
  end

  it("inline: the object buffer's head and the base's virtual lines are clean, modelines unapplied", function()
    local page = require("lookout.shell.tab").open()
    local pane = require("lookout.shell.file_pane").new(OBJECTS)
    local shown, marks = record_extmarks(function()
      return pane:show_file(page, hostile_file(), "inline")
    end)
    truthy(vim.iter(marks):any(function(m)
      return m.virt_lines ~= nil
    end), "the base's lines were drawn as virtual lines")
    eq(#HOSTILE, vim.api.nvim_buf_line_count(shown.head))
    assert_clean_buffer(shown.head, marks)
  end)

  it("split: the base buffer is clean, modelines unapplied", function()
    local page = require("lookout.shell.tab").open()
    local pane = require("lookout.shell.file_pane").new(OBJECTS)
    local shown, marks = record_extmarks(function()
      return pane:show_file(page, hostile_file(), "split")
    end)
    local base = truthy(shown.base, "the split shows the base")
    eq(#HOSTILE, vim.api.nvim_buf_line_count(base))
    assert_clean_buffer(base, marks)
    assert_clean_buffer(shown.head, marks)
  end)
end)

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

-- The review tab through setup: a hostile PR #142 in a copy of the CT-5 review world, opened with
-- `:Review 142`, so the real orchestrator/review draws through wiring/review's view (shell/tab,
-- shell/file_pane, shell/object_buf) what the stand-in gh and git hand it.
describe("sibling: the review tab through setup (shell/tab, shell/file_pane, shell/object_buf)", function()
  local rw = require("acceptance.support.review_world")

  local HOSTILE_PATH = "src/hostile.lua"
  ---A commit subject (git keeps no NUL in a message, and ends it at the first line break).
  local HOSTILE_SUBJECT = "hostile \27[31mcommit\27[0m \127\194\155csi bell\7"

  ---Unfolds the panel section whose collapsed header matches `name`, and waits for its first line.
  local function unfold(name, first)
    rw.focus_panel("^▸ " .. name)
    press("<CR>")
    await(function()
      return rw.find(rw.panel_lines(), first, 1) ~= nil
    end, nil, "the " .. name .. " section unfolded")
  end

  -- The author stays a real login: lookout's parser refuses a malformed one, so no hostile login is shown.
  it("a hostile PR's title, body, commit and file reach the panel, the label and the pane clean, modelines unapplied", function()
    local w = rw.new()
    local pr = w:pr()
    pr.title = HOSTILE_TEXT
    pr.body = table.concat(HOSTILE, "\n")
    w:push({ [HOSTILE_PATH] = HOSTILE_NO_NUL }, HOSTILE_SUBJECT)
    w:serve()
    w:enter()
    local tab_view = require("lookout.shell.tab")
    local page, head
    local _, marks = record_extmarks(function()
      require("lookout").setup(w:setup_opts())
      vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
      await(function()
        return rw.panel() ~= nil and rw.file(rw.panel_lines(), HOSTILE_PATH) ~= nil
      end, 2 * world.WAIT_MS, "the review panel listing " .. HOSTILE_PATH)
      page = vim.api.nvim_get_current_tabpage()
      unfold("Description", "set ts=3")
      unfold("Commits", "hostile")
      rw.focus_file(HOSTILE_PATH)
      press("<CR>")
      head = await(function()
        local _, buf = rw.pane()
        return buf
          and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. HOSTILE_PATH)
          and vim.api.nvim_buf_line_count(buf) == #HOSTILE_NO_NUL
          and buf
      end, nil, "the pane to show " .. HOSTILE_PATH)
    end)
    local panel_win, panel = rw.panel(page)
    local shown = table.concat(rw.panel_lines(page), "\n")
    truthy(shown:find("refactor", 1, true), "the panel's header names the PR")
    truthy(shown:find("set ts=3", 1, true), "the panel shows the PR's body")
    truthy(shown:find("commit", 1, true), "the panel lists the hostile commit")
    assert_clean_buffer(assert(panel), marks)
    eq(true, rw.is_safe(head), "the pane's head is a lookout buffer")
    assert_clean_buffer(head, marks)
    local label = tab_view.label(page) or ""
    truthy(label ~= "", "the tab carries the review's label")
    eq(false, has_control(label), ("label %q"):format(label))
    local statusline = vim.api.nvim_get_option_value("statusline", { scope = "local", win = panel_win })
    eq(false, has_control(statusline), ("status line %q"):format(statusline))
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
  end)

  ---An open PR of the index, in GitHub's shape, titled HOSTILE_TEXT and its number. Its head is #142's
  ---base (a commit the origin holds); `requested` names whose review it requests. Its file's path is a
  ---plain one: lookout's parser takes no path holding a control character, so none is shown.
  ---@param w review_world.World
  ---@param p { number: integer, author: string, updated: integer, requested: string? }
  local function index_node(w, p)
    local request = p.requested and { requestedReviewer = { __typename = "User", login = p.requested } } or nil
    return {
      number = p.number,
      title = ("%s %d"):format(HOSTILE_TEXT, p.number),
      url = ("%s/pull/%d"):format(rw.URL, p.number),
      isDraft = false,
      state = "OPEN",
      author = { login = p.author },
      viewerDidAuthor = p.author == rw.VIEWER,
      reviewRequests = { nodes = request and { request } or {} },
      viewerLatestReviewRequest = p.requested == rw.VIEWER and request or vim.NIL,
      headRefName = ("pick/%d"):format(p.number),
      headRefOid = w:pr().base,
      baseRefName = "main",
      baseRefOid = w:pr().base,
      updatedAt = os.date("!%Y-%m-%dT%H:%M:%SZ", 1765497600 + p.updated),
      files = {
        totalCount = 1,
        pageInfo = { hasNextPage = false, endCursor = vim.NIL },
        nodes = { { path = "src/user.lua", additions = 1, deletions = 1, changeType = "MODIFIED" } },
      },
    }
  end

  it("AS-023: :Review pick lists hostile PRs requesting my review first, then mine, then the rest; the select and its preview are clean", function()
    local w = rw.new()
    -- GitHub's index order: updated, newest first
    local prs = {
      { number = 401, author = "erin", updated = 900 },
      { number = 402, author = rw.VIEWER, updated = 800 },
      { number = 403, author = "dave", updated = 700, requested = rw.VIEWER },
      { number = 404, author = "frank", updated = 600, requested = "zoe" },
      { number = 405, author = "grace", updated = 500, requested = rw.VIEWER },
      { number = 406, author = rw.VIEWER, updated = 400 },
    }
    local nodes = vim.tbl_map(function(p)
      return index_node(w, p)
    end, prs)
    w:serve({
      responses = {
        [rw.OPS.index] = {
          {
            stdout = { data = { repository = { pullRequests = { totalCount = #nodes, pageInfo = { hasNextPage = false, endCursor = vim.NIL }, nodes = nodes } } } },
            repeats = true,
          },
        },
      },
    })
    w:enter()
    local sel
    local _, marks = record_extmarks(function()
      require("lookout").setup(w:setup_opts())
      vim.api.nvim_cmd({ cmd = "Review", args = { "pick" } }, {})
      sel = await(function()
        return world.selects()[1]
      end, 2 * world.WAIT_MS, "the pick's vim.ui.select")
    end)
    local labels = vim.tbl_map(sel.opts.format_item, sel.items)
    eq({ 403, 405, 402, 406, 401, 404 }, vim.tbl_map(function(label)
      return tonumber(label:match("#(%d+)"))
    end, labels), "review requested from me, then mine, then the rest, each newest first")
    local offences = vim.tbl_filter(has_control, vim.list_extend({ sel.opts.prompt or "" }, labels))
    eq({}, offences)
    truthy(labels[1]:find("refactor", 1, true), "the label names the PR")
    local win = truthy(float_titled("lookout preview"), "the preview float is open")
    local buf = vim.api.nvim_win_get_buf(win)
    truthy(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):find("user.lua", 1, true), "the preview lists the files")
    assert_clean_buffer(buf, marks)
    eq({}, float_offences(win))
    sel.cancel()
    eq(nil, float_titled("lookout preview"), "the preview closed with the pick")
  end)
end)

-- The comment views (CT-6, CT-7) and the start picker (CT-9), driven directly with HOSTILE ----------------------

---A lookout scratch buffer of three lines in the current window, for a float to open under its line 2.
---@return lookout.ComposerAnchor
local function anchor_window()
  local host = safe_buf.create({ kind = "scratch" }).bufnr
  safe_buf.set_lines(host, 0, -1, { "one", "two", "three" })
  vim.api.nvim_win_set_buf(0, host)
  return { win = vim.api.nvim_get_current_win(), line = 2 }
end

---Asserts every float open now is clean: its buffer (`assert_clean_buffer`), title and footer.
---@param marks table[]
---@param n integer   the floats expected
local function assert_clean_floats(marks, n)
  local open = floats()
  eq(n, #open, "the floats open")
  for _, win in ipairs(open) do
    assert_clean_buffer(vim.api.nvim_win_get_buf(win), marks)
    eq({}, float_offences(win))
  end
end

---A thread on lines 2-3 of `path`, its author's login hostile and its one comment `lines`.
---@param lines string[]
---@param path string
---@return lookout.Thread
local function hostile_thread(lines, path)
  return {
    id = "PRRT_hostile",
    path = path,
    anchor = { kind = "lines", side = "RIGHT", range = { first = 2, last = 3 } },
    resolved = false,
    comments = {
      { id = "c1", database_id = 1, author = { kind = "user", login = "al\27[1mice\7" }, body = table.concat(lines, "\n"), created_at = 1, url = "u1" },
    },
  }
end

describe("sibling: shell/thread_view", function()
  local threads = require("lookout.core.threads")

  local function view()
    return require("lookout.shell.thread_view").new({ config = CONFIG, markdown = threads.markdown, notify = function() end })
  end

  local NO_EVENTS = { send = function() end, toggle_resolved = function() end, discard = function() end }

  it("the conversation and a refused reply restored in the reply area are clean, titles too, modelines unapplied", function()
    with_floats_closed(function()
      local t = hostile_thread(HOSTILE, HOSTILE_TEXT)
      local model = { thread = t, markdown = threads.markdown(t), reply = { kind = "restore", text = table.concat(HOSTILE, "\n") } }
      local _, marks = record_extmarks(function()
        view().show(vim.api.nvim_get_current_tabpage(), model, NO_EVENTS)
      end)
      assert_clean_floats(marks, 2)
      local conversation = truthy(float_titled("open"), "the conversation float")
      truthy(table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(conversation), 0, -1, false), "\n"):find("bell", 1, true), "it shows the comment")
      eq(#HOSTILE, vim.api.nvim_buf_line_count(vim.api.nvim_get_current_buf()), "the reply area holds the refused reply")
    end)
  end)

  it("the peek float of hostile threads (no NUL) and its title are clean, modelines unapplied", function()
    with_floats_closed(function()
      local at = anchor_window()
      local _, marks = record_extmarks(function()
        local path = HOSTILE_NO_NUL[2]
        view().peek({ hostile_thread(HOSTILE_NO_NUL, path), hostile_thread(HOSTILE_NO_NUL, path) }, at)
      end)
      assert_clean_floats(marks, 1)
      truthy(title_of(floats()[1]):find("2 threads", 1, true), "the title counts the threads")
    end)
  end)

  it("the peek float of a thread whose text and path hold NUL opens, and it and its title are clean, modelines unapplied", function()
    with_floats_closed(function()
      local at = anchor_window()
      local _, marks = record_extmarks(function()
        view().peek({ hostile_thread(HOSTILE, HOSTILE_TEXT) }, at)
      end)
      assert_clean_floats(marks, 1)
      local shown = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(floats()[1]), 0, -1, false), "\n")
      truthy(shown:find("nul", 1, true) and shown:find("byte", 1, true), "the NUL line is shown:\n" .. shown)
      truthy(title_of(floats()[1]):find("refactor", 1, true), "the title names the path: " .. title_of(floats()[1]))
    end)
  end)
end)

describe("sibling: shell/composer", function()
  it("a composer titled HOSTILE_TEXT, showing HOSTILE code and holding HOSTILE, is clean, modelines unapplied", function()
    with_floats_closed(function()
      local at = anchor_window()
      local draft = { kind = "range", id = "d1", path = PATH, side = "RIGHT", commit = SHA, range = { first = 1, last = 5 }, snapshot = vim.list_slice(HOSTILE, 1, 5), body = table.concat(HOSTILE, "\n") }
      local model = { draft = draft, title = HOSTILE_TEXT, code = vim.list_slice(HOSTILE, 5, 9), lines = HOSTILE }
      local _, marks = record_extmarks(function()
        require("lookout.shell.composer").new(CONFIG).open(model, at, { save = function() end, keep = function() end, discard = function() end })
      end)
      truthy(vim.iter(marks):any(function(m)
        return m.ns == "lookout.composer" and m.virt_lines ~= nil
      end), "the code was drawn as virtual lines")
      assert_clean_floats(marks, 1)
      eq(#HOSTILE, vim.api.nvim_buf_line_count(vim.api.nvim_win_get_buf(floats()[1])), "the composer holds the text")
    end)
  end)
end)

describe("sibling: shell/submit_view", function()
  it("drafts with hostile bodies and code, inline and into the body, are clean in the summary and editor, modelines unapplied", function()
    with_floats_closed(function()
      local submit = require("lookout.core.submit")
      local target = {
        kind = "open_pr",
        mode = { kind = "snapshot" },
        pr = { number = 142, title = HOSTILE_TEXT, body = "", author = { kind = "user", login = "alice" }, url = "u", is_draft = false, base_ref = "main", base_oid = SHA, head_ref = "f", head_oid = SHA, viewer_is_author = false, checks = "passing", updated_at = 0 },
      }
      local body = table.concat(HOSTILE, "\n")
      local model = {
        pr = 142,
        events = submit.allowed_events(target, "bob"),
        inline = {
          { kind = "line", id = "d1", path = PATH, side = "RIGHT", commit = SHA, line = 2, snapshot = { HOSTILE[2] }, body = HOSTILE[2] .. "\n" .. body },
          { kind = "file", id = "d2", path = PATH, side = "RIGHT", commit = SHA, body = HOSTILE_TEXT },
        },
        to_body = {
          { kind = "range", id = "d3", path = PATH, side = "LEFT", commit = SHA, range = { first = 1, last = #HOSTILE }, snapshot = HOSTILE, body = HOSTILE[7] },
        },
      }
      local _, marks = record_extmarks(function()
        require("lookout.shell.submit_view").new(CONFIG).open(vim.api.nvim_get_current_tabpage(), model, { confirm = function() end, cancel = function() end })
      end)
      assert_clean_floats(marks, 2)
      local summary = truthy(float_titled("submit review"), "the summary float")
      local text = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(summary), 0, -1, false), "\n")
      truthy(text:find("red", 1, true) and text:find("    > ", 1, true), "it lists the drafts and quotes their code:\n" .. text)
    end)
  end)
end)

---Merges whose subject is HOSTILE_TEXT, newest first.
---@type lookout.RecentMerge[]
local HOSTILE_MERGES = {
  { merge = ("d"):rep(40), from = ("e"):rep(40), subject = HOSTILE_TEXT, at = 1765411200 },
  { merge = ("f"):rep(40), from = ("d"):rep(40), subject = HOSTILE[2] .. HOSTILE[7], at = 1765411100 },
}

describe("sibling: shell/start_picker", function()
  it("without telescope, vim.ui.select's labels and prompt are clean", function()
    local answers = {}
    require("lookout.shell.start_picker").new(function() end).choose(HOSTILE_MERGES, function(m)
      answers[#answers + 1] = { merge = m }
    end)
    local sel = truthy(world.selects()[1], "vim.ui.select was called")
    local shown = vim.list_extend({ sel.opts.prompt }, vim.tbl_map(sel.opts.format_item, sel.items))
    eq({}, vim.tbl_filter(has_control, shown))
    eq(#HOSTILE_MERGES, #sel.items, "every merge is offered")
    truthy(shown[2]:find("refactor", 1, true), "the label shows the subject: " .. shown[2])
    sel.cancel()
    eq({ {} }, answers, "dismissed: answered once, with no merge")
  end)

  it("with telescope, the prompt title and the results lines are clean", function()
    with_telescope(function()
      world.use_deps({ "plenary.nvim", "telescope.nvim" })
      require("telescope").setup({ defaults = { sorting_strategy = "ascending" } })
      require("lookout.shell.start_picker").new(function() end).choose(HOSTILE_MERGES, function() end)
      local prompt = await(function()
        return vim.iter(vim.api.nvim_list_bufs()):find(function(b)
          return vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt"
        end)
      end, nil, "the telescope prompt")
      local tp = require("telescope.actions.state").get_current_picker(prompt)
      local results = await(function()
        local shown = vim.api.nvim_buf_get_lines(tp.results_bufnr, 0, -1, false)
        return table.concat(shown, "\n"):find("refactor", 1, true) and shown
      end, nil, "the results listing the merges")
      eq(false, has_control(tp.prompt_title), ("prompt title %q"):format(tp.prompt_title))
      eq({}, vim.tbl_filter(has_control, results))
      prompt_keys("<C-c>")
      await(function()
        return #floats() == 0
      end, nil, "telescope to close")
      settle(50)
    end)
  end)
end)

-- Through setup: the comments of a hostile PR #142 in a copy of the CT-5 review world, the stand-in gh
-- serving a thread whose comment is HOSTILE on a file holding HOSTILE; fugitive's object buffer of that
-- file and :GBrowse in it; blame-to-PR of a PR titled HOSTILE_TEXT, in fugitive's blame buffer and
-- without fugitive; and the first catch-up's start choice over a merge with a hostile subject.
describe("sibling: the comment views, object_buf and start_picker through setup", function()
  local rw = require("acceptance.support.review_world")
  local cw = require("acceptance.support.comments_world")

  ---HOSTILE as a file's content, without its NUL line (git takes a file holding NUL for binary), with
  ---two plain lines before the bottom modeline. `c` and `S` act on a plain line in the first row and on
  ---the hostile lines (CONTROL_LINE, CONTROL_RANGE) in their own row.
  local HOSTILE_FILE = vim.list_extend(vim.list_slice(HOSTILE_NO_NUL, 1, #HOSTILE_NO_NUL - 1), { "local plain = 1", "local also = 2", HOSTILE[#HOSTILE] })
  local PLAIN = #HOSTILE_FILE - 2
  ---"bell\7 tab\tkept": a line holding a control character, without the thread on line 2.
  local CONTROL_LINE = 7
  ---Lines 3-7 (an OSC link, CR, DEL, C1 controls, a bell): each holds a control character.
  local CONTROL_RANGE = { 3, 7 }
  local HOSTILE_PATH = "src/hostile.lua"
  ---A merge commit's subject (git keeps no NUL in a message, and ends the subject at a line break).
  local MERGE_SUBJECT = "merge \27[31mhostile\27[0m \127\194\155csi bell\7"
  ---A draft's text: HOSTILE behind a hostile first line, which the panel and the submit view show.
  local DRAFT_TEXT = vim.list_extend({ "draft " .. HOSTILE[2] }, HOSTILE)

  ---The extmark records `fn` made (record_extmarks).
  ---@param fn fun()
  ---@return table[]
  local function recorded(fn)
    local _, marks = record_extmarks(fn)
    return marks
  end

  ---The world for #142, its head holding HOSTILE_FILE and a thread on its line 2 whose comment is
  ---HOSTILE, its NUL line too; served, entered.
  ---@return review_world.World
  local function hostile_world()
    local w = rw.new()
    w:push({ [HOSTILE_PATH] = HOSTILE_FILE }, "hostile file")
    w:pr().threads = {
      {
        id = "PRRT_hostile",
        path = HOSTILE_PATH,
        line = 2,
        resolved = false,
        author = "alice",
        body = table.concat(HOSTILE, "\n"),
        database_id = 4242,
        url = rw.URL .. "/pull/142#discussion_r4242",
      },
    }
    w:serve()
    w:enter()
    return w
  end

  ---`:Review 142` through setup; waits for the panel to list HOSTILE_PATH and its thread, then opens
  ---the file in the pane. Answers the pane's window.
  ---@param w review_world.World
  ---@return integer
  local function open_hostile_file(w)
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
    await(function()
      local lines = rw.panel() and rw.panel_lines()
      return lines and rw.file(lines, HOSTILE_PATH) ~= nil and rw.find(lines, "hostile%.lua:2") ~= nil
    end, 2 * world.WAIT_MS, "the review panel listing " .. HOSTILE_PATH .. " and its thread")
    rw.focus_file(HOSTILE_PATH)
    press("<CR>")
    return await(function()
      local win, buf = rw.pane()
      return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. HOSTILE_PATH) and vim.api.nvim_buf_line_count(buf) == #HOSTILE_FILE and win
    end, nil, "the pane to show " .. HOSTILE_PATH)
  end

  ---Waits for the composer a key opened (an editable lookout float holding the cursor).
  local function composer()
    await(function()
      return rw.in_float() and cw.editing() ~= nil
    end, nil, "the composer float")
    return vim.api.nvim_get_current_win()
  end

  it("a hostile thread, file and draft reach the peek, the thread view, the composers, the panel and the submit view clean", function()
    local w = hostile_world()
    local pane, marks ---@type integer, table[]
    marks = recorded(function()
      pane = open_hostile_file(w)
      cw.wait_signs(pane, { 2 }) -- the hostile thread placed before K asks for it
      rw.focus(pane, 2)
      press("K")
      await(function()
        return rw.float_with("bell") ~= nil
      end, nil, "K's peek float")
    end)
    assert_clean_floats(marks, 1)
    local _, pane_buf = rw.pane()
    assert_clean_buffer(assert(pane_buf), marks)
    close_floats()

    -- The panel's thread entry, and the thread view <CR> opens on it.
    marks = recorded(function()
      rw.focus_panel("hostile%.lua:2")
      press("<CR>")
      await(function()
        return cw.editing() ~= nil and cw.conversation("bell") ~= nil
      end, nil, "the thread view")
    end)
    assert_clean_floats(marks, 2)
    press("<Esc>q")
    await(function()
      return #floats() == 0
    end, nil, "the thread view closed")

    -- c: the line's code over the composer; the text set to DRAFT_TEXT and saved.
    marks = recorded(function()
      rw.focus(pane, PLAIN)
      press("c")
      composer()
    end)
    truthy(vim.iter(marks):any(function(m)
      return m.virt_lines ~= nil
    end), "the line's code is drawn")
    assert_clean_floats(marks, 1)
    vim.api.nvim_buf_set_lines(0, 0, -1, false, DRAFT_TEXT) -- pasted text
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    await(function()
      return #cw.drafts(w) == 1
    end, nil, "the hostile draft stored")

    -- S: the composer prefilled with the line itself.
    marks = recorded(function()
      rw.focus(pane, PLAIN + 1)
      press("S")
      composer()
    end)
    truthy(rw.find(rw.buf_lines(vim.api.nvim_get_current_buf()), "^```suggestion$"), "prefilled as a suggestion")
    assert_clean_floats(marks, 1)
    vim.api.nvim_cmd({ cmd = "quit", bang = true }, {})
    await(function()
      return #floats() == 0
    end, nil, "the suggestion discarded")

    -- The Pending entry of the hostile draft, and the submit view `s` opens on it.
    local page = vim.api.nvim_get_current_tabpage()
    await(function()
      local lines = rw.panel_lines(page)
      return rw.find(lines, "^Pending  1 draft$") ~= nil and rw.find(lines, ("hostile%%.lua:%d  draft title"):format(PLAIN)) ~= nil
    end, nil, "the draft pending in the panel")
    local _, panel = rw.panel(page)
    assert_clean_buffer(assert(panel))
    marks = recorded(function()
      rw.focus(assert(rw.panel(page)), 1)
      press("s")
      await(function()
        return float_titled("submit review") ~= nil and cw.editing() ~= nil
      end, nil, "the submit view")
    end)
    assert_clean_floats(marks, 2)
    local summary = table.concat(rw.buf_lines(vim.api.nvim_win_get_buf(assert(float_titled("submit review")))), "\n")
    truthy(summary:find("draft title", 1, true), "the summary lists the draft:\n" .. summary)
    close_floats()
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
  end)

  it("c on a line and on a range holding control characters opens a composer showing that code sanitized, clean; the draft keeps git's code", function()
    local w = hostile_world()
    local pane = open_hostile_file(w)
    local text = require("lookout.core.text")

    -- c on CONTROL_LINE: the composer's code is the line as the object buffer shows it.
    local marks = recorded(function()
      rw.focus(pane, CONTROL_LINE)
      press("c")
      composer()
    end)
    assert_clean_floats(marks, 1)
    eq({ text.sanitize(HOSTILE_FILE[CONTROL_LINE]) }, cw.composer_code(vim.api.nvim_get_current_win()), "the line's code, sanitized")
    vim.api.nvim_cmd({ cmd = "quit", bang = true }, {})
    await(function()
      return #floats() == 0
    end, nil, "the line's composer discarded")

    -- c on CONTROL_RANGE: every line of it holds a control character; saved, the draft quotes git's lines.
    local first, last = CONTROL_RANGE[1], CONTROL_RANGE[2]
    marks = recorded(function()
      rw.focus(pane, first)
      press("V" .. ("j"):rep(last - first) .. "c")
      composer()
    end)
    assert_clean_floats(marks, 1)
    local raw = vim.list_slice(HOSTILE_FILE, first, last)
    eq(vim.tbl_map(text.sanitize, raw), cw.composer_code(vim.api.nvim_get_current_win()), "the range's code, sanitized")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "on hostile code" })
    vim.api.nvim_cmd({ cmd = "write" }, {})
    vim.api.nvim_cmd({ cmd = "close" }, {})
    local drafts = await(function()
      local list = cw.drafts(w)
      return #list == 1 and list
    end, nil, "the range draft stored")
    eq({ first = first, last = last }, drafts[1].range, "anchored on the range")
    -- git's lines, not the sanitized ones: escapes, DEL, C1 and the bell kept; a CRLF ends a line.
    local read = vim.tbl_map(function(l)
      return (l:gsub("\r$", ""))
    end, raw)
    eq(read, drafts[1].snapshot, "the draft keeps git's code (FR-105)")
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
  end)

  it("with fugitive, the pane's head is fugitive's buffer of the hostile file: lookout-safe, modelines off and unapplied", function()
    local w = hostile_world()
    world.use_deps({ "vim-fugitive" })
    open_hostile_file(w)
    local _, head = rw.pane()
    head = assert(head)
    truthy(vim.startswith(vim.api.nvim_buf_get_name(head), "fugitive://"), "fugitive's object: " .. vim.api.nvim_buf_get_name(head))
    eq(HOSTILE_FILE, rw.buf_lines(head), "fugitive's read of the hostile blob")
    eq(nil, unsafe_reason(head))
    eq(false, modeline_applied(head), "a HOSTILE modeline applied while it loaded")
    provoke_modelines(head)
    eq(false, modeline_applied(head), "a HOSTILE modeline applied")
  end)

  it("with fugitive, :Review close wipes the object buffer, and reopening the file loads it lookout-safe with modelines off again", function()
    local w = hostile_world()
    world.use_deps({ "vim-fugitive" })
    open_hostile_file(w)
    local _, first = rw.pane()
    first = assert(first)
    local name = vim.api.nvim_buf_get_name(first)
    truthy(vim.startswith(name, "fugitive://"), "fugitive's object: " .. name)
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
    await(function()
      return not vim.api.nvim_buf_is_valid(first)
    end, nil, "the object buffer wiped once no window shows it")
    eq(0, vim.fn.bufexists(name), "no buffer keeps the object's name with its protections dropped")

    open_hostile_file(w)
    local _, again = rw.pane()
    again = assert(again)
    eq(name, vim.api.nvim_buf_get_name(again), "the same object, read again")
    eq(HOSTILE_FILE, rw.buf_lines(again), "fugitive's read of the hostile blob")
    eq(nil, unsafe_reason(again))
    eq(false, modeline_applied(again), "a HOSTILE modeline applied while it reloaded")
    provoke_modelines(again)
    eq(false, modeline_applied(again), "a HOSTILE modeline applied")
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
  end)

  it("AS-074: with fugitive, :GBrowse in fugitive's object buffer of the hostile file browses the head's blob and leaves the buffer lookout-safe, modelines off and unapplied", function()
    local w = hostile_world()
    world.use_deps({ "vim-fugitive" })
    local seen = {}
    vim.g.fugitive_browse_handlers = {
      function(opts) -- a provider (rhubarb) stand-in: records what :GBrowse hands it
        seen[#seen + 1] = { opts.commit, opts.path, opts.type }
        return ("%s/blob/%s/%s"):format(rw.URL, opts.commit, opts.path)
      end,
    }
    local unregister
    unregister = after_each_check(function()
      vim.g.fugitive_browse_handlers = nil
      unregister()
    end)
    local pane = open_hostile_file(w)
    local head = vim.api.nvim_win_get_buf(pane)
    truthy(vim.startswith(vim.api.nvim_buf_get_name(head), "fugitive://"), "fugitive's object: " .. vim.api.nvim_buf_get_name(head))
    vim.api.nvim_set_current_win(pane)
    vim.api.nvim_cmd({ cmd = "GBrowse", bang = true, range = { 1, #HOSTILE_FILE } }, { output = true })
    eq({ { w:pr().head, HOSTILE_PATH, "blob" } }, seen, "fugitive browses the head's blob of the hostile file")
    eq(HOSTILE_FILE, rw.buf_lines(head), "fugitive's read of the hostile blob, unchanged")
    eq(nil, unsafe_reason(head))
    eq(false, modeline_applied(head), "a HOSTILE modeline applied while :GBrowse ran")
    provoke_modelines(head)
    eq(false, modeline_applied(head), "a HOSTILE modeline applied")
    vim.api.nvim_cmd({ cmd = "Review", args = { "close" } }, {})
  end)

  ---GitHub's commit -> PRs answer for every commit: PR #120, merged into main, titled HOSTILE_TEXT. The
  ---author stays a real login: lookout's parser refuses a malformed one.
  local HOSTILE_COMMIT_PRS = {
    {
      stdout = {
        data = {
          repository = {
            object = {
              associatedPullRequests = {
                nodes = {
                  {
                    number = 120,
                    title = HOSTILE_TEXT,
                    url = rw.URL .. "/pull/120",
                    state = "MERGED",
                    merged = true,
                    mergedAt = "2025-12-11T23:00:00Z",
                    isDraft = false,
                    author = { login = "carol" },
                    baseRefName = "main",
                    headRefName = "pr-120",
                  },
                },
              },
            },
          },
        },
      },
      repeats = true,
    },
  }

  ---The current tab's window whose buffer is fugitive's blame (filetype fugitiveblame), or nil.
  ---@return integer?
  local function blame_window()
    return vim.iter(vim.api.nvim_tabpage_list_wins(0)):find(function(win)
      return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "fugitiveblame"
    end)
  end

  for _, row in ipairs({
    { id = "AS-075", where = "fugitive's blame buffer", fugitive = true },
    { id = "AS-076", where = "the file itself, without fugitive", fugitive = false },
  }) do
    it(row.id .. ": <leader>rb on a line of " .. row.where .. " shows a PR titled HOSTILE_TEXT clean in the peek float, modelines unapplied", function()
      local w = rw.new()
      w:serve({ responses = { [rw.OPS.commit_prs] = HOSTILE_COMMIT_PRS } })
      w:enter()
      if row.fugitive then
        world.use_deps({ "vim-fugitive" })
      else
        eq(0, vim.fn.exists(":Git"), "precondition: fugitive is not installed")
      end
      require("lookout").setup(w:setup_opts())
      vim.api.nvim_cmd({ cmd = "edit", args = { w:path("src/auth.lua") } }, {})
      local win = vim.api.nvim_get_current_win()
      if row.fugitive then
        vim.api.nvim_cmd({ cmd = "Git", args = { "blame" } }, {})
        win = await(blame_window, nil, "fugitive's blame window")
        -- fugitive's own `:Git blame` buffer, opened by this test: another plugin's buffer, not one lookout
        -- makes. lookout's guarantee here is the peek float it shows, which stays judged.
        vim.b[vim.api.nvim_win_get_buf(win)].lookout_test_foreign = true
      end
      rw.focus(win, 40)
      await(function()
        local m = vim.fn.maparg("<leader>rb", "n", false, true)
        return type(m.desc) == "string" and vim.startswith(m.desc:lower(), "lookout")
      end, nil, "lookout's <leader>rb in this buffer")
      local float
      local marks = recorded(function()
        press("<leader>rb")
        float = await(function()
          return rw.float_with("#120")
        end, 2 * world.WAIT_MS, "PR #120 in the peek float")
      end)
      truthy(table.concat(float.lines, "\n"):find("refactor", 1, true), "the float shows the PR's title:\n" .. table.concat(float.lines, "\n"))
      eq(true, float.safe, "the peek float is lookout's")
      assert_clean_floats(marks, 1)
      close_floats()
    end)
  end

  it("the first :Review on main lists a merge with a hostile subject clean in vim.ui.select", function()
    local w = rw.new()
    local r = w.repo
    r:checkout("hostile", { create = true })
    r:commit({ ["src/hostile.txt"] = "x\n" }, "a change")
    r:checkout("main")
    r:git({ "merge", "-q", "--no-ff", "--no-edit", "-m", MERGE_SUBJECT, "hostile" })
    r:push("main")
    truthy(r:query({ "log", "-1", "--format=%s", "main" }):find("\27", 1, true), "git kept the subject's escape")
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = {} }, {})
    local sel = await(function()
      return world.selects()[1]
    end, 2 * world.WAIT_MS, "the start-point choice")
    local shown = vim.list_extend({ sel.opts.prompt or "" }, vim.tbl_map(sel.opts.format_item, sel.items))
    eq({}, vim.tbl_filter(has_control, shown))
    truthy(vim.iter(shown):any(function(s)
      return s:find("hostile", 1, true) ~= nil and s:find("bell", 1, true) ~= nil
    end), "the hostile merge is offered:\n" .. table.concat(shown, "\n"))
    sel.cancel()
  end)
end)

describe("catch-all: static", function()
  it("recognises each way of creating a buffer or writing its text, and nothing else", function()
    for _, hit in ipairs({
      "local b = vim.api.nvim_create_buf(false, true)",
      "api.nvim_buf_set_lines(b, 0, -1, false, lines)",
      'vim.api["nvim_buf_set_text"](b, 0, 0, 0, 0, t)',
      "vim.fn.setbufline(b, 1, 'x')",
      "vim.fn.appendbufline(b, 0, l)",
      "local b = vim.fn.bufadd(name)",
    }) do
      eq(1, #screen_writes(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({
      "-- nvim_create_buf in a comment",
      "--[[ nvim_buf_set_lines\n in a long comment ]]",
      "safe_buf.set_lines(b, 0, -1, lines)",
      "vim.api.nvim_buf_get_lines(b, 0, -1, false)",
      "local nvim_buf_set_lines_count = 1",
    }) do
      eq({}, screen_writes(miss), "false alarm: " .. miss)
    end
  end)

  it("nvim_create_buf, nvim_buf_set_lines, nvim_buf_set_text and their vim.fn doors appear only in " .. OWNER, function()
    local files = shipped_lua()
    truthy(vim.tbl_contains(files, OWNER), "the scan did not find " .. OWNER)
    truthy(#screen_writes(read(OWNER)) > 0, OWNER .. " no longer writes buffers")
    local offenders = {}
    for _, rel in ipairs(files) do
      if rel ~= OWNER then
        for _, hit in ipairs(screen_writes(read(rel))) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)

  it("recognises a virt_text or virt_lines value that is not a safe_buf call, and nothing else", function()
    for _, hit in ipairs({
      '{ virt_text = { { "x", "Hl" } } }',
      "opts.virt_lines = lines",
      '{ ["virt_text"] = chunks }',
      "{ virt_lines=render.virt_lines }",
    }) do
      eq(1, #unsafe_virt(hit), "missed: " .. hit)
    end
    for _, ok in ipairs({
      "{ virt_text = safe_buf.chunks(parts) }",
      "{ virt_lines = safe_buf.virt_lines(lines, 'DiffDelete'), virt_lines_above = true }",
      "if o.virt_text == nil then end",
      'virt_text_pos = "eol"',
      "-- virt_text = raw",
    }) do
      eq({}, unsafe_virt(ok), "false alarm: " .. ok)
    end
  end)

  it("every virt_text = / virt_lines = in lua/lookout/shell/ takes a safe_buf. call", function()
    local offenders = {}
    for _, rel in ipairs(shipped_lua()) do
      if vim.startswith(rel, "lua/lookout/shell/") then
        for _, hit in ipairs(unsafe_virt(read(rel))) do
          offenders[#offenders + 1] = rel .. " " .. hit
        end
      end
    end
    eq({}, offenders)
  end)
end)

describe("catch-all: dynamic", function()
  it("flags a non-file buffer made without safe_buf, also one wiped before the check", function()
    local stop = track(false)
    local kept = vim.api.nvim_create_buf(false, false)
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.b[kept].lookout_test_control = true
    vim.b[scratch].lookout_test_control = true
    vim.api.nvim_buf_delete(scratch, { force = true })
    local offences = stop()
    eq(2, #offences, vim.inspect(offences))
    truthy(table.concat(offences, "\n"):find("b:lookout_safe is not true", 1, true), vim.inspect(offences))
    vim.api.nvim_buf_delete(kept, { force = true })
  end)

  it("passes a file buffer and safe_buf's buffers", function()
    local stop = track(false)
    local file = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_name(file, ROOT .. "/README.md")
    local scratch = safe_buf.create({ kind = "scratch" }).bufnr
    local acwrite = safe_buf.create({ kind = "acwrite", name = "lookout://safe_display/dynamic" }).bufnr
    vim.api.nvim_buf_delete(scratch, { force = true })
    eq({}, stop())
    vim.api.nvim_buf_delete(file, { force = true })
    vim.api.nvim_buf_delete(acwrite, { force = true })
  end)

  it("excuses only buffers code under tests/deps creates, and only while with_foreign_buffers runs", function()
    local from_deps = assert(load("local b = vim.api.nvim_create_buf(false, true)\nreturn b", "@" .. DEPS .. "fake.nvim/lua/fake.lua"))
    local stop = track(true)
    local foreign, mine
    with_foreign_buffers(function()
      foreign = from_deps()
      mine = vim.api.nvim_create_buf(false, true)
    end)
    local outside = from_deps()
    local offences = stop()
    eq(true, vim.b[foreign].lookout_test_foreign, "a plugin's buffer is marked foreign")
    eq(nil, vim.b[mine].lookout_test_foreign, "this spec's buffer is not")
    eq(nil, vim.b[outside].lookout_test_foreign, "nothing is marked once with_foreign_buffers returned")
    eq(2, #offences, vim.inspect(offences))
    for _, b in ipairs({ foreign, mine, outside }) do
      vim.b[b].lookout_test_control = true -- judged above; the testcase's own watch skips them
      vim.api.nvim_buf_delete(b, { force = true })
    end
  end)
end)
