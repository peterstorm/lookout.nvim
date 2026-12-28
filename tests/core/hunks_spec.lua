-- core/hunks: git's unified diff (-U0 and -U3) → lookout.FileDiff[]. Goldens are verbatim `git diff`
-- output (git 2.x, default a/ b/ prefixes); the properties render generated FileDiffs the way git does
-- and parse them back.

local hunks = require("lookout.core.hunks")

---@param lines string[]
---@return string
local function text(lines)
  return table.concat(lines, "\n") .. "\n"
end

local function hunk(old_start, old_count, new_start, new_count, old_lines, new_lines)
  return {
    old_start = old_start,
    old_count = old_count,
    new_start = new_start,
    new_count = new_count,
    old_lines = old_lines,
    new_lines = new_lines,
  }
end

describe("hunks.parse goldens", function()
  it("parses a -U0 modification with a change and a pure insertion", function()
    local got = hunks.parse(text({
      "diff --git a/mod.txt b/mod.txt",
      "index b00a0f1..6c61751 100644",
      "--- a/mod.txt",
      "+++ b/mod.txt",
      "@@ -2 +2 @@ one",
      "-two",
      "+TWO",
      "@@ -8,0 +9 @@ eight",
      "+nine",
    }))
    eq({
      {
        path = "mod.txt",
        status = "M",
        binary = false,
        hunks = { hunk(2, 1, 2, 1, { "two" }, { "TWO" }), hunk(8, 0, 9, 1, {}, { "nine" }) },
      },
    }, got)
  end)

  it("parses a -U3 hunk: each side holds its context lines in order", function()
    local got = hunks.parse(text({
      "diff --git a/mod.txt b/mod.txt",
      "index b00a0f1..6c61751 100644",
      "--- a/mod.txt",
      "+++ b/mod.txt",
      "@@ -1,8 +1,9 @@",
      " one",
      "-two",
      "+TWO",
      " three",
      " four",
      " five",
      " six",
      " seven",
      " eight",
      "+nine",
    }))
    eq({
      {
        path = "mod.txt",
        status = "M",
        binary = false,
        hunks = {
          hunk(
            1,
            8,
            1,
            9,
            { "one", "two", "three", "four", "five", "six", "seven", "eight" },
            { "one", "TWO", "three", "four", "five", "six", "seven", "eight", "nine" }
          ),
        },
      },
    }, got)
  end)

  it("parses an added file", function()
    local got = hunks.parse(text({
      "diff --git a/added.txt b/added.txt",
      "new file mode 100644",
      "index 0000000..3e75765",
      "--- /dev/null",
      "+++ b/added.txt",
      "@@ -0,0 +1 @@",
      "+new",
    }))
    eq({ { path = "added.txt", status = "A", binary = false, hunks = { hunk(0, 0, 1, 1, {}, { "new" }) } } }, got)
  end)

  it("parses a deleted file whose body has a line that looks like a --- header", function()
    local got = hunks.parse(text({
      "diff --git a/del.txt b/del.txt",
      "deleted file mode 100644",
      "index 76c93cd..0000000",
      "--- a/del.txt",
      "+++ /dev/null",
      "@@ -1,2 +0,0 @@",
      "-gone",
      "--- dashes",
    }))
    eq({
      { path = "del.txt", status = "D", binary = false, hunks = { hunk(1, 2, 0, 0, { "gone", "-- dashes" }, {}) } },
    }, got)
  end)

  it("parses a rename with edits between paths with spaces (git's trailing tab)", function()
    local got = hunks.parse(text({
      "diff --git a/old name.txt b/new name.txt",
      "similarity index 80%",
      "rename from old name.txt",
      "rename to new name.txt",
      "index 600d48a..cdafba1 100644",
      "--- a/old name.txt\t",
      "+++ b/new name.txt\t",
      "@@ -3 +3 @@ beta",
      "-gamma",
      "+GAMMA",
    }))
    eq({
      {
        path = "new name.txt",
        old_path = "old name.txt",
        status = "R",
        binary = false,
        hunks = { hunk(3, 1, 3, 1, { "gamma" }, { "GAMMA" }) },
      },
    }, got)
  end)

  it("parses a pure rename and a pure copy, which have no hunks", function()
    local got = hunks.parse(text({
      "diff --git a/new name.txt b/copy.txt",
      "similarity index 100%",
      "copy from new name.txt",
      "copy to copy.txt",
      "diff --git a/mod.txt b/moved.txt",
      "similarity index 100%",
      "rename from mod.txt",
      "rename to moved.txt",
    }))
    eq({
      { path = "copy.txt", old_path = "new name.txt", status = "C", binary = false, hunks = {} },
      { path = "moved.txt", old_path = "mod.txt", status = "R", binary = false, hunks = {} },
    }, got)
  end)

  it("parses a mode change and an empty new file from the diff --git line alone", function()
    local got = hunks.parse(text({
      "diff --git a/crlf.txt b/crlf.txt",
      "old mode 100644",
      "new mode 100755",
      "diff --git a/sp ace.txt b/sp ace.txt",
      "new file mode 100644",
      "index 0000000..e69de29",
    }))
    eq({
      { path = "crlf.txt", status = "M", binary = false, hunks = {} },
      { path = "sp ace.txt", status = "A", binary = false, hunks = {} },
    }, got)
  end)

  it("marks binary files and gives them no hunks", function()
    local got = hunks.parse(text({
      "diff --git a/bin.dat b/bin.dat",
      "index 8352675..c5793f9 100644",
      "Binary files a/bin.dat and b/bin.dat differ",
      "diff --git a/newbin.dat b/newbin.dat",
      "new file mode 100644",
      "index 0000000..8fbd332",
      "Binary files /dev/null and b/newbin.dat differ",
    }))
    eq({
      { path = "bin.dat", status = "M", binary = true, hunks = {} },
      { path = "newbin.dat", status = "A", binary = true, hunks = {} },
    }, got)
  end)

  it("skips a GIT binary patch body, then parses the next file", function()
    local got = hunks.parse(text({
      "diff --git a/newbin.dat b/newbin.dat",
      "new file mode 100644",
      "index 0000000000000000000000000000000000000000..8fbd3327c85fd49a826901df2efe48982dee3770",
      "GIT binary patch",
      "literal 2",
      "JcmZRm0ssJf0DAxc",
      "",
      "literal 0",
      "HcmV?d00001",
      "",
      "diff --git a/mod.txt b/mod.txt",
      "--- a/mod.txt",
      "+++ b/mod.txt",
      "@@ -2 +2 @@",
      "-two",
      "+TWO",
    }))
    eq({
      { path = "newbin.dat", status = "A", binary = true, hunks = {} },
      { path = "mod.txt", status = "M", binary = false, hunks = { hunk(2, 1, 2, 1, { "two" }, { "TWO" }) } },
    }, got)
  end)

  it("drops the no-newline-at-EOF markers without counting them", function()
    local got = hunks.parse(text({
      "diff --git a/noeol.txt b/noeol.txt",
      "index 1b32298..6e94b48 100644",
      "--- a/noeol.txt",
      "+++ b/noeol.txt",
      "@@ -2 +2 @@ x",
      "-y",
      "\\ No newline at end of file",
      "+z",
      "\\ No newline at end of file",
      "diff --git a/next.txt b/next.txt",
      "--- a/next.txt",
      "+++ b/next.txt",
      "@@ -1 +1 @@",
      "-a",
      "+b",
    }))
    eq({
      { path = "noeol.txt", status = "M", binary = false, hunks = { hunk(2, 1, 2, 1, { "y" }, { "z" }) } },
      { path = "next.txt", status = "M", binary = false, hunks = { hunk(1, 1, 1, 1, { "a" }, { "b" }) } },
    }, got)
  end)

  it("strips a CRLF file's carriage returns from its lines", function()
    local got = hunks.parse(text({
      "diff --git a/crlf.txt b/crlf.txt",
      "index b5eff57..d5a6cc6 100644",
      "--- a/crlf.txt",
      "+++ b/crlf.txt",
      "@@ -2 +2 @@ a\r",
      "-b\r",
      "+B\r",
    }))
    eq({ { path = "crlf.txt", status = "M", binary = false, hunks = { hunk(2, 1, 2, 1, { "b" }, { "B" }) } } }, got)
  end)

  it("parses a diff whose own lines end in CRLF", function()
    local got = hunks.parse(table.concat({
      "diff --git a/mod.txt b/mod.txt",
      "--- a/mod.txt",
      "+++ b/mod.txt",
      "@@ -2 +2 @@",
      "-two",
      "+TWO",
    }, "\r\n") .. "\r\n")
    eq({ { path = "mod.txt", status = "M", binary = false, hunks = { hunk(2, 1, 2, 1, { "two" }, { "TWO" }) } } }, got)
  end)

  it("unquotes C-quoted paths (octal UTF-8, escaped quote)", function()
    local got = hunks.parse(text({
      'diff --git "a/t\\303\\251st.txt" "b/t\\303\\251st.txt"',
      "index bca70f3..8a08eba 100644",
      '--- "a/t\\303\\251st.txt"',
      '+++ "b/t\\303\\251st.txt"',
      "@@ -1,0 +2 @@ q",
      "+r",
      'diff --git "a/q\\"uote.txt" "b/q\\"uote.txt"',
      "new file mode 100644",
      "index 0000000..a999a0c",
      "--- /dev/null",
      '+++ "b/q\\"uote.txt"',
      "@@ -0,0 +1 @@",
      "+line",
      'diff --git "a/tab\\there" "b/tab\\there"',
      "old mode 100644",
      "new mode 100755",
    }))
    eq({
      { path = "tést.txt", status = "M", binary = false, hunks = { hunk(1, 0, 2, 1, {}, { "r" }) } },
      { path = 'q"uote.txt', status = "A", binary = false, hunks = { hunk(0, 0, 1, 1, {}, { "line" }) } },
      { path = "tab\there", status = "M", binary = false, hunks = {} },
    }, got)
  end)

  it("unquotes quoted rename paths", function()
    local got = hunks.parse(text({
      'diff --git a/plain.txt "b/t\\303\\251st.txt"',
      "similarity index 100%",
      "rename from plain.txt",
      'rename to "t\\303\\251st.txt"',
    }))
    eq({ { path = "tést.txt", old_path = "plain.txt", status = "R", binary = false, hunks = {} } }, got)
  end)

  it("reads an empty line inside a hunk as blank context (diff.suppressBlankEmpty)", function()
    local got = hunks.parse(text({
      "diff --git a/b.txt b/b.txt",
      "--- a/b.txt",
      "+++ b/b.txt",
      "@@ -1,3 +1,3 @@",
      " a",
      "",
      "-c",
      "+C",
    }))
    eq({ hunk(1, 3, 1, 3, { "a", "", "c" }, { "a", "", "C" }) }, got[1].hunks)
  end)

  it("ignores text before the first diff --git line", function()
    local got = hunks.parse(text({
      "commit 3f1c0ffee",
      "Author: someone",
      "",
      "    --- a subject that looks like a header",
      "",
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
    }))
    eq({ { path = "x", status = "M", binary = false, hunks = { hunk(1, 1, 1, 1, { "a" }, { "b" }) } } }, got)
  end)

  it("answers no files and drops nothing for empty input", function()
    eq({ {}, {} }, { hunks.parse("") })
    eq({ {}, {} }, { hunks.parse("\n") })
  end)

  it("reports a section that names no path as dropped, and keeps the files around it", function()
    local files, dropped = hunks.parse(text({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      "diff --git \"unclosed\27[31m",
      "Binary files differ",
      "diff --git a/y b/y",
      "--- a/y",
      "+++ b/y",
      "@@ -1 +1 @@",
      "-c",
      "+d",
    }))
    eq({ "x", "y" }, vim.tbl_map(function(f)
      return f.path
    end, files))
    eq({ { section = 2, header = 'diff --git "unclosed[31m', reason = "names no path" } }, dropped)
  end)

  it("keeps a hunk cut short consistent: its counts are the lines it holds, and reports it", function()
    local got, dropped = hunks.parse(text({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1,3 +1,3 @@",
      "-a",
      "+b",
      "diff --git a/y b/y",
      "--- a/y",
      "+++ b/y",
      "@@ -4 +4 @@",
      "-c",
    }))
    eq({
      { path = "x", status = "M", binary = false, hunks = { hunk(1, 1, 1, 1, { "a" }, { "b" }) } },
      { path = "y", status = "M", binary = false, hunks = { hunk(4, 1, 4, 0, { "c" }, {}) } },
    }, got)
    eq({
      { section = 1, header = "diff --git a/x b/x", reason = "hunk cut short", line = 4 },
      { section = 2, header = "diff --git a/y b/y", reason = "hunk cut short", line = 10 },
    }, dropped)
  end)

  it("skips an @@ line that is no hunk header, reports it, and keeps the hunks around it", function()
    local got, dropped = hunks.parse(text({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      "@@ -x +5 @@ \27[31mctx",
      "@@ -9 +9 @@",
      "-c",
      "+d",
    }))
    eq({
      {
        path = "x",
        status = "M",
        binary = false,
        hunks = { hunk(1, 1, 1, 1, { "a" }, { "b" }), hunk(9, 1, 9, 1, { "c" }, { "d" }) },
      },
    }, got)
    eq({ { section = 1, header = "diff --git a/x b/x", reason = "unreadable hunk header", line = 7 } }, dropped)
  end)

  it("reports a body line after a hunk's counted lines, which no hunk holds", function()
    local got, dropped = hunks.parse(text({
      "diff --git a/x b/x",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      "+extra",
      "diff --git a/y b/y",
      "--- a/y",
      "+++ b/y",
      "@@ -1 +1 @@",
      "-c",
      "+d",
    }))
    eq({ "x", "y" }, vim.tbl_map(function(f)
      return f.path
    end, got))
    eq({ hunk(1, 1, 1, 1, { "a" }, { "b" }) }, got[1].hunks)
    eq({ { section = 1, header = "diff --git a/x b/x", reason = "line outside any hunk", line = 7 } }, dropped)
  end)

  it("reads the lines before a section's first hunk as its header, never as lost lines", function()
    local _, dropped = hunks.parse(text({
      "diff --git a/x b/x",
      "old mode 100644",
      "new mode 100755",
      "index 1111111..2222222",
      "something git may add later",
      "--- a/x",
      "+++ b/x",
      "@@ -1 +1 @@",
      "-a",
      "+b",
      "\\ No newline at end of file",
    }))
    eq({}, dropped)
  end)
end)

-- Properties ---------------------------------------------------------------------------------------

---Git's C-style quoting of a path, applied when it holds a control byte, `"`, `\` or a non-ASCII byte.
local function git_quote(s)
  if not s:find('[%c"\\\128-\255]') then
    return s
  end
  local named = { ["\a"] = "\\a", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t", ["\v"] = "\\v", ['"'] = '\\"', ["\\"] = "\\\\" }
  return '"'
    .. s:gsub('[%c"\\\128-\255]', function(c)
      return named[c] or ("\\%03o"):format(c:byte())
    end)
    .. '"'
end

---A diff --git or ---/+++ path: quoted with its prefix inside the quotes.
local function side(prefix, path)
  return git_quote(prefix .. path)
end

---A ---/+++ path: git appends a tab when the printed name holds a space, quoted or not.
local function marker(prefix, path)
  local s = side(prefix, path)
  return s:find(" ", 1, true) and (s .. "\t") or s
end

local function range(start, count, omit_one)
  return (count == 1 and omit_one) and tostring(start) or (start .. "," .. count)
end

---Renders FileDiffs as `git diff` prints them. `body[i]` is hunk i's body as git orders it.
local function render(files, bodies, omit_one)
  local out = {}
  local function put(s)
    out[#out + 1] = s
  end
  for f, file in ipairs(files) do
    local old = file.old_path or file.path
    put("diff --git " .. side("a/", old) .. " " .. side("b/", file.path))
    if file.status == "A" then
      put("new file mode 100644")
    elseif file.status == "D" then
      put("deleted file mode 100644")
    elseif file.status == "R" or file.status == "C" then
      local verb = file.status == "R" and "rename" or "copy"
      put("similarity index 90%")
      put(verb .. " from " .. git_quote(file.old_path))
      put(verb .. " to " .. git_quote(file.path))
    end
    put("index 1111111..2222222 100644")
    local from = file.status == "A" and "/dev/null" or marker("a/", old)
    local to = file.status == "D" and "/dev/null" or marker("b/", file.path)
    if file.binary then
      put(("Binary files %s and %s differ"):format(from, to))
    elseif #file.hunks > 0 then
      put("--- " .. from)
      put("+++ " .. to)
      for h, hk in ipairs(file.hunks) do
        put(("@@ -%s +%s @@ ctx"):format(range(hk.old_start, hk.old_count, omit_one), range(hk.new_start, hk.new_count, omit_one)))
        vim.list_extend(out, bodies[f][h])
      end
    end
  end
  return table.concat(out, "\n") .. "\n"
end

local LINE_STARTS = { "", "-", "--", "+", "++", "@@ ", "diff --git ", "\\ ", " ", "rename to ", "Binary files " }
local PATH_PIECES = { "a", "b/", " b/", "src/", "x y", "é", '"', "\\", "\t", " and ", "-", "@" }

local function gen_text(rand)
  return LINE_STARTS[rand(#LINE_STARTS)] .. ("w"):rep(rand(0, 3))
end

local function gen_path(rand)
  local parts = {}
  for i = 1, rand(1, 4) do
    parts[i] = PATH_PIECES[rand(#PATH_PIECES)]
  end
  return table.concat(parts) .. "f" .. rand(99)
end

---One hunk from a random op sequence: each side holds its context in order, as in a -U3 hunk.
local function gen_hunk(rand)
  local old_lines, new_lines, body = {}, {}, {}
  for _ = 1, rand(1, 6) do
    local op, line = rand(3), gen_text(rand)
    if op == 1 then
      old_lines[#old_lines + 1], new_lines[#new_lines + 1], body[#body + 1] = line, line, " " .. line
    elseif op == 2 then
      old_lines[#old_lines + 1], body[#body + 1] = line, "-" .. line
    else
      new_lines[#new_lines + 1], body[#body + 1] = line, "+" .. line
    end
    if rand(8) == 1 then
      body[#body + 1] = "\\ No newline at end of file"
    end
  end
  return hunk(rand(0, 500), #old_lines, rand(0, 500), #new_lines, old_lines, new_lines), body
end

local STATUSES = { "A", "M", "D", "R", "C" }

---Line openings that steer arbitrary bytes into each parser branch, empty paths included.
local GARBAGE_STARTS = {
  "",
  "",
  "--- a/",
  "+++ b/",
  "--- ",
  "+++ ",
  "rename from ",
  "rename to ",
  "copy to ",
  "@@ -1,3 +1,3 @@",
  "@@ -1 +0,0 @@",
  "\\ ",
  "Binary files ",
  "diff --git ",
  "diff --git a/ b/",
  'diff --git "a/" "b/"',
  '"',
}

local function gen_diff(rand)
  local files, bodies = {}, {}
  for f = 1, rand(0, 4) do
    local status = STATUSES[rand(#STATUSES)]
    local file = { path = gen_path(rand), status = status, binary = rand(5) == 1, hunks = {} }
    if status == "R" or status == "C" then
      file.old_path = gen_path(rand)
    end
    bodies[f] = {}
    if not file.binary then
      for h = 1, rand(0, 3) do
        file.hunks[h], bodies[f][h] = gen_hunk(rand)
      end
    end
    files[f] = file
  end
  return { files = files, text = render(files, bodies, rand(2) == 1) }
end

describe("hunks.parse properties", function()
  it("round-trips: parsing git's rendering of FileDiffs gives them back", function()
    property(gen_diff, function(case)
      eq({ case.files, {} }, { hunks.parse(case.text) })
    end)
  end)

  it("every hunk of any cut of a diff holds exactly its counted lines", function()
    property(function(rand)
      local case = gen_diff(rand)
      return case.text:sub(1, rand(0, #case.text))
    end, function(cut)
      for _, file in ipairs(hunks.parse(cut)) do
        for _, hk in ipairs(file.hunks) do
          eq(hk.old_count, #hk.old_lines)
          eq(hk.new_count, #hk.new_lines)
        end
      end
    end)
  end)

  it("is total: after a diff --git line, arbitrary bytes give FileDiffs that name a path and hold their counted lines", function()
    property(function(rand)
      local lines = { "diff --git a/x b/x" }
      for i = 1, rand(0, 12) do
        local bytes = {}
        for j = 1, rand(4) == 1 and 0 or rand(1, 20) do
          bytes[j] = rand(6) == 1 and "\n" or string.char(rand(0, 255))
        end
        lines[i + 1] = GARBAGE_STARTS[rand(#GARBAGE_STARTS)] .. table.concat(bytes)
      end
      return table.concat(lines, "\n")
    end, function(input)
      local files, dropped = hunks.parse(input)
      local sections = 0
      for line in (input .. "\n"):gmatch("([^\n]*)\n") do
        sections = sections + (vim.startswith(line, "diff --git ") and 1 or 0)
      end
      local nameless = vim.tbl_filter(function(d)
        return d.reason == "names no path"
      end, dropped)
      eq(sections, #files + #nameless, "every diff --git section is a FileDiff or reported dropped")
      for _, d in ipairs(dropped) do
        eq(d.line == nil, d.reason == "names no path", "only a lost line inside a named section carries the line")
      end
      for _, file in ipairs(files) do
        truthy(type(file.path) == "string" and file.path ~= "", "a FileDiff names no path")
        for _, hk in ipairs(file.hunks) do
          eq(hk.old_count, #hk.old_lines)
          eq(hk.new_count, #hk.new_lines)
        end
      end
    end)
  end)
end)

-- hunks.from_lines: the one hunk derivation from two versions of lines (FR-011, AD-4). The three
-- hunk-rebuilding loops that from_lines and drift.changes replaced (orchestrator/branch_review's `hunks`,
-- core/inline's `changes`, orchestrator/overlay's `changes`) live on below as oracles, in this file only.

local drift = require("lookout.core.drift")
local gen = require("support.gen")

---branch_review's former `hunks`, verbatim.
local function branch_review_loop(base, head)
  local function start(before, count)
    return count == 0 and before or before + 1
  end
  local d = drift.compute(base, head)
  local found, last_old, last_new = {}, 0, 0
  local function keep(old, new)
    local old_count, new_count = old - last_old - 1, new - last_new - 1
    if old_count > 0 or new_count > 0 then
      found[#found + 1] = {
        old_start = start(last_old, old_count),
        old_count = old_count,
        new_start = start(last_new, new_count),
        new_count = new_count,
        old_lines = vim.list_slice(base, last_old + 1, old - 1),
        new_lines = vim.list_slice(head, last_new + 1, new - 1),
      }
    end
    last_old, last_new = old, new
  end
  for n = 1, #base do
    local t = drift.translate_line(d, n)
    if t.kind == "same" or t.kind == "moved" then
      keep(n, t.line)
    end
  end
  keep(#base + 1, #head + 1)
  return found
end

---inline's former `changes`, verbatim.
local function inline_loop(base, head)
  local d = drift.compute(base, head)
  local found, last_old, last_new = {}, 0, 0
  local function keep(old, new)
    if old > last_old + 1 or new > last_new + 1 then
      found[#found + 1] = {
        old_before = last_old,
        old_count = old - last_old - 1,
        new_before = last_new,
        new_count = new - last_new - 1,
      }
    end
    last_old, last_new = old, new
  end
  for n = 1, #base do
    local t = drift.translate_line(d, n)
    if t.kind == "same" or t.kind == "moved" then
      keep(n, t.line)
    end
  end
  keep(#base + 1, #head + 1)
  return found
end

---overlay's former `changes`, verbatim.
local function overlay_loop(old, new)
  local d = drift.compute(old, new)
  local image, imaged = {}, {}
  for i = 1, #old do
    local t = drift.translate_line(d, i)
    if t.kind == "same" or t.kind == "moved" then
      image[i], imaged[t.line] = t.line, true
    end
  end
  local out, i, j = {}, 1, 1
  while i <= #old or j <= #new do
    if image[i] and image[i] == j then
      i, j = i + 1, j + 1
    else
      local old_first, new_first = i, j
      while i <= #old and not image[i] do
        i = i + 1
      end
      while j <= #new and not imaged[j] do
        j = j + 1
      end
      out[#out + 1] = { old_first = old_first, old_count = i - old_first, new_first = new_first, new_count = j - new_first }
    end
  end
  return out
end

---The lines before a hunk side: -U0 names the line a side with no lines follows, else its first line.
local function before(start, count)
  return count == 0 and start or start - 1
end

---A PrHunk as inline's change (lines before each side, and counts).
local function as_change(h)
  return {
    old_before = before(h.old_start, h.old_count),
    old_count = h.old_count,
    new_before = before(h.new_start, h.new_count),
    new_count = h.new_count,
  }
end

---A PrHunk as overlay's stretch (first line of each side, and counts).
local function as_stretch(h)
  return {
    old_first = before(h.old_start, h.old_count) + 1,
    old_count = h.old_count,
    new_first = before(h.new_start, h.new_count) + 1,
    new_count = h.new_count,
  }
end

describe("hunks.from_lines", function()
  it("numbers hunks as git -U0 does, each side holding its own lines: an edit, an insertion, deletions", function()
    eq({
      hunk(1, 1, 1, 1, { "a" }, { "A" }),
      hunk(2, 0, 3, 1, {}, { "inserted" }),
      hunk(4, 1, 4, 0, { "gone" }, {}),
    }, hunks.from_lines({ "a", "b", "c", "gone", "d" }, { "A", "b", "inserted", "c", "d" }))
  end)

  it("answers a deletion with the line it followed: 0 at the top, the last line kept at the end", function()
    eq({
      hunk(1, 1, 0, 0, { "a" }, {}),
      hunk(4, 1, 2, 0, { "d" }, {}),
    }, hunks.from_lines({ "a", "b", "c", "d" }, { "b", "c" }))
  end)

  it("answers edge pairs: no hunk for equal or empty lines, one for all added, all deleted, a trailing deletion", function()
    eq({}, hunks.from_lines({}, {}))
    eq({}, hunks.from_lines({ "a", "b" }, { "a", "b" }))
    eq({ hunk(0, 0, 1, 2, {}, { "a", "b" }) }, hunks.from_lines({}, { "a", "b" }))
    eq({ hunk(1, 2, 0, 0, { "a", "b" }, {}) }, hunks.from_lines({ "a", "b" }, {}))
    eq({ hunk(3, 1, 2, 0, { "c" }, {}) }, hunks.from_lines({ "a", "b", "c" }, { "a", "b" }))
  end)

  it("AS-010: derives the hunks each former loop derived (branch review, inline, overlay) on any pair of lines", function()
    property(function(rand)
      local base = gen.random_lines(rand, { max = 14, alphabet = gen.ALPHABETS.letters })
      if rand(1, 2) == 1 then
        return { base = base, head = gen.random_lines(rand, { max = 14, alphabet = gen.ALPHABETS.letters }) }
      end
      return { base = base, head = gen.random_edit(rand, base) }
    end, function(case)
      local got = hunks.from_lines(case.base, case.head)
      eq(branch_review_loop(case.base, case.head), got, "branch review's hunks")
      eq(inline_loop(case.base, case.head), vim.tbl_map(as_change, got), "inline's changes")
      eq(inline_loop(case.base, case.head), drift.changes(drift.compute(case.base, case.head)), "inline's changes, as drift.changes")
      eq(overlay_loop(case.base, case.head), vim.tbl_map(as_stretch, got), "overlay's stretches")
    end)
  end)
end)

describe("hunks.buffer_diff: a working-tree file's live diff (AS-069)", function()
  local hunks = require("lookout.core.hunks")

  it("AS-012: diff draws a file with every kind of change as its former hunk-rebuilding loop did: an edit, an insertion, a moved line, deletions inside and at the end", function()
    local base_lines = { "local x = 1", "keep 1", "keep 2", "gone", "keep 3", "p", "q", "keep 4", "tail" }
    local now = { "local x = 2", "keep 1", "inserted", "keep 2", "keep 3", "q", "p", "keep 4" }
    eq({
      path = "src/a.lua",
      status = "M",
      binary = false,
      hunks = {
        { old_start = 1, old_count = 1, new_start = 1, new_count = 1, old_lines = { "local x = 1" }, new_lines = { "local x = 2" } },
        { old_start = 2, old_count = 0, new_start = 3, new_count = 1, old_lines = {}, new_lines = { "inserted" } },
        { old_start = 4, old_count = 1, new_start = 4, new_count = 0, old_lines = { "gone" }, new_lines = {} },
        { old_start = 6, old_count = 1, new_start = 5, new_count = 0, old_lines = { "p" }, new_lines = {} },
        { old_start = 7, old_count = 0, new_start = 7, new_count = 1, old_lines = {}, new_lines = { "p" } },
        { old_start = 9, old_count = 1, new_start = 8, new_count = 0, old_lines = { "tail" }, new_lines = {} },
      },
    }, hunks.buffer_diff("src/a.lua", base_lines, now))
  end)

  it("AS-069: a path the merge base lacks is added, every line in one hunk", function()
    local d = hunks.buffer_diff("src/a.lua", nil, { "a", "b" })
    eq("A", d.status)
    eq({ { old_start = 0, old_count = 0, new_start = 1, new_count = 2, old_lines = {}, new_lines = { "a", "b" } } }, d.hunks)
  end)
end)

