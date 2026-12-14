-- Owned rule (FR-053, SC-001): every line translation through local or head changes uses drift.
-- Owner: lua/lookout/core/drift.lua, the only caller of vim.text.diff / vim.diff.
-- Siblings (one describe each when a row drives them): core/mapping.lua, core/anchor.lua,
-- core/drafts.lua, core/notes.lua, core/inline.lua (pairing, word spans), orchestrator/review.lua (gF),
-- orchestrator/branch_review.lua (viewed marks, notes). Each sibling row drives the SCRIPTS below
-- through its own entry point and checks it agrees with drift.translate_range.
-- Rows here: the owner; core/mapping; core/anchor; core/drafts (place, a line, range and suggestion
-- draft, and through setup: drafts written with the composer on each script's head, a push of its new
-- lines and R in the review panel, AS-045 / AS-046); core/notes (place); core/inline (added and deleted
-- lines, the pairing of a change's lines and their word spans, against drift and drift.word_spans);
-- orchestrator/branch_review (diff, relocations, place, and on_change relocating a note through the
-- drift from the lines it last saw); orchestrator/review (gF, through setup in the CT-5 review world).
-- Not covered: branch_review's viewed marks, which take no translation (a mark names a blob, and Review
-- compares blobs). The catch-all holds each sibling to drift: no file but core/drift.lua reaches
-- vim.text.diff or vim.diff.

local root = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

local function R(first, last)
  return { first = first, last = last }
end

---The shared edit scripts: an old and a new line list, and what drift answers for each range.
local SCRIPTS = {
  {
    name = "untouched",
    old = { "a", "b", "c", "d" },
    new = { "a", "b", "c", "d" },
    cases = {
      { range = R(1, 2), want = { kind = "same", range = R(1, 2) } },
      { range = R(1, 4), want = { kind = "same", range = R(1, 4) } },
    },
  },
  {
    name = "lines inserted above",
    old = { "a", "b", "c", "d" },
    new = { "x", "y", "a", "b", "c", "d" },
    cases = {
      { range = R(1, 1), want = { kind = "moved", range = R(3, 3) } },
      { range = R(2, 3), want = { kind = "moved", range = R(4, 5) } },
    },
  },
  {
    name = "line edited inside",
    old = { "a", "b", "c", "d" },
    new = { "a", "B", "c", "d" },
    cases = {
      { range = R(1, 3), want = { kind = "changed", range = R(1, 3) } },
      { range = R(2, 2), want = { kind = "changed", range = R(2, 2) } },
      { range = R(3, 4), want = { kind = "same", range = R(3, 4) } },
    },
  },
  {
    name = "line inserted inside",
    old = { "a", "b", "c" },
    new = { "a", "x", "b", "c" },
    cases = {
      { range = R(1, 2), want = { kind = "changed", range = R(1, 3) } },
      { range = R(1, 1), want = { kind = "same", range = R(1, 1) } },
      { range = R(2, 3), want = { kind = "moved", range = R(3, 4) } },
    },
  },
  {
    name = "lines deleted",
    old = { "a", "b", "c", "d", "e" },
    new = { "a", "d", "e" },
    cases = {
      { range = R(1, 2), want = { kind = "changed", range = R(1, 1) } },
      { range = R(2, 3), want = { kind = "gone", near = 1 } },
      { range = R(4, 5), want = { kind = "moved", range = R(2, 3) } },
    },
  },
  {
    name = "deleted at the top",
    old = { "a", "b", "c" },
    new = { "b", "c" },
    cases = {
      { range = R(1, 1), want = { kind = "gone", near = 0 } },
      { range = R(2, 3), want = { kind = "moved", range = R(1, 2) } },
    },
  },
  {
    name = "file emptied",
    old = { "a", "b" },
    new = {},
    cases = {
      { range = R(1, 2), want = { kind = "gone", near = 0 } },
    },
  },
}

---Lua files lookout ships, repo-relative.
local function shipped_lua()
  local files = {}
  for _, dir in ipairs({ "lua", "plugin", "ftplugin", "after" }) do
    for _, f in ipairs(vim.fn.globpath(root .. "/" .. dir, "**/*.lua", false, true)) do
      files[#files + 1] = vim.fs.normalize(f):sub(#root + 2)
    end
  end
  table.sort(files)
  return files
end

---Ways to reach Neovim's diff function: vim.diff, or the vim.text module that holds vim.text.diff
---(any use of vim.text counts, so an alias such as `local t = vim.text` cannot hide `t.diff`).
local DIFF_ACCESS = {
  "vim%.text%f[^%w_]",
  "vim%.diff%f[^%w_]",
  "vim%s*%[%s*[\"']diff[\"']",
  "vim%s*%[%s*[\"']text[\"']",
  "[\"']vim%.text[\"']",
}

local function reaches_diff(source)
  for _, pattern in ipairs(DIFF_ACCESS) do
    if source:find(pattern) then
      return true
    end
  end
  return false
end

local function read(rel)
  local fd = assert(io.open(root .. "/" .. rel, "rb"))
  local text = fd:read("*a")
  fd:close()
  return text
end

describe("owner: core/drift", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": drift.translate_range answers each range", function()
      local drift = require("lookout.core.drift")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        eq(case.want, drift.translate_range(d, case.range), vim.inspect(case.range))
      end
    end)
  end
end)

---The PR hunk modifying old lines r of a script.
local function hunk_over(old, r)
  return {
    old_start = r.first,
    old_count = r.last - r.first + 1,
    new_start = r.first,
    new_count = 1,
    old_lines = vim.list_slice(old, r.first, r.last),
    new_lines = { "pr" },
  }
end

describe("sibling: core/mapping", function()
  -- same/moved → exact on the range; changed → nearby on it; gone → nearby on the line the deleted
  -- lines followed, clamped onto line 1. A buffer always has a line, so an emptied file is no case.
  local MAPPED = { same = "exact", moved = "exact", changed = "nearby" }
  for _, script in ipairs(SCRIPTS) do
    if #script.new > 0 then
      it(script.name .. ": map_hunk agrees with drift.translate_range", function()
        local drift = require("lookout.core.drift")
        local mapping = require("lookout.core.mapping")
        local d = drift.compute(script.old, script.new)
        for _, case in ipairs(script.cases) do
          local w = case.want
          local want = MAPPED[w.kind] and { kind = MAPPED[w.kind], range = w.range }
            or { kind = "nearby", range = R(math.max(w.near, 1), math.max(w.near, 1)) }
          eq(want, mapping.map_hunk(hunk_over(script.old, case.range), d), vim.inspect(case.range))
        end
      end)

      it(script.name .. ": a pure addition marks the last line drift puts in place of the line it follows", function()
        local drift = require("lookout.core.drift")
        local mapping = require("lookout.core.mapping")
        local d = drift.compute(script.old, script.new)
        for k = 0, #script.old do
          local addition = { old_start = k, old_count = 0, new_start = k + 1, new_count = 1, old_lines = {}, new_lines = { "pr" } }
          local t = k > 0 and drift.translate_range(d, R(k, k))
          local after = not t and 0 or t.range and t.range.last or t.near
          eq({ kind = "insert", after = after }, mapping.map_hunk(addition, d), "after line " .. k)
        end
      end)
    end
  end
end)

describe("sibling: core/anchor", function()
  local RELOCATED = { same = "anchored", moved = "drifted" }
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": relocate agrees with drift.translate_range", function()
      local drift = require("lookout.core.drift")
      local anchor = require("lookout.core.anchor")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        local w = case.want
        local want = RELOCATED[w.kind] and { kind = RELOCATED[w.kind], range = w.range } or { kind = "outdated" }
        eq(want, anchor.relocate(anchor.capture(script.old, case.range), d), vim.inspect(case.range))
      end
    end)
  end
end)

---Keys through Neovim's input queue, mappings applied.
local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---What anchor relocation makes of a translation (AD-6): same → anchored, moved → drifted, both on the
---range drift gives; any changed or gone line → outdated.
---@param t lookout.Translation
---@return lookout.Relocation
local function relocated(t)
  local kind = ({ same = "anchored", moved = "drifted" })[t.kind]
  return kind and { kind = kind, range = t.range } or { kind = "outdated" }
end

local SHA = ("c"):rep(40)

---A line draft of `kind` on `r` of `old`, written at SHA: `line` and `range` drafts take r as it is, a
---suggestion proposes its own lines back.
---@param kind "line"|"range"|"suggestion"
---@param old string[]
---@param r lookout.LineRange
---@return lookout.LineDraft
local function draft_on(kind, old, r)
  local d = { kind = kind, id = "d1", path = "drift/f.txt", side = "RIGHT", commit = SHA, snapshot = vim.list_slice(old, r.first, r.last), body = "b" }
  if kind == "line" then
    d.line = r.first
  else
    d.range = r
  end
  if kind == "suggestion" then
    d.replacement = vim.list_slice(d.snapshot)
  end
  return d
end

describe("sibling: core/drafts", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": place agrees with drift.translate_range for a comment and a suggestion on each range", function()
      local drift = require("lookout.core.drift")
      local drafts = require("lookout.core.drafts")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        local r = case.range
        local want = relocated(drift.translate_range(d, r))
        eq(relocated(case.want), want, "the script's own answer, " .. vim.inspect(r))
        for _, kind in ipairs({ r.first == r.last and "line" or "range", "suggestion" }) do
          local draft = draft_on(kind, script.old, r)
          eq({ kind = "lines", draft = draft, relocation = want }, drafts.place(draft, { kind = "drift", drift = d }), kind .. " " .. vim.inspect(r))
        end
      end
    end)
  end

  it("a draft written at the loaded head stands on its own lines; one whose drift could not be read is outdated", function()
    local drafts = require("lookout.core.drafts")
    local old = SCRIPTS[1].old
    for _, r in ipairs({ R(1, 1), R(2, 4) }) do
      local draft = draft_on(r.first == r.last and "line" or "range", old, r)
      eq({ kind = "anchored", range = r }, drafts.place(draft, { kind = "head" }).relocation)
      eq({ kind = "outdated" }, drafts.place(draft, { kind = "unreadable" }).relocation)
    end
  end)

  it("place_all hands each line draft the drift of its own side, commit and path", function()
    local drift = require("lookout.core.drift")
    local drafts = require("lookout.core.drafts")
    local script = SCRIPTS[2] -- lines inserted above
    local d = drift.compute(script.old, script.new)
    local line = draft_on("line", script.old, R(1, 1))
    local file = { kind = "file", id = "f1", path = "drift/f.txt", side = "RIGHT", commit = SHA, body = "whole file" }
    local asked = {}
    local placed = drafts.place_all({ line, file }, function(side, commit, path)
      asked[#asked + 1] = { side, commit, path }
      return { kind = "drift", drift = d }
    end)
    eq({ { "RIGHT", SHA, "drift/f.txt" } }, asked, "one drift asked for, the line draft's")
    eq({ kind = "drifted", range = R(3, 3) }, placed[1].relocation)
    eq({ kind = "file", draft = file }, placed[2])
  end)
end)

describe("sibling: core/notes", function()
  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": place agrees with drift.translate_range", function()
      local drift = require("lookout.core.drift")
      local notes = require("lookout.core.notes")
      local d = drift.compute(script.old, script.new)
      for _, case in ipairs(script.cases) do
        local r = case.range
        local note = { kind = "lines", id = "n1", path = "drift/f.txt", rev = { kind = "commit", sha = SHA }, range = r, snapshot = vim.list_slice(script.old, r.first, r.last), body = "b" }
        eq({ kind = "lines", note = note, relocation = relocated(case.want) }, notes.place(note, { kind = "drift", drift = d }), vim.inspect(r))
      end
    end)
  end
end)

---Scripts whose changes rewrite lines in place, so core/inline pairs base and head lines and marks the
---changed words.
local WORD_SCRIPTS = {
  {
    name = "words rewritten in two lines",
    old = { "local a = 1", "local b = 2", "return a + b" },
    new = { "local a = 10", "local bb = 2", "return a + b" },
  },
  {
    name = "more head lines than base lines in a change",
    old = { "x", "call(one)", "y" },
    new = { "x", "call(two)", "call(three)", "y" },
  },
}

describe("sibling: core/inline", function()
  ---What drift answers for base -> head: the head lines no kept base line lands on (added), and the base
  ---lines drift does not keep (deleted), in order.
  local function from_drift(old, new)
    local drift = require("lookout.core.drift")
    local d = drift.compute(old, new)
    local kept, deleted = {}, {}
    for n = 1, #old do
      local t = drift.translate_line(d, n)
      if t.kind == "same" or t.kind == "moved" then
        kept[t.line] = true
      else
        deleted[#deleted + 1] = old[n]
      end
    end
    local added = {}
    for k = 1, #new do
      if not kept[k] then
        added[#added + 1] = k
      end
    end
    return added, deleted
  end

  local scripts = vim.list_extend(vim.list_slice(SCRIPTS), WORD_SCRIPTS)
  for _, script in ipairs(scripts) do
    it(script.name .. ": render's added lines, deleted lines and changed words agree with drift", function()
      local drift = require("lookout.core.drift")
      local inline = require("lookout.core.inline")
      local r = inline.render(script.old, script.new)
      local added, deleted = from_drift(script.old, script.new)
      eq(added, r.added, "the head lines a change brought in")
      local shown = {}
      for _, v in ipairs(r.virt_lines) do
        vim.list_extend(shown, v.lines)
      end
      eq(deleted, shown, "the base lines shown as deleted")
      -- A change's k-th base line pairs with its k-th head line: the deleted lines shown above head line
      -- `above` pair with the added lines from `above` on, and each pair's head words are drift's.
      local is_added = {}
      for _, n in ipairs(r.added) do
        is_added[n] = true
      end
      local words = {}
      for _, v in ipairs(r.virt_lines) do
        for k, base_line in ipairs(v.lines) do
          local line = v.above + k - 1
          if not is_added[line] then
            break
          end
          for _, s in ipairs(drift.word_spans(base_line, script.new[line]).new) do
            words[#words + 1] = { line = line, col = s.col, end_col = s.end_col }
          end
        end
      end
      eq(words, r.words, "each paired head line's changed words")
    end)
  end

  it("the word scripts pair lines and mark words, so the rows above test the pairing", function()
    local inline = require("lookout.core.inline")
    eq({ { line = 1, col = 10, end_col = 12 }, { line = 2, col = 6, end_col = 8 } }, inline.render(WORD_SCRIPTS[1].old, WORD_SCRIPTS[1].new).words)
    eq({ { line = 2, col = 5, end_col = 8 } }, inline.render(WORD_SCRIPTS[2].old, WORD_SCRIPTS[2].new).words)
  end)
end)

describe("sibling: orchestrator/branch_review", function()
  local PATH = "drift/f.txt"
  local result = require("lookout.core.result")

  ---A worktree lines note on `r` of `old`.
  local function note_on(id, old, r)
    return { kind = "lines", id = id, path = PATH, rev = { kind = "worktree" }, range = r, snapshot = vim.list_slice(old, r.first, r.last), body = id }
  end

  ---A review document holding a note on each of the script's ranges, and the notes by id.
  local function doc_of(script)
    local doc, by_id = { notes = {} }, {}
    for i, case in ipairs(script.cases) do
      local id = ("n%d"):format(i)
      by_id[id] = note_on(id, script.old, case.range)
      doc.notes[id] = { rev = "r1", at = 0, deleted = false, value = by_id[id] }
    end
    return doc, by_id
  end

  ---The put_notes drift asks for: each note drift moves, at drift's range, in id order.
  local function moves(script, by_id)
    local drift = require("lookout.core.drift")
    local d = drift.compute(script.old, script.new)
    local out = {}
    for i, case in ipairs(script.cases) do
      local t = drift.translate_range(d, case.range)
      if t.kind == "moved" then
        local id = ("n%d"):format(i)
        out[#out + 1] = { kind = "put_note", note = vim.tbl_extend("force", by_id[id], { range = t.range }) }
      end
    end
    return out
  end

  for _, script in ipairs(SCRIPTS) do
    it(script.name .. ": diff's hunks remove exactly the lines drift does not keep, and add the ones it brings in", function()
      local drift = require("lookout.core.drift")
      local branch_review = require("lookout.orchestrator.branch_review")
      local d = drift.compute(script.old, script.new)
      local kept, removed = {}, {}
      for n = 1, #script.old do
        local t = drift.translate_line(d, n)
        if t.kind == "same" or t.kind == "moved" then
          kept[t.line] = true
        else
          removed[#removed + 1] = script.old[n]
        end
      end
      local brought = {}
      for k = 1, #script.new do
        if not kept[k] then
          brought[#brought + 1] = script.new[k]
        end
      end
      local diff = branch_review.diff(PATH, script.old, script.new)
      local old_lines, new_lines = {}, {}
      for _, h in ipairs(diff.hunks) do
        vim.list_extend(old_lines, h.old_lines)
        vim.list_extend(new_lines, h.new_lines)
        if h.old_count > 0 then
          eq(h.old_lines, vim.list_slice(script.old, h.old_start, h.old_start + h.old_count - 1), "old side numbered")
        end
        if h.new_count > 0 then
          eq(h.new_lines, vim.list_slice(script.new, h.new_start, h.new_start + h.new_count - 1), "new side numbered")
        end
      end
      eq(removed, old_lines)
      eq(brought, new_lines)
    end)

    it(script.name .. ": relocations moves each note drift moves, to drift's range, and no other", function()
      local branch_review = require("lookout.orchestrator.branch_review")
      local doc, by_id = doc_of(script)
      eq(moves(script, by_id), branch_review.relocations(doc, PATH, script.new))
    end)

    it(script.name .. ": on_change, having seen the old lines, relocates notes through the drift to the new ones", function()
      local branch_review = require("lookout.orchestrator.branch_review")
      local objects = {}
      function objects:reads()
        return {
          show = function(_, _, cb)
            cb(result.ok(script.old))
          end,
        }
      end
      local review = branch_review.new(objects)
      local target = { kind = "branch", branch = "feat", base_branch = "main", merge_base = SHA, root = "/r" }
      local doc, by_id = doc_of(script)
      local answers = {}
      for _, lines in ipairs({ script.old, script.new }) do
        review:on_change(target, { bufnr = 1, path = PATH, lines = lines, changedtick = 1 }, doc, function(r)
          answers[#answers + 1] = r
        end)
      end
      eq(2, #answers, "both changes answered")
      eq({ ok = true, value = { diff = branch_review.diff(PATH, script.old, script.old), changes = {} } }, answers[1], "nothing moved yet")
      eq({ ok = true, value = { diff = branch_review.diff(PATH, script.old, script.new), changes = moves(script, by_id) } }, answers[2])
    end)

    it(script.name .. ": place stands a relocated note on drift's range, and an unmoved one where it was; changed or gone, outdated", function()
      local drift = require("lookout.core.drift")
      local branch_review = require("lookout.orchestrator.branch_review")
      local d = drift.compute(script.old, script.new)
      for i, case in ipairs(script.cases) do
        local t = drift.translate_range(d, case.range)
        local n = note_on(("n%d"):format(i), script.old, case.range)
        if t.kind == "moved" then
          n.range = t.range -- where relocations put it
        end
        eq(relocated(t), branch_review.place(n, script.new, case.range).relocation, vim.inspect(case.range))
      end
    end)
  end
end)

-- core/drafts through setup (AS-045, AS-046): each script's old lines are a file of PR #142's head; a
-- draft is written with the composer on each of its ranges; a push makes the file the script's new lines
-- and R in the panel reloads the review. Each draft whose lines drift keeps stays pending on drift's
-- range (↷ when moved); each whose lines changed or went is outdated, quoting the code it was written on.
describe("sibling: core/drafts through setup (orchestrator/comments placing drafts at R)", function()
  local world = require("support.world")
  local rw = require("acceptance.support.review_world")
  local cw = require("acceptance.support.comments_world")

  local function span(r)
    return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
  end

  ---The lines from a panel section's header to the line before the next unindented line.
  local function section_block(name)
    local lines = rw.panel_lines()
    local first = rw.section(lines, name)
    if first == nil then
      return {}
    end
    local block = { lines[first] }
    for i = first + 1, #lines do
      if not vim.startswith(lines[i], "  ") then
        break
      end
      block[#block + 1] = lines[i]
    end
    return block
  end

  local function sorted(list)
    local out = vim.list_slice(list)
    table.sort(out)
    return out
  end

  ---The section's entries (quotes kept after their entry), each entry with its quotes as one string,
  ---sorted: the panel orders entries by its own rule, which this row does not decide.
  local function entries(block)
    local out = {}
    for i = 2, #block do
      if vim.startswith(block[i], "    > ") then
        out[#out] = out[#out] .. "\n" .. block[i]
      else
        out[#out + 1] = block[i]
      end
    end
    return sorted(out)
  end

  it("AS-045: every script: a draft whose lines drift keeps follows them (↷ when moved), and, AS-046, one whose lines changed or went is outdated quoting its code", function()
    local drift = require("lookout.core.drift")
    local w = rw.new()
    local heads, paths = {}, {}
    for i, script in ipairs(SCRIPTS) do
      paths[i] = ("drift/script%d.txt"):format(i)
      heads[paths[i]] = script.old
    end
    w:push(heads, "the drift scripts")
    w:serve()
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), paths[#paths]) ~= nil
    end, 2 * world.WAIT_MS, "the review panel listing the drift scripts")

    local total = 0
    for i, script in ipairs(SCRIPTS) do
      rw.focus_file(paths[i])
      press("<CR>")
      local win = await(function()
        local pane, buf = rw.pane()
        return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. paths[i]) and vim.deep_equal(script.old, rw.buf_lines(buf)) and pane
      end, nil, "the pane to show " .. paths[i])
      for j, case in ipairs(script.cases) do
        local r = case.range
        rw.focus(win, r.first)
        vim.api.nvim_win_call(win, function()
          vim.cmd("normal! zR")
        end)
        press(r.first == r.last and "c" or ("V" .. ("j"):rep(r.last - r.first) .. "c"))
        await(function()
          return rw.in_float() and cw.editing() ~= nil
        end, nil, ("the composer on %s:%s"):format(paths[i], span(r)))
        press(("<Esc>ggcGs%dc%d<Esc>"):format(i, j))
        vim.api.nvim_cmd({ cmd = "write" }, {})
        vim.api.nvim_cmd({ cmd = "close" }, {})
        total = total + 1
      end
    end
    await(function()
      return #cw.drafts(w) == total
    end, nil, total .. " drafts stored")

    local news = {}
    for i, script in ipairs(SCRIPTS) do
      news[paths[i]] = script.new
    end
    w:push(news, "the scripts' new lines")
    w:serve()

    local pending, outdated = {}, {}
    for i, script in ipairs(SCRIPTS) do
      local d = drift.compute(script.old, script.new)
      for j, case in ipairs(script.cases) do
        local t = drift.translate_range(d, case.range)
        local body = ("s%dc%d"):format(i, j)
        if t.kind == "same" or t.kind == "moved" then
          pending[#pending + 1] = ("  %s:%s%s  %s"):format(paths[i], span(t.range), t.kind == "moved" and " ↷" or "", body)
        else
          local quoted = vim.tbl_map(function(code)
            return "    > " .. code
          end, vim.list_slice(script.old, case.range.first, case.range.last))
          outdated[#outdated + 1] = table.concat(vim.list_extend({ ("  %s:%s  %s"):format(paths[i], span(case.range), body) }, quoted), "\n")
        end
      end
    end
    local want = {
      pending = { header = ("Pending  %d drafts"):format(#pending), entries = sorted(pending) },
      outdated = { header = ("Outdated  %d"):format(#outdated), entries = sorted(outdated) },
    }
    local function shown()
      local p, o = section_block("Pending"), section_block("Outdated")
      return { pending = { header = p[1], entries = entries(p) }, outdated = { header = o[1], entries = entries(o) } }
    end

    rw.focus_panel("^#142")
    press("R")
    vim.wait(2 * world.WAIT_MS, function()
      return vim.deep_equal(want, shown())
    end, 10)
    eq(want, shown())
  end)
end)

-- gF through setup: each script's old lines are a file of PR #142's head (pushed to the CT-5 review
-- world's origin), its new lines that file in the user's working tree (staged, so `git diff <head>` sees
-- it). Review shows the file at the head; gF from each head line opens the working tree's file in a new
-- tab at the line Review translated, which must be the line drift.translate_range gives: the range's
-- first line, or for a gone line the line it followed, clamped onto line 1 (a buffer always has one).
describe("sibling: orchestrator/review (gF)", function()
  local world = require("support.world")
  local rw = require("acceptance.support.review_world")

  ---@param i integer
  ---@return string
  local function path_of(i)
    return ("drift/script%d.txt"):format(i)
  end

  ---The worktree line gF must land on from head line `n`, as drift answers it.
  local function landing(d, n)
    local drift = require("lookout.core.drift")
    local t = drift.translate_range(d, R(n, n))
    return math.max(1, t.near or t.range.first)
  end

  it("every script: gF from each head line lands on the working-tree line drift.translate_range gives", function()
    local drift = require("lookout.core.drift")
    local w = rw.new()
    local heads = {}
    for i, script in ipairs(SCRIPTS) do
      heads[path_of(i)] = script.old
    end
    w:push(heads, "the drift scripts")
    w:serve()
    vim.fn.mkdir(w:path("drift"), "p")
    local paths = {}
    for i, script in ipairs(SCRIPTS) do
      paths[i] = path_of(i)
      vim.fn.writefile(script.new, w:path(paths[i]))
    end
    w.repo:git(vim.list_extend({ "add", "--" }, paths))
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.api.nvim_cmd({ cmd = "Review", args = { tostring(rw.PR) } }, {})
    await(function()
      return rw.panel() ~= nil and rw.file(rw.panel_lines(), paths[#paths]) ~= nil
    end, 2 * world.WAIT_MS, "the review panel listing the drift scripts")
    local review_tab = vim.api.nvim_get_current_tabpage()

    local got, want = {}, {}
    for i, script in ipairs(SCRIPTS) do
      rw.focus_file(paths[i])
      press("<CR>")
      local win = await(function()
        local pane, buf = rw.pane()
        return buf and vim.endswith(vim.api.nvim_buf_get_name(buf), "/" .. paths[i])
          and vim.deep_equal(script.old, rw.buf_lines(buf)) and pane
      end, nil, "the pane to show " .. paths[i] .. " at the head")
      local d = drift.compute(script.old, script.new)
      for n = 1, #script.old do
        local case = ("%s, head line %d"):format(script.name, n)
        local tabs = #vim.api.nvim_list_tabpages()
        rw.focus(win, n)
        press("gF")
        await(function()
          return #vim.api.nvim_list_tabpages() == tabs + 1 and rw.buf_path(vim.api.nvim_get_current_buf()) == w:path(paths[i])
        end, nil, "gF's tab for " .. case)
        got[case], want[case] = vim.api.nvim_win_get_cursor(0)[1], landing(d, n)
        vim.cmd("tabclose")
        vim.api.nvim_set_current_tabpage(review_tab)
      end
    end
    eq(want, got)
    -- the scripts' single-line cases, as written, hold too
    for i, script in ipairs(SCRIPTS) do
      for _, case in ipairs(script.cases) do
        local r, t = case.range, case.want
        if r.first == r.last then
          eq(math.max(1, t.near or t.range.first), got[("%s, head line %d"):format(script.name, r.first)], path_of(i))
        end
      end
    end
  end)
end)

describe("catch-all", function()
  it("recognises each way of reaching the diff function, and nothing else", function()
    for _, hit in ipairs({
      "local d = vim.diff(a, b)",
      "vim.text.diff(a, b, opts)",
      'local f = vim["diff"]',
      "local t = vim['text']",
      "local t = vim.text",
      'local t = require("vim.text")',
    }) do
      truthy(reaches_diff(hit), "missed: " .. hit)
    end
    for _, miss in ipairs({ "vim.o.diffopt", "vim.diffopt", "local diff = require('lookout.core.drift')", "vim.text_x" }) do
      truthy(not reaches_diff(miss), "false alarm: " .. miss)
    end
  end)

  it("vim.text.diff and vim.diff appear only in core/drift.lua", function()
    local owner = "lua/lookout/core/drift.lua"
    local files = shipped_lua()
    truthy(vim.tbl_contains(files, owner), "the scan did not find " .. owner)
    truthy(reaches_diff(read(owner)), owner .. " no longer reaches the diff function")
    local offenders = vim.tbl_filter(function(rel)
      return rel ~= owner and reaches_diff(read(rel))
    end, files)
    eq({}, offenders)
  end)
end)
