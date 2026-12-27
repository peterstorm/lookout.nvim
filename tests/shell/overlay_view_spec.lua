-- shell/overlay_view: the overlay on screen (FR-003, FR-004, FR-005, FR-011). Real buffers, windows and
-- extmarks: one sign per (line, PR) in its kind's glyph and lookout.OverlaySignHl, one label per region
-- through safe_buf, labels toggled without touching the signs, only changed extmarks redrawn, ]p/[p
-- region jumps that follow edits, and the highlight groups the signs and labels are drawn in.

local overlay_view = require("lookout.shell.overlay_view")

local GLYPH = { exact = "▍", nearby = "┆", insert = "⌄" }

---A buffer of `n` lines ("line 1" ...) shown in the current window; kept when another replaces it there.
---@param n integer
---@return integer bufnr
local function file_buffer(n)
  vim.cmd("enew!")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].bufhidden = "hide"
  local lines = {}
  for i = 1, n do
    lines[i] = "line " .. i
  end
  vim.api.nvim_buf_set_lines(buf, 0, -1, true, lines)
  return buf
end

---@param buf integer
local function wipe(buf)
  if vim.api.nvim_buf_is_valid(buf) then
    vim.api.nvim_buf_delete(buf, { force = true })
  end
end

---Every extmark of the namespaces whose name starts with "lookout", as { id, line, details }.
---@param buf integer
---@return { id: integer, line: integer, details: table }[]
local function lookout_extmarks(buf)
  local out = {}
  for name, ns in pairs(vim.api.nvim_get_namespaces()) do
    if name:find("^lookout") then
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
        out[#out + 1] = { id = name .. "#" .. m[1], line = m[2] + 1, details = m[4] }
      end
    end
  end
  return out
end

---The signs on screen, sorted: "line:glyph:group".
---@param buf integer
---@return string[]
local function signs(buf)
  local out = {}
  for _, m in ipairs(lookout_extmarks(buf)) do
    local d = m.details
    if d.sign_hl_group or d.sign_text then
      out[#out + 1] = ("%d:%s:%s"):format(m.line, vim.trim(d.sign_text or ""), d.sign_hl_group or "")
    end
  end
  table.sort(out)
  return out
end

---The labels on screen, sorted: "line:text" (each extmark's virt_text chunks joined).
---@param buf integer
---@return string[]
local function labels(buf)
  local out = {}
  for _, m in ipairs(lookout_extmarks(buf)) do
    if m.details.virt_text then
      local text = table.concat(vim.tbl_map(function(c)
        return c[1]
      end, m.details.virt_text))
      out[#out + 1] = ("%d:%s"):format(m.line, text)
    end
  end
  table.sort(out)
  return out
end

---The ids of every lookout extmark in `buf` whose details satisfy `pick` (all when nil), as a set.
---@param buf integer
---@param pick (fun(details: table): boolean)?
---@return table<string, true>
local function ids(buf, pick)
  local out = {}
  for _, m in ipairs(lookout_extmarks(buf)) do
    if not pick or pick(m.details) then
      out[m.id] = true
    end
  end
  return out
end

local function is_sign(d)
  return d.sign_hl_group ~= nil
end

---@param a table<string, true>
---@param b table<string, true>
---@return integer
local function count_missing(a, b)
  local n = 0
  for k in pairs(a) do
    if not b[k] then
      n = n + 1
    end
  end
  return n
end

local function sign_of(line, kind, style)
  local hl = "LookoutOverlay" .. kind:gsub("^%l", string.upper) .. style:gsub("^%l", string.upper)
  return ("%d:%s:%s"):format(line, GLYPH[kind], hl)
end

-- Two regions: lines 2-3 (#142 exact, #151 nearby on line 3) and line 6 (#160's insert).
local OV = {
  marks = {
    { line = 2, kind = "exact", pr = 142, style = "open" },
    { line = 3, kind = "exact", pr = 142, style = "open" },
    { line = 3, kind = "nearby", pr = 151, style = "draft" },
    { line = 6, kind = "insert", pr = 160, style = "mine" },
  },
  labels = {
    { line = 2, text = "#142 alice · refactor auth +1", pr = 142 },
    { line = 6, text = "#160 adds 12 lines", pr = 160 },
  },
  regions = { { first = 2, last = 3, prs = { 142, 151 } }, { first = 6, last = 6, prs = { 160 } } },
}

local OV_SIGNS = {
  sign_of(2, "exact", "open"),
  sign_of(3, "exact", "open"),
  sign_of(3, "nearby", "draft"),
  sign_of(6, "insert", "mine"),
}
table.sort(OV_SIGNS)
local OV_LABELS = { "2:#142 alice · refactor auth +1", "6:#160 adds 12 lines" }

local display = require("support.display")

---A control character other than `\t`: C0, DEL, or a UTF-8 C1 (U+0080..U+009F).
---@param s string
---@return boolean
local function has_control(s)
  return display.has_control(s, { tab = true })
end

describe("overlay_view.draw", function()
  it("draws one sign per line and PR in the kind's glyph and the kind-and-style group, in a lookout namespace", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    eq(OV_SIGNS, signs(buf))
    wipe(buf)
  end)

  it("FR-004: draws each label at the end of its line, as virt text with no sign", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    eq(OV_LABELS, labels(buf))
    for _, m in ipairs(lookout_extmarks(buf)) do
      if m.details.virt_text then
        eq(nil, m.details.sign_hl_group, "a label carries no sign")
        eq("eol", m.details.virt_text_pos)
      end
    end
    wipe(buf)
  end)

  it("sanitizes a label's text through safe_buf: no control character but \\t reaches the screen", function()
    local buf = file_buffer(4)
    local hostile = {
      marks = { { line = 1, kind = "exact", pr = 7, style = "open" } },
      labels = { { line = 1, text = "#7 eve · \27[31mred\r\0\194\133x\tok", pr = 7 } },
      regions = { { first = 1, last = 1, prs = { 7 } } },
    }
    overlay_view.draw(buf, hostile, { virt_text = true })
    local got = labels(buf)
    eq(1, #got)
    truthy(not has_control(got[1]), ("control character left in %q"):format(got[1]))
    truthy(got[1]:find("red", 1, true) and got[1]:find("\tok", 1, true), "the printable text and \\t are kept")
    wipe(buf)
  end)

  it("FR-005: with virt_text off draws the signs and no label", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = false })
    eq(OV_SIGNS, signs(buf))
    eq({}, labels(buf))
    wipe(buf)
  end)

  it("AS-009: toggling virt_text off removes only the labels and keeps every sign extmark; on again restores them", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    local sign_ids = ids(buf, is_sign)
    overlay_view.draw(buf, OV, { virt_text = false })
    eq({}, labels(buf))
    eq(sign_ids, ids(buf, is_sign), "the sign extmarks stay as they were")
    overlay_view.draw(buf, OV, { virt_text = true })
    eq(OV_LABELS, labels(buf))
    eq(sign_ids, ids(buf, is_sign), "the sign extmarks stay as they were")
    wipe(buf)
  end)

  it("redrawing the same overlay changes no extmark", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    local before = ids(buf)
    overlay_view.draw(buf, vim.deepcopy(OV), { virt_text = true })
    eq(before, ids(buf))
    wipe(buf)
  end)

  it("redraws only the extmarks that changed: one moved mark is one deleted and one created extmark", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    local before = ids(buf)
    local moved = vim.deepcopy(OV)
    moved.marks[4] = { line = 7, kind = "insert", pr = 160, style = "mine" }
    overlay_view.draw(buf, moved, { virt_text = true })
    local after = ids(buf)
    eq(1, count_missing(before, after), "one extmark deleted")
    eq(1, count_missing(after, before), "one extmark created")
    eq(sign_of(7, "insert", "mine"), signs(buf)[4])
    wipe(buf)
  end)

  it("puts every mark back on the overlay's lines after an edit moved the extmarks", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    vim.api.nvim_buf_set_lines(buf, 0, 0, true, { "new 1", "new 2" })
    overlay_view.draw(buf, OV, { virt_text = true })
    eq(OV_SIGNS, signs(buf))
    eq(OV_LABELS, labels(buf))
    wipe(buf)
  end)

  it("removes the marks and labels of a PR that left the overlay", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    overlay_view.draw(buf, {
      marks = { OV.marks[1], OV.marks[2] },
      labels = { { line = 2, text = "#142 alice · refactor auth", pr = 142 } },
      regions = { { first = 2, last = 3, prs = { 142 } } },
    }, { virt_text = true })
    eq({ sign_of(2, "exact", "open"), sign_of(3, "exact", "open") }, signs(buf))
    eq({ "2:#142 alice · refactor auth" }, labels(buf))
    wipe(buf)
  end)

  it("skips marks and labels past the buffer's last line (the buffer shrank since the overlay was built)", function()
    local buf = file_buffer(4)
    overlay_view.draw(buf, OV, { virt_text = true })
    local kept = { sign_of(2, "exact", "open"), sign_of(3, "exact", "open"), sign_of(3, "nearby", "draft") }
    table.sort(kept)
    eq(kept, signs(buf))
    eq({ "2:#142 alice · refactor auth +1" }, labels(buf))
    wipe(buf)
  end)

  it("does nothing on a buffer that no longer exists", function()
    local buf = file_buffer(4)
    wipe(buf)
    overlay_view.draw(buf, OV, { virt_text = true })
    overlay_view.clear(buf)
  end)

  it("draws each buffer's overlay independently", function()
    local a = file_buffer(10)
    local b = file_buffer(10)
    overlay_view.draw(a, OV, { virt_text = true })
    overlay_view.draw(b, { marks = {}, labels = {}, regions = {} }, { virt_text = true })
    eq(OV_SIGNS, signs(a))
    eq({}, signs(b))
    wipe(a)
    wipe(b)
  end)

  it("leaves exactly the last overlay on screen after any sequence of draws and edits, and a redraw of it changes nothing (property)", function()
    local kinds, styles = { "exact", "nearby", "insert" }, { "open", "draft", "mine" }
    local function random_overlay(rand, len)
      local ov = { marks = {}, labels = {}, regions = {} }
      local line = 0
      while true do
        line = line + rand(1, 6)
        local last = line + rand(0, 3)
        if last > len + 2 then
          break
        end
        local prs = {}
        for i = 1, rand(1, 3) do
          local pr = rand(1, 4)
          prs[i] = pr
          local style = styles[rand(1, 3)]
          for l = line, last do
            if rand() < 0.8 then
              ov.marks[#ov.marks + 1] = { line = l, kind = kinds[rand(1, 3)], pr = pr, style = style }
            end
          end
        end
        ov.regions[#ov.regions + 1] = { first = line, last = last, prs = prs }
        ov.labels[#ov.labels + 1] = { line = line, text = ("#%d label %d"):format(prs[1], rand(1, 3)), pr = prs[1] }
        line = last
      end
      return ov
    end
    local function expected(ov, virt_text, len)
      local s, l = {}, {}
      for _, m in ipairs(ov.marks) do
        if m.line <= len then
          s[#s + 1] = sign_of(m.line, m.kind, m.style)
        end
      end
      if virt_text then
        for _, lab in ipairs(ov.labels) do
          if lab.line <= len then
            l[#l + 1] = ("%d:%s"):format(lab.line, lab.text)
          end
        end
      end
      table.sort(s)
      table.sort(l)
      return { signs = s, labels = l }
    end
    local buf = file_buffer(20)
    property(60, function(rand)
      local steps = {}
      for i = 1, rand(1, 5) do
        steps[i] = { ov = random_overlay(rand, 20), virt_text = rand() < 0.6, edit = rand(0, 2), at = rand(0, 15) }
      end
      return steps
    end, function(steps)
      vim.api.nvim_buf_set_lines(buf, 0, -1, true, vim.fn["repeat"]({ "x" }, 20))
      overlay_view.clear(buf)
      local last
      for _, step in ipairs(steps) do
        if step.edit == 1 then
          vim.api.nvim_buf_set_lines(buf, step.at, step.at, true, { "inserted" })
        elseif step.edit == 2 then
          vim.api.nvim_buf_set_lines(buf, step.at, step.at + 1, true, {})
        end
        overlay_view.draw(buf, step.ov, { virt_text = step.virt_text })
        last = step
      end
      local len = vim.api.nvim_buf_line_count(buf)
      eq(expected(last.ov, last.virt_text, len), { signs = signs(buf), labels = labels(buf) })
      local before = ids(buf)
      overlay_view.draw(buf, last.ov, { virt_text = last.virt_text })
      eq(before, ids(buf), "a redraw of the same overlay changes no extmark")
    end)
    wipe(buf)
  end)
end)

describe("overlay_view.clear", function()
  it("removes every sign, label and region of the buffer: ]p then stays put", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, OV, { virt_text = true })
    overlay_view.clear(buf)
    eq({}, lookout_extmarks(buf))
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    eq(nil, overlay_view.jump(0, 1))
    eq(1, vim.api.nvim_win_get_cursor(0)[1])
    wipe(buf)
  end)
end)

-- Region navigation (FR-011) --------------------------------------------------------------------------------------

-- Three regions: 4-5, 8 and 12-14.
local NAV = {
  marks = {
    { line = 4, kind = "exact", pr = 1, style = "open" },
    { line = 5, kind = "exact", pr = 1, style = "open" },
    { line = 8, kind = "nearby", pr = 2, style = "open" },
    { line = 12, kind = "exact", pr = 3, style = "draft" },
    { line = 13, kind = "exact", pr = 3, style = "draft" },
    { line = 14, kind = "exact", pr = 3, style = "draft" },
  },
  labels = {
    { line = 4, text = "#1 a · one", pr = 1 },
    { line = 8, text = "#2 b · two", pr = 2 },
    { line = 12, text = "#3 c · three", pr = 3 },
  },
  regions = {
    { first = 4, last = 5, prs = { 1 } },
    { first = 8, last = 8, prs = { 2 } },
    { first = 12, last = 14, prs = { 3 } },
  },
}

---Draws NAV in a 20-line buffer in the current window, with the cursor on `line`.
---@param line integer
---@param virt_text boolean?
---@return integer buf
local function nav_buffer(line, virt_text)
  local buf = file_buffer(20)
  overlay_view.draw(buf, NAV, { virt_text = virt_text ~= false })
  vim.api.nvim_win_set_cursor(0, { line, 0 })
  return buf
end

local function cursor_line()
  return vim.api.nvim_win_get_cursor(0)[1]
end

describe("overlay_view.jump", function()
  it("AS-011: forward from above the first region visits each region's first line in file order, then stays", function()
    local buf = nav_buffer(1)
    for _, line in ipairs({ 4, 8, 12 }) do
      eq(line, overlay_view.jump(0, 1))
      eq(line, cursor_line())
    end
    eq(nil, overlay_view.jump(0, 1), "no region ahead")
    eq(12, cursor_line(), "the cursor stays")
    wipe(buf)
  end)

  it("AS-011: backward from below the last region visits the regions in reverse, then stays", function()
    local buf = nav_buffer(20)
    for _, line in ipairs({ 12, 8, 4 }) do
      eq(line, overlay_view.jump(0, -1))
      eq(line, cursor_line())
    end
    eq(nil, overlay_view.jump(0, -1), "no region behind")
    eq(4, cursor_line(), "the cursor stays")
    wipe(buf)
  end)

  it("FR-011: from inside a region, forward moves on to the next region and backward to the region's first line", function()
    local buf = nav_buffer(13)
    eq(12, overlay_view.jump(0, -1))
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    eq(8, overlay_view.jump(0, 1))
    wipe(buf)
  end)

  it("moves count regions at once, stopping at the last one there is", function()
    local buf = nav_buffer(1)
    eq(8, overlay_view.jump(0, 1, 2))
    eq(12, overlay_view.jump(0, 1, 5))
    eq(4, overlay_view.jump(0, -1, 9))
    wipe(buf)
  end)

  it("moves to the region's first line at column 0, from any column", function()
    local buf = nav_buffer(1)
    vim.api.nvim_win_set_cursor(0, { 1, 4 })
    overlay_view.jump(0, 1)
    eq({ 4, 0 }, vim.api.nvim_win_get_cursor(0))
    wipe(buf)
  end)

  it("navigates the regions with the labels toggled off", function()
    local buf = nav_buffer(1, false)
    eq(4, overlay_view.jump(0, 1))
    wipe(buf)
  end)

  it("follows edits made since the draw: regions below two inserted lines are two lines further down", function()
    local buf = nav_buffer(1)
    vim.api.nvim_buf_set_lines(buf, 1, 1, true, { "a", "b" })
    eq(6, overlay_view.jump(0, 1))
    eq(10, overlay_view.jump(0, 1))
    wipe(buf)
  end)

  it("FR-011: in a buffer with no region stays put, changes no line and raises nothing", function()
    local buf = file_buffer(10)
    overlay_view.draw(buf, { marks = {}, labels = {}, regions = {} }, { virt_text = true })
    local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, true)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    eq(nil, overlay_view.jump(0, 1))
    eq(nil, overlay_view.jump(0, -1))
    eq(5, cursor_line())
    eq(lines, vim.api.nvim_buf_get_lines(buf, 0, -1, true))
    wipe(buf)
  end)

  it("lands on the nearest region start past the cursor in the jump's direction, and on no other line (property)", function()
    local buf = file_buffer(40)
    property(function(rand)
      local regions, line = {}, 0
      while true do
        line = line + rand(1, 8)
        local last = line + rand(0, 3)
        if last > 40 then
          break
        end
        regions[#regions + 1] = { first = line, last = last, prs = { #regions + 1 } }
        line = last
      end
      return { regions = regions, cursor = rand(1, 40), dir = rand() < 0.5 and 1 or -1 }
    end, function(c)
      overlay_view.draw(buf, { marks = {}, labels = {}, regions = c.regions }, { virt_text = true })
      vim.api.nvim_win_set_cursor(0, { c.cursor, 0 })
      local got = overlay_view.jump(0, c.dir)
      local starts = {}
      for _, r in ipairs(c.regions) do
        starts[r.first] = true
      end
      if got == nil then
        eq(c.cursor, cursor_line(), "the cursor stays when no region lies ahead")
        for first in pairs(starts) do
          truthy((first - c.cursor) * c.dir <= 0, ("region at %d lies ahead of %d"):format(first, c.cursor))
        end
      else
        eq(got, cursor_line())
        truthy(starts[got], ("%d is a region's first line"):format(got))
        truthy((got - c.cursor) * c.dir > 0, "the jump goes the asked way")
        for first in pairs(starts) do
          local between = (first - c.cursor) * c.dir > 0 and (got - first) * c.dir > 0
          truthy(not between, ("region at %d was skipped on the way from %d to %d"):format(first, c.cursor, got))
        end
      end
    end)
    wipe(buf)
  end)
end)

-- Highlights (FR-003) ------------------------------------------------------------------------------------------------

describe("overlay_view.define_highlights", function()
  local KINDS = { "Exact", "Nearby", "Insert" }

  local function clear_groups()
    for _, kind in ipairs(KINDS) do
      for _, style in ipairs({ "Open", "Draft", "Mine" }) do
        vim.api.nvim_set_hl(0, "LookoutOverlay" .. kind .. style, {})
      end
    end
    vim.api.nvim_set_hl(0, "LookoutOverlayLabel", {})
  end

  it("FR-003: defines the nine sign groups, three pairwise-distinct styles per kind, and the label group", function()
    clear_groups()
    overlay_view.define_highlights()
    for _, kind in ipairs(KINDS) do
      local function hl(style)
        local def = vim.api.nvim_get_hl(0, { name = "LookoutOverlay" .. kind .. style })
        truthy(next(def) ~= nil, ("LookoutOverlay%s%s is defined"):format(kind, style))
        return def
      end
      local open, draft, mine = hl("Open"), hl("Draft"), hl("Mine")
      truthy(not vim.deep_equal(open, draft), kind .. ": draft differs from open")
      truthy(not vim.deep_equal(open, mine), kind .. ": mine differs from open")
      truthy(not vim.deep_equal(draft, mine), kind .. ": mine differs from draft")
    end
    truthy(next(vim.api.nvim_get_hl(0, { name = "LookoutOverlayLabel" })) ~= nil, "LookoutOverlayLabel is defined")
  end)

  it("FR-003: draws a draft's exact sign dimmer than an open PR's (a darker foreground)", function()
    clear_groups()
    overlay_view.define_highlights()
    local function brightness(name)
      local fg = assert(vim.api.nvim_get_hl(0, { name = name, link = false }).fg, name .. " has a foreground")
      return math.floor(fg / 65536) + math.floor(fg / 256) % 256 + fg % 256
    end
    truthy(brightness("LookoutOverlayExactDraft") < brightness("LookoutOverlayExactOpen"), "draft is dimmer than open")
    truthy(brightness("LookoutOverlayNearbyOpen") < brightness("LookoutOverlayExactOpen"), "nearby is dimmed")
  end)

  it("keeps a user's own definition of a group (defaults only)", function()
    clear_groups()
    vim.api.nvim_set_hl(0, "LookoutOverlayExactOpen", { fg = 0x123456 })
    overlay_view.define_highlights()
    eq(0x123456, vim.api.nvim_get_hl(0, { name = "LookoutOverlayExactOpen" }).fg)
  end)

  -- Neovim ignores a default link on a group an earlier nvim_set_hl(0, group, {}) emptied, though it
  -- applies default attributes there; the linked groups must come back all the same.
  it("FR-003: links the insert and label groups again after a linked definition was set to {}", function()
    for _, style in ipairs({ "Open", "Draft", "Mine" }) do
      vim.api.nvim_set_hl(0, "LookoutOverlayInsert" .. style, { link = "LookoutOverlayExact" .. style })
    end
    vim.api.nvim_set_hl(0, "LookoutOverlayLabel", { link = "Comment" })
    clear_groups()
    overlay_view.define_highlights()
    for _, style in ipairs({ "Open", "Draft", "Mine" }) do
      eq("LookoutOverlayExact" .. style, vim.api.nvim_get_hl(0, { name = "LookoutOverlayInsert" .. style }).link)
    end
    eq("Comment", vim.api.nvim_get_hl(0, { name = "LookoutOverlayLabel" }).link)
  end)

  -- The :colorscheme re-run path calls define_highlights over groups it already defined.
  it("FR-003: is idempotent: a second call leaves every group, links included, as the first call defined it", function()
    clear_groups()
    overlay_view.define_highlights()
    local names = { "LookoutOverlayLabel" }
    for _, kind in ipairs(KINDS) do
      for _, style in ipairs({ "Open", "Draft", "Mine" }) do
        names[#names + 1] = "LookoutOverlay" .. kind .. style
      end
    end
    local first = {}
    for _, name in ipairs(names) do
      first[name] = vim.api.nvim_get_hl(0, { name = name })
    end
    overlay_view.define_highlights()
    for _, name in ipairs(names) do
      eq(first[name], vim.api.nvim_get_hl(0, { name = name }), name .. " is unchanged by the second call")
    end
    for _, style in ipairs({ "Open", "Draft", "Mine" }) do
      eq("LookoutOverlayExact" .. style, first["LookoutOverlayInsert" .. style].link)
    end
    eq("Comment", first.LookoutOverlayLabel.link)
  end)

  it("keeps a user's own link and a user's own label definition (defaults only)", function()
    clear_groups()
    vim.api.nvim_set_hl(0, "LookoutOverlayInsertOpen", { link = "ErrorMsg" })
    vim.api.nvim_set_hl(0, "LookoutOverlayLabel", { fg = 0x654321 })
    overlay_view.define_highlights()
    eq("ErrorMsg", vim.api.nvim_get_hl(0, { name = "LookoutOverlayInsertOpen" }).link)
    eq(0x654321, vim.api.nvim_get_hl(0, { name = "LookoutOverlayLabel" }).fg)
  end)
end)
