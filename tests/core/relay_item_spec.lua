-- core/relay_item: the only builder of text sent to an agent (AD-8, AD-10; types/relay.lua, CT-12).
--   context       ReviewTarget + path -> RelayContext, total over ReviewTarget
--   context_line  one line per context kind, the formats types/relay.lua spells out
--   items         a RelaySend -> the selection's item, then the context item
--   text_item     a RelaySend -> the selection's item as text, a saved real file's lines included
--   quote_github  "Written by @<login> on GitHub, not by me:" and the body, fenced so it cannot close
--   display_path  a file as the agent reads it: relative under its cwd, absolute elsewhere
--   relay_side    GitHub's LEFT and RIGHT -> relay's base and head
--   relay_diff    a read-only selection's hunks, else its lines as unchanged context (unified: one hunk's
--                 lines; all_added: a root commit's file as one hunk)

local BASE = ("b"):rep(40)
local HEAD = ("c"):rep(40)
local PARENT = "0123456789abcdef0123456789abcdef01234567"
local SHA = "fedcba9876543210fedcba9876543210fedcba98"
local FROM = ("1"):rep(40)
local TO = ("2"):rep(40)
local MB = ("3"):rep(40)
local PATH = "src/auth.ts"

local function alice()
  return { kind = "user", login = "alice" }
end

---@param kind "open_pr"|"merged_pr"|"closed_pr"
local function pr_target(kind, overrides)
  local pr = vim.tbl_extend("force", {
    number = 142,
    title = "refactor auth",
    body = "",
    author = alice(),
    url = "https://github.com/o/r/pull/142",
    is_draft = false,
    base_ref = "main",
    base_oid = BASE,
    head_ref = "topic",
    head_oid = HEAD,
    viewer_is_author = false,
    checks = "none",
    updated_at = 0,
  }, overrides or {})
  local t = { kind = kind, pr = pr }
  if kind == "open_pr" then
    t.mode = { kind = "snapshot" }
  elseif kind == "merged_pr" then
    t.merged_by, t.merged_at = alice(), 1
  else
    t.closed_by, t.closed_at = alice(), 1
  end
  return t
end

local function commit_target(overrides)
  return vim.tbl_extend("force", {
    kind = "commit",
    sha = SHA,
    parent = PARENT,
    subject = "Fix auth",
    message = "Fix auth\n\nlong text",
    author = "Lookout Test",
  }, overrides or {})
end

local function file_entry(path, old_path)
  return {
    path = path,
    old_path = old_path,
    status = old_path and "R" or "M",
    additions = 1,
    deletions = 1,
    generated = false,
    threads = 0,
  }
end

local function pr_group(number, title, login, paths, commit)
  local files = {}
  for i, p in ipairs(paths) do
    files[i] = type(p) == "table" and file_entry(p[1], p[2]) or file_entry(p)
  end
  return {
    kind = "pr",
    pr = {
      number = number,
      title = title,
      author = login and { kind = "user", login = login } or { kind = "unknown" },
      base_ref = "main",
      state = { kind = "merged", at = 1 },
    },
    commit = commit or ("4"):rep(40),
    files = files,
  }
end

local function direct_group(paths)
  local files = {}
  for i, p in ipairs(paths) do
    files[i] = file_entry(p)
  end
  return { kind = "direct", commit = ("5"):rep(40), subject = "push", files = files }
end

local function catch_up_target(groups)
  return { kind = "since_last_look", branch = "main", from = FROM, to = TO, groups = groups }
end

local function branch_target(head)
  return {
    kind = "branch",
    head = head or { kind = "branch", name = "topic", oid = HEAD },
    base_branch = "main",
    merge_base = MB,
    root = "/tmp/repo",
  }
end

local function short(sha)
  return sha:sub(1, 7)
end

---Whether s holds a control character (C0, DEL, a UTF-8 C1); these checks pass { tab = true }, as a
---quoted line keeps its tabs.
local has_control = require("support.display").has_control

local HOSTILE = { "a", "Z", " ", "\t", "é", "`", "```", "\n", "\r\n", "\27[31m", "\7", "\0", "\194\133", "\194\155", "\226\128\168", "#" }

local function gen_hostile(rand, max)
  local parts = {}
  for i = 1, rand(0, max or 12) do
    parts[i] = HOSTILE[rand(1, #HOSTILE)]
  end
  return table.concat(parts)
end

local function gen_sha(rand)
  local hex = "0123456789abcdef"
  local out = {}
  for i = 1, 40 do
    local k = rand(1, 16)
    out[i] = hex:sub(k, k)
  end
  return table.concat(out)
end

local function gen_actor(rand)
  return rand(1, 4) == 1 and { kind = "unknown" } or { kind = "user", login = gen_hostile(rand, 4) .. "u" }
end

---Any ReviewTarget, its free text hostile.
local function gen_target(rand)
  local k = rand(1, 6)
  if k <= 3 then
    local kind = ({ "open_pr", "merged_pr", "closed_pr" })[k]
    return pr_target(kind, { title = gen_hostile(rand), author = gen_actor(rand), base_oid = gen_sha(rand), head_oid = gen_sha(rand) })
  elseif k == 4 then
    local t = commit_target({ sha = gen_sha(rand), subject = gen_hostile(rand), author = gen_hostile(rand) })
    t.parent = rand(1, 3) > 1 and gen_sha(rand) or nil -- nil: a root commit
    return t
  elseif k == 5 then
    local groups = {}
    for i = 1, rand(0, 4) do
      if rand(1, 2) == 1 then
        local login = rand(1, 3) > 1 and ("u" .. i) or nil
        groups[i] = pr_group(rand(1, 3), gen_hostile(rand), login, rand(1, 2) == 1 and { PATH } or { "other" })
      else
        groups[i] = direct_group({ PATH })
      end
    end
    local t = catch_up_target(groups)
    t.branch = gen_hostile(rand) .. "b"
    return t
  else
    local head = rand(1, 2) == 1 and { kind = "branch", name = gen_hostile(rand) .. "t", oid = gen_sha(rand) }
      or { kind = "detached", oid = gen_sha(rand) }
    local t = branch_target(head)
    t.base_branch = gen_hostile(rand) .. "m"
    return t
  end
end

local CONTEXT_KIND = {
  open_pr = "pr",
  merged_pr = "pr",
  closed_pr = "pr",
  commit = "commit",
  since_last_look = "catch_up",
  branch = "branch",
}

local LINE_START = {
  open_pr = "^PR #%d+ \"",
  merged_pr = "^PR #%d+ \"",
  closed_pr = "^PR #%d+ \"",
  commit = "^Commit %x%x%x%x%x%x%x \"",
  since_last_look = "^Catch%-up on ",
  branch = "^Branch ",
}

-- context ----------------------------------------------------------------------------------------------

describe("relay_item.context", function()
  it("makes every PR state a pr context holding the PR, its base and its head", function()
    local ri = require("lookout.core.relay_item")
    for _, kind in ipairs({ "open_pr", "merged_pr", "closed_pr" }) do
      eq({
        kind = "pr",
        path = PATH,
        pr = { number = 142, title = "refactor auth", author = alice() },
        base = BASE,
        head = HEAD,
      }, ri.context(pr_target(kind), PATH), kind)
    end
  end)

  it("makes a commit target a commit context with its parent, subject and author", function()
    local ri = require("lookout.core.relay_item")
    eq({ kind = "commit", path = PATH, sha = SHA, parent = PARENT, subject = "Fix auth", author = "Lookout Test" }, ri.context(commit_target(), PATH))
    local root = commit_target()
    root.parent = nil
    eq({ kind = "commit", path = PATH, sha = SHA, subject = "Fix auth", author = "Lookout Test" }, ri.context(root, PATH))
  end)

  it("names, in range order and once each, the merged PRs whose group changed the path", function()
    local ri = require("lookout.core.relay_item")
    local t = catch_up_target({
      pr_group(7, "Add login", "carol", { PATH, "README.md" }),
      direct_group({ PATH }),
      pr_group(9, "Docs", "erin", { "README.md" }),
      pr_group(8, "Tidy auth", "dave", { PATH }),
      pr_group(7, "Add login", "carol", { PATH }, ("6"):rep(40)),
    })
    eq({
      kind = "catch_up",
      path = PATH,
      branch = "main",
      from = FROM,
      to = TO,
      prs = {
        { number = 7, title = "Add login", author = { kind = "user", login = "carol" } },
        { number = 8, title = "Tidy auth", author = { kind = "user", login = "dave" } },
      },
    }, ri.context(t, PATH))
  end)

  it("counts a group that renamed the path, to or from it, as changing it", function()
    local ri = require("lookout.core.relay_item")
    local t = catch_up_target({
      pr_group(3, "Move", "carol", { { PATH, "src/old.ts" } }),
      pr_group(4, "Move away", "dave", { { "src/new.ts", PATH } }),
    })
    eq({ 3, 4 }, vim.tbl_map(function(p)
      return p.number
    end, ri.context(t, PATH).prs))
  end)

  it("gives a catch-up whose path only direct pushes changed no PR", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(catch_up_target({ direct_group({ PATH }), pr_group(9, "Docs", "erin", { "README.md" }) }), PATH)
    eq({}, ctx.prs)
  end)

  it("makes a branch target a branch context named by its branch", function()
    local ri = require("lookout.core.relay_item")
    eq({ kind = "branch", path = PATH, branch = "topic", base_branch = "main", merge_base = MB }, ri.context(branch_target(), PATH))
  end)

  it("names a detached HEAD's branch review as git does: (HEAD detached at <short>)", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(branch_target({ kind = "detached", oid = HEAD }), PATH)
    eq(("(HEAD detached at %s)"):format(short(HEAD)), ctx.branch)
  end)

  it("is total over ReviewTarget: every target gives its kind's context for the path", function()
    local ri = require("lookout.core.relay_item")
    property(gen_target, function(t)
      local ctx = ri.context(t, PATH)
      eq(CONTEXT_KIND[t.kind], ctx.kind, "the context kind")
      eq(PATH, ctx.path, "the context owns the path")
    end)
  end)
end)

-- context_line -----------------------------------------------------------------------------------------

describe("relay_item.context_line", function()
  it("renders a PR's line with short SHAs and the full-SHA three-dot git diff", function()
    local ri = require("lookout.core.relay_item")
    eq(
      ('PR #142 "refactor auth" by alice · base %s · head %s · see: git diff %s...%s -- src/auth.ts'):format(short(BASE), short(HEAD), BASE, HEAD),
      ri.context_line(ri.context(pr_target("open_pr"), PATH))
    )
  end)

  it("reads an unknown PR author as unknown", function()
    local ri = require("lookout.core.relay_item")
    local line = ri.context_line(ri.context(pr_target("merged_pr", { author = { kind = "unknown" } }), PATH))
    truthy(line:find('^PR #142 "refactor auth" by unknown · ') ~= nil, line)
  end)

  it("single-lines and sanitizes a PR title holding a newline and an escape sequence", function()
    local ri = require("lookout.core.relay_item")
    local line = ri.context_line(ri.context(pr_target("open_pr", { title = "Refactor\nauth \27[31mnow\27[0m" }), PATH))
    truthy(line:find('^PR #142 "Refactor auth %[31mnow%[0m" by alice · ') ~= nil, line)
  end)

  it("renders a catch-up naming every merged PR with its title and author, and the two-dot range", function()
    local ri = require("lookout.core.relay_item")
    local t = catch_up_target({ pr_group(7, "Add login", "carol", { PATH }), direct_group({ PATH }), pr_group(8, "Tidy auth", "dave", { PATH }) })
    eq(
      ('Catch-up on main: PR #7 "Add login" by carol, PR #8 "Tidy auth" by dave · base %s · head %s · see: git diff %s..%s -- src/auth.ts'):format(
        short(FROM),
        short(TO),
        FROM,
        TO
      ),
      ri.context_line(ri.context(t, PATH))
    )
  end)

  it("says direct pushes, no PR for a catch-up file no merged PR changed", function()
    local ri = require("lookout.core.relay_item")
    eq(
      ("Catch-up on main: direct pushes, no PR · base %s · head %s · see: git diff %s..%s -- src/auth.ts"):format(short(FROM), short(TO), FROM, TO),
      ri.context_line(ri.context(catch_up_target({ direct_group({ PATH }) }), PATH))
    )
  end)

  it("renders a branch review: merge base with its default branch, the working tree as head", function()
    local ri = require("lookout.core.relay_item")
    eq(
      ("Branch topic, no PR · base %s (merge base with main) · head: working tree, unsaved edits included · see: git diff %s -- src/auth.ts"):format(
        short(MB),
        MB
      ),
      ri.context_line(ri.context(branch_target(), PATH))
    )
  end)

  it("renders a commit with its parent as base and git show of its short SHA", function()
    local ri = require("lookout.core.relay_item")
    eq(
      ('Commit %s "Fix auth" by Lookout Test · base %s · head %s · see: git show %s -- src/auth.ts'):format(short(SHA), short(PARENT), short(SHA), short(SHA)),
      ri.context_line(ri.context(commit_target(), PATH))
    )
  end)

  it("says base none (root commit) for a commit with no parent", function()
    local ri = require("lookout.core.relay_item")
    local root = commit_target()
    root.parent = nil
    eq(
      ('Commit %s "Fix auth" by Lookout Test · base none (root commit) · head %s · see: git show %s -- src/auth.ts'):format(short(SHA), short(SHA), short(SHA)),
      ri.context_line(ri.context(root, PATH))
    )
  end)

  it("single-lines and sanitizes a commit's subject and author", function()
    local ri = require("lookout.core.relay_item")
    local line = ri.context_line(ri.context(commit_target({ subject = "Fix \27[1mauth\7 now", author = "Eve \27[31mRed\27[0m\nDoe" }), PATH))
    truthy(line:find(('^Commit %s "Fix %%[1mauth now" by Eve %%[31mRed%%[0m Doe · '):format(short(SHA))) ~= nil, line)
  end)

  it("is one line with no control character, ending in the path's git command, for every target", function()
    local ri = require("lookout.core.relay_item")
    property(gen_target, function(t)
      local line = ri.context_line(ri.context(t, PATH))
      eq(false, has_control(line, { tab = true }), "no control character: " .. vim.inspect(line))
      eq(nil, line:find("\226\128[\168\169]"), "no Unicode line separator")
      truthy(vim.endswith(line, " -- " .. PATH), "ends with the path: " .. line)
      truthy(line:find(LINE_START[t.kind]) == 1, "starts with its kind's name: " .. line)
    end)
  end)
end)

-- items ------------------------------------------------------------------------------------------------

---A real file's selection, lines `first`-`last`, saved unless `over` says otherwise.
local function file_selection(first, last, over)
  local lines = {}
  for i = first, last do
    lines[#lines + 1] = "line " .. i
  end
  return vim.tbl_extend("force", {
    kind = "file",
    path = PATH,
    saved = true,
    filetype = "typescript",
    range = { first = first, last = last },
    lines = lines,
  }, over or {})
end

local function context_item(ri, ctx)
  return { kind = "text", origin = "review context", lang = "", text = ri.context_line(ctx) }
end

describe("relay_item.items", function()
  it("sends a real file's selection as a ref, then the context line", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    eq(
      { { kind = "ref", path = PATH, range = { first = 40, last = 62 } }, context_item(ri, ctx) },
      ri.items({ context = ctx, selection = file_selection(40, 62) })
    )
  end)

  it("AS-070: a real file outside the cwd is named by its own path, the context line by the repository's", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local abs = "/repo/.git/lookout/worktrees/o_r-142/src/auth.ts"
    local items = ri.items({ context = ctx, selection = file_selection(40, 62, { path = abs }) })
    eq({ kind = "ref", path = abs, range = { first = 40, last = 62 } }, items[1])
    truthy(vim.endswith(items[2].text, " -- " .. PATH), items[2].text)
  end)

  it("AS-070: a real file's unsaved lines go as text, marked unsaved: the file on disk holds others", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(branch_target(), PATH)
    local sel = file_selection(3, 4, { saved = false, lines = { "a\27[31m", "\tb" } })
    eq(
      { { kind = "text", origin = PATH .. ":3-4 (unsaved)", lang = "typescript", text = "a[31m\n\tb" }, context_item(ri, ctx) },
      ri.items({ context = ctx, selection = sel })
    )
  end)

  it("sends a PR's read-only head lines as #<n>:<path>:<range> (head <sha>) with the hunk fenced as diff", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local diff = { "@@ -45,1 +47,1 @@", '-local samesite = "lax"', '+local samesite = "strict"' }
    local sel = { kind = "object", side = "head", commit = HEAD, range = { first = 40, last = 62 }, diff = { kind = "hunks", lines = diff } }
    eq({
      { kind = "text", origin = ("#142:src/auth.ts:40-62 (head %s)"):format(HEAD), lang = "diff", text = table.concat(diff, "\n") },
      context_item(ri, ctx),
    }, ri.items({ context = ctx, selection = sel }))
  end)

  it("names a PR's base side by the full SHA of the commit shown, its merge base, and a one-line range by its line alone", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("closed_pr"), PATH)
    local sel = { kind = "object", side = "base", commit = MB, range = { first = 12, last = 12 }, diff = { kind = "unchanged", lines = { " local x = 1" } } }
    local items = ri.items({ context = ctx, selection = sel })
    eq(("#142:src/auth.ts:12 (base %s)"):format(MB), items[1].origin)
    eq(" local x = 1", items[1].text)
    truthy(items[2].text:find(("git diff %s...%s"):format(BASE, HEAD), 1, true), "the context line keeps the PR's own base: " .. items[2].text)
  end)

  it("names a commit's read-only lines <short sha>:<path>:<range>, the base side by the parent", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(commit_target(), PATH)
    local function origin(side, commit)
      local sel = { kind = "object", side = side, commit = commit, range = { first = 40, last = 60 }, diff = { kind = "hunks", lines = { "@@ -0,0 +1 @@", "+x" } } }
      local items = ri.items({ context = ctx, selection = sel })
      eq(context_item(ri, ctx), items[2], "the context item follows")
      return items[1].origin
    end
    eq(short(SHA) .. ":src/auth.ts:40-60", origin("head", SHA))
    eq(short(PARENT) .. ":src/auth.ts:40-60", origin("base", PARENT))
  end)

  it("names a catch-up's sides by its to and from, and a branch's base by its merge base", function()
    local ri = require("lookout.core.relay_item")
    local function origin(ctx, side, commit)
      local sel = { kind = "object", side = side, commit = commit, range = { first = 1, last = 2 }, diff = { kind = "unchanged", lines = { " a", " b" } } }
      return ri.items({ context = ctx, selection = sel })[1].origin
    end
    local cu = ri.context(catch_up_target({}), PATH)
    eq(short(TO) .. ":src/auth.ts:1-2", origin(cu, "head", TO))
    eq(short(FROM) .. ":src/auth.ts:1-2", origin(cu, "base", FROM))
    eq(short(MB) .. ":src/auth.ts:1-2", origin(ri.context(branch_target(), PATH), "base", MB))
  end)

  it("strips control characters from diff lines, keeping tabs", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local sel = { kind = "object", side = "head", commit = HEAD, range = { first = 1, last = 1 }, diff = { kind = "unchanged", lines = { " a\tb\27[31m\r" } } }
    eq(" a\tb[31m", ri.items({ context = ctx, selection = sel })[1].text)
  end)

  it("sends a thread on lines with every comment attributed, joined by a blank line, as markdown", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local opener = { author = alice(), body = "Should this be httpOnly?" }
    local reply = { author = { kind = "user", login = "bob" }, body = "Agreed." }
    local sel = {
      kind = "thread",
      anchor = { kind = "lines", side = "RIGHT", range = { first = 40, last = 40 } },
      opener = opener,
      replies = { reply },
    }
    eq({
      {
        kind = "text",
        origin = "#142:src/auth.ts:40 (GitHub thread)",
        lang = "markdown",
        text = ri.quote_github(opener.author, opener.body) .. "\n\n" .. ri.quote_github(reply.author, reply.body),
      },
      context_item(ri, ctx),
    }, ri.items({ context = ctx, selection = sel }))
  end)

  it("names a file-level thread's and an outdated thread's origins", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local function origin(anchor)
      local sel = { kind = "thread", anchor = anchor, opener = { author = alice(), body = "x" }, replies = {} }
      return ri.items({ context = ctx, selection = sel })[1].origin
    end
    eq("#142:src/auth.ts (GitHub thread on the file)", origin({ kind = "file" }))
    eq("#142:src/auth.ts:30-34 (GitHub thread, outdated)", origin({ kind = "outdated", original = { first = 30, last = 34 } }))
  end)

  it("sends a thread with no replies as its opener's quote alone", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local sel = { kind = "thread", anchor = { kind = "file" }, opener = { author = alice(), body = "x" }, replies = {} }
    eq(ri.quote_github(alice(), "x"), ri.items({ context = ctx, selection = sel })[1].text)
  end)

  it("sends a branch review's base-side lines as <short merge base>:<path>:<range> with the hunk fenced as diff", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(branch_target(), PATH)
    local diff = { "@@ -45,2 +45,1 @@", '-local samesite = "lax"', "-local secure = false" }
    local sel = { kind = "object", side = "base", commit = MB, range = { first = 45, last = 46 }, diff = { kind = "hunks", lines = diff } }
    eq({
      { kind = "text", origin = short(MB) .. ":src/auth.ts:45-46", lang = "diff", text = table.concat(diff, "\n") },
      context_item(ri, ctx),
    }, ri.items({ context = ctx, selection = sel }))
  end)

  it("refuses a selection its review cannot hold, naming the review kind and what it lacks", function()
    local ri = require("lookout.core.relay_item")
    local root = commit_target()
    root.parent = nil
    local thread = { kind = "thread", anchor = { kind = "file" }, opener = { author = alice(), body = "x" }, replies = {} }
    local function object(side)
      return { kind = "object", side = side, commit = MB, range = { first = 1, last = 1 }, diff = { kind = "unchanged", lines = { " a" } } }
    end
    local file = file_selection(1, 1)
    local cases = {
      { "a thread on a commit", ri.context(commit_target(), PATH), thread, "a commit review holds no GitHub thread" },
      { "a thread on a catch-up", ri.context(catch_up_target({}), PATH), thread, "a catch_up review holds no GitHub thread" },
      { "a thread on a branch", ri.context(branch_target(), PATH), thread, "a branch review holds no GitHub thread" },
      { "a base side of a root commit", ri.context(root, PATH), object("base"), "a commit review holds no base side" },
      { "a head object of a branch", ri.context(branch_target(), PATH), object("head"), "a branch review holds no head side" },
      { "a real file of a commit", ri.context(commit_target(), PATH), file, "a commit review holds no real file" },
    }
    for _, c in ipairs(cases) do
      local ok, err = pcall(ri.items, { context = c[2], selection = c[3] })
      eq(false, ok, c[1] .. " is refused")
      eq("string", type(err), c[1] .. " raises a message")
      truthy(vim.endswith(err, "relay_item: " .. c[4]), c[1] .. ": " .. err)
    end
  end)
end)

-- text_item --------------------------------------------------------------------------------------------

describe("relay_item.text_item", function()
  it("gives a saved real file's lines as text, for a receiver that takes no reference", function()
    local ri = require("lookout.core.relay_item")
    local send = { context = ri.context(pr_target("open_pr"), PATH), selection = file_selection(7, 7, { lines = { "x\27[1m" } }) }
    eq({ kind = "text", origin = PATH .. ":7", lang = "typescript", text = "x[1m" }, ri.text_item(send))
  end)

  it("is items' own first item for every selection that is text already", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    for _, sel in ipairs({
      file_selection(1, 2, { saved = false }),
      { kind = "object", side = "head", commit = HEAD, range = { first = 1, last = 1 }, diff = { kind = "unchanged", lines = { " a" } } },
      { kind = "thread", anchor = { kind = "file" }, opener = { author = alice(), body = "x" }, replies = {} },
    }) do
      local send = { context = ctx, selection = sel }
      eq(ri.items(send)[1], ri.text_item(send), sel.kind)
    end
  end)
end)

-- display_path -----------------------------------------------------------------------------------------

describe("relay_item.display_path", function()
  it("AS-070: a path under the cwd is relative to it, any other stays absolute", function()
    local ri = require("lookout.core.relay_item")
    eq("src/auth.ts", ri.display_path("/repo/src/auth.ts", "/repo"))
    eq("repo/src/auth.ts", ri.display_path("/repo/src/auth.ts", "/"))
    eq("/repo/src/auth.ts", ri.display_path("/repo/src/auth.ts", "/repo/docs"), "a cwd below the root")
    eq("/repo-2/src/auth.ts", ri.display_path("/repo-2/src/auth.ts", "/repo"), "a sibling sharing the cwd's name as a prefix")
  end)

  it("property: joined to the cwd again, it names the same file", function()
    local ri = require("lookout.core.relay_item")
    local segments = { "repo", "repo-2", "src", "a.ts", ".git" }
    local function gen_path(rand)
      local out = {}
      for i = 1, rand(1, 5) do
        out[i] = segments[rand(1, #segments)]
      end
      return "/" .. table.concat(out, "/")
    end
    property(function(rand)
      local cwd = rand(1, 5) == 1 and "/" or gen_path(rand)
      return { cwd = cwd, path = rand(1, 2) == 1 and (cwd == "/" and "" or cwd) .. gen_path(rand) or gen_path(rand) }
    end, function(c)
      local shown = ri.display_path(c.path, c.cwd)
      local prefix = c.cwd == "/" and "/" or c.cwd .. "/"
      eq(c.path, vim.startswith(shown, "/") and shown or prefix .. shown)
      eq(c.path:sub(1, #prefix) ~= prefix, vim.startswith(shown, "/"), "absolute only outside the cwd")
    end)
  end)
end)

-- quote_github -----------------------------------------------------------------------------------------

---Splits a quote into its attribution, fence and inner lines; nil unless it is exactly that shape.
local function parse_quote(q)
  local lines = vim.split(q, "\n", { plain = true })
  local fence = lines[2]
  if #lines < 4 or not fence:match("^```+$") or lines[#lines] ~= fence then
    return nil
  end
  return { attribution = lines[1], fence = fence, body = vim.list_slice(lines, 3, #lines - 1) }
end

describe("relay_item.quote_github", function()
  it("attributes the body to its GitHub author and fences it", function()
    local ri = require("lookout.core.relay_item")
    eq("Written by @alice on GitHub, not by me:\n```\nLooks good\nship it\n```", ri.quote_github(alice(), "Looks good\nship it"))
  end)

  it("attributes a deleted account's comment to ghost", function()
    local ri = require("lookout.core.relay_item")
    eq("Written by @ghost on GitHub, not by me:\n```\nhi\n```", ri.quote_github({ kind = "unknown" }, "hi"))
  end)

  it("fences a body holding a backtick fence with a longer one", function()
    local ri = require("lookout.core.relay_item")
    local body = "Should this be httpOnly? ```js\ncookie.httpOnly = true\n``` would do it."
    eq("Written by @alice on GitHub, not by me:\n````\n" .. body .. "\n````", ri.quote_github(alice(), body))
  end)

  it("sanitizes the login and every body line, keeping the body's line breaks", function()
    local ri = require("lookout.core.relay_item")
    eq(
      "Written by @mallory[2J on GitHub, not by me:\n```\nLooks [31mfine[0m\nto me\n```",
      ri.quote_github({ kind = "user", login = "mallory\27[2J" }, "Looks \27[31mfine\27[0m\r\nto me\7")
    )
  end)

  it("keeps every body line whole inside a fence nothing in the body can close", function()
    local ri = require("lookout.core.relay_item")
    local text = require("lookout.core.text")
    property(function(rand)
      return { author = gen_actor(rand), body = gen_hostile(rand, 20) }
    end, function(c)
      local q = parse_quote(ri.quote_github(c.author, c.body))
      truthy(q ~= nil, "attribution, fence, body, fence")
      truthy(q.attribution:match("^Written by @.+ on GitHub, not by me:$") ~= nil, q.attribution)
      eq(false, has_control(q.attribution, { tab = true }), "the attribution is clean")
      local expected = vim.tbl_map(text.sanitize, vim.split(c.body, "\n", { plain = true }))
      eq(expected, q.body, "each body line, sanitized, in order")
      for _, line in ipairs(q.body) do
        eq(nil, line:find(q.fence, 1, true), "no body line holds the fence")
      end
    end)
  end)
end)

-- relay_side ------------------------------------------------------------------------------------------

describe("relay_item.relay_side", function()
  it("FR-152: GitHub's LEFT is relay's base side and RIGHT its head side; no other spelling is a side", function()
    local ri = require("lookout.core.relay_item")
    eq("base", ri.relay_side("LEFT"), "LEFT: the base")
    eq("head", ri.relay_side("RIGHT"), "RIGHT: the head")
    for _, other in ipairs({ "left", "base", "head", "" }) do
      eq(false, (pcall(ri.relay_side, other)), "not a pane side: " .. other)
    end
  end)
end)

-- unified, relay_diff, all_added ----------------------------------------------------------------------

---A -U0 hunk; its lines named by side and position, so each hunk's lines are its own.
local function hunk(old_start, old_count, new_start, new_count)
  local old, new = {}, {}
  for i = 1, old_count do
    old[i] = ("old %d"):format(old_start + i - 1)
  end
  for i = 1, new_count do
    new[i] = ("new %d"):format(new_start + i - 1)
  end
  return { old_start = old_start, old_count = old_count, new_start = new_start, new_count = new_count, old_lines = old, new_lines = new }
end

local function lines_range(first, last)
  local out = {}
  for l = first, last do
    out[#out + 1] = "line " .. l
  end
  return out
end

-- The review world's src/auth.lua diff: base lines 30-31 changed to head line 32, head line 47 added.
local CHANGED = hunk(30, 2, 32, 1)
local ADDED = hunk(45, 0, 47, 1)

describe("relay_item.unified", function()
  it("headers a -U0 hunk as git does: a side of one line by its start alone, else <start>,<count>", function()
    local ri = require("lookout.core.relay_item")
    eq({ "@@ -30,2 +32 @@", "-old 30", "-old 31", "+new 32" }, ri.unified(CHANGED), "removed lines, then added")
    eq({ "@@ -45,0 +47 @@", "+new 47" }, ri.unified(ADDED), "an insertion: no line on the old side")
    eq({ "@@ -5,2 +4,0 @@", "-old 5", "-old 6" }, ri.unified(hunk(5, 2, 4, 0)), "a deletion: no line on the new side")
    eq({ "@@ -7 +7,3 @@", "-old 7", "+new 7", "+new 8", "+new 9" }, ri.unified(hunk(7, 1, 7, 3)), "one line for three")
  end)
end)

describe("relay_item.relay_diff", function()
  it("AS-071: head lines 40-62 hold the hunk overlapping them on the head side, its header first", function()
    local ri = require("lookout.core.relay_item")
    eq(
      { kind = "hunks", lines = { "@@ -45,0 +47 @@", "+new 47" } },
      ri.relay_diff({ CHANGED, ADDED }, "head", { first = 40, last = 62 }, lines_range(40, 62))
    )
  end)

  it("AS-071: base lines 29-31 hold the hunk overlapping them on the base side", function()
    local ri = require("lookout.core.relay_item")
    eq(
      { kind = "hunks", lines = { "@@ -30,2 +32 @@", "-old 30", "-old 31", "+new 32" } },
      ri.relay_diff({ CHANGED, ADDED }, "base", { first = 29, last = 31 }, lines_range(29, 31))
    )
  end)

  it("AS-071: lines no change overlaps are the selected lines, each a context line", function()
    local ri = require("lookout.core.relay_item")
    eq(
      { kind = "unchanged", lines = { " line 10", " line 11", " line 12" } },
      ri.relay_diff({ CHANGED, ADDED }, "head", { first = 10, last = 12 }, lines_range(10, 12))
    )
    eq({ kind = "unchanged", lines = { " a" } }, ri.relay_diff({}, "base", { first = 3, last = 3 }, { "a" }), "an empty diff")
  end)

  it("a hunk with no line on a side covers the line it follows there and the next one", function()
    local ri = require("lookout.core.relay_item")
    local function kind(hunks, side, line)
      return ri.relay_diff(hunks, side, { first = line, last = line }, { "x" }).kind
    end
    eq("unchanged", kind({ ADDED }, "base", 44), "before the insertion point")
    eq("hunks", kind({ ADDED }, "base", 45), "the line the insertion follows")
    eq("hunks", kind({ ADDED }, "base", 46), "the line after it")
    eq("unchanged", kind({ ADDED }, "base", 47), "past it")
    eq("hunks", kind({ hunk(0, 0, 1, 2) }, "base", 1), "an insertion at the top covers line 1, never line 0")
    eq("unchanged", kind({ hunk(0, 0, 1, 2) }, "base", 2), "and nothing past it")
    eq("hunks", kind({ hunk(5, 2, 4, 0) }, "head", 5), "a deletion covers the head lines around it")
  end)

  it("holds every overlapping hunk, in the diff's order", function()
    local ri = require("lookout.core.relay_item")
    eq(
      { kind = "hunks", lines = { "@@ -30,2 +32 @@", "-old 30", "-old 31", "+new 32", "@@ -45,0 +47 @@", "+new 47" } },
      ri.relay_diff({ CHANGED, ADDED }, "head", { first = 30, last = 50 }, lines_range(30, 50))
    )
  end)

  it("property: covers exactly the hunks with a line of the range on its side, each whole and in order", function()
    local ri = require("lookout.core.relay_item")
    ---Whether `h` covers line `l` on `side`, read line by line: its own lines, or, with none, the line it
    ---follows and the next one (never a line before 1).
    local function covers(h, side, l)
      local start, count = h.new_start, h.new_count
      if side == "base" then
        start, count = h.old_start, h.old_count
      end
      if count == 0 then
        return l >= 1 and (l == start or l == start + 1)
      end
      return start <= l and l < start + count
    end
    property(function(rand)
      -- a -U0 diff walked down both files: unchanged gaps between hunks, each side 0 to 3 lines, never both 0
      local hunks, old_next, new_next = {}, 1, 1
      for i = 1, rand(0, 5) do
        local gap = rand(i == 1 and 0 or 1, 4)
        old_next, new_next = old_next + gap, new_next + gap
        local old_count, new_count = rand(0, 3), rand(0, 3)
        if old_count + new_count == 0 then
          new_count = 1
        end
        local h = hunk(old_count > 0 and old_next or old_next - 1, old_count, new_count > 0 and new_next or new_next - 1, new_count)
        hunks[i] = h
        old_next, new_next = old_next + old_count, new_next + new_count
      end
      local first = rand(1, 30)
      local last = first + rand(0, 5)
      return { hunks = hunks, side = rand(1, 2) == 1 and "head" or "base", range = { first = first, last = last } }
    end, function(c)
      local selected = lines_range(c.range.first, c.range.last)
      local want = {}
      for _, h in ipairs(c.hunks) do
        for l = c.range.first, c.range.last do
          if covers(h, c.side, l) then
            vim.list_extend(want, ri.unified(h))
            break
          end
        end
      end
      local got = ri.relay_diff(c.hunks, c.side, c.range, selected)
      if #want == 0 then
        eq({ kind = "unchanged", lines = vim.tbl_map(function(l)
          return " " .. l
        end, selected) }, got, "no hunk overlaps: the selection as context lines")
      else
        eq({ kind = "hunks", lines = want }, got, "exactly the overlapping hunks")
      end
    end)
  end)
end)

describe("relay_item.all_added", function()
  it("FR-152: a root commit's file is one hunk adding every line", function()
    local ri = require("lookout.core.relay_item")
    local file = { "# lookout", "", "a plugin" }
    eq({ { old_start = 0, old_count = 0, new_start = 1, new_count = 3, old_lines = {}, new_lines = file } }, ri.all_added(file))
    eq({ "@@ -0,0 +1,3 @@", "+# lookout", "+", "+a plugin" }, ri.unified(ri.all_added(file)[1]), "as unified lines")
    eq({ "@@ -0,0 +1 @@", "+only" }, ri.unified(ri.all_added({ "only" })[1]), "a one-line file")
    eq(
      { kind = "hunks", lines = { "@@ -0,0 +1 @@", "+only" } },
      ri.relay_diff(ri.all_added({ "only" }), "head", { first = 1, last = 1 }, { "only" }),
      "its head lines send the whole file, added"
    )
  end)
end)
