-- core/relay_item: the only builder of text sent to an agent (AD-8, AD-10; types/relay.lua, CT-12).
--   context       ReviewTarget + path -> RelayContext, total over ReviewTarget
--   context_line  one line per context kind, the formats types/relay.lua spells out
--   items         a RelaySend -> the selection's item, then the context item
--   quote_github  "Written by @<login> on GitHub, not by me:" and the body, fenced so it cannot close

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

local function context_item(ri, ctx)
  return { kind = "text", origin = "review context", lang = "", text = ri.context_line(ctx) }
end

describe("relay_item.items", function()
  it("sends a real file's selection as a ref, then the context line", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local sel = { kind = "file", range = { first = 40, last = 62 }, lines = {} }
    eq({ { kind = "ref", path = PATH, range = { first = 40, last = 62 } }, context_item(ri, ctx) }, ri.items({ context = ctx, selection = sel }))
  end)

  it("sends a PR's read-only head lines as #<n>:<path>:<range> (head <sha>) with the hunk fenced as diff", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local diff = { "@@ -45,1 +47,1 @@", '-local samesite = "lax"', '+local samesite = "strict"' }
    local sel = { kind = "object", side = "head", range = { first = 40, last = 62 }, diff = { kind = "hunks", lines = diff } }
    eq({
      { kind = "text", origin = ("#142:src/auth.ts:40-62 (head %s)"):format(HEAD), lang = "diff", text = table.concat(diff, "\n") },
      context_item(ri, ctx),
    }, ri.items({ context = ctx, selection = sel }))
  end)

  it("names a PR's base side by its full base SHA and a one-line range by its line alone", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("closed_pr"), PATH)
    local sel = { kind = "object", side = "base", range = { first = 12, last = 12 }, diff = { kind = "unchanged", lines = { " local x = 1" } } }
    local items = ri.items({ context = ctx, selection = sel })
    eq(("#142:src/auth.ts:12 (base %s)"):format(BASE), items[1].origin)
    eq(" local x = 1", items[1].text)
  end)

  it("names a commit's read-only lines <short sha>:<path>:<range>, the base side by the parent", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(commit_target(), PATH)
    local function origin(side)
      local sel = { kind = "object", side = side, range = { first = 40, last = 60 }, diff = { kind = "hunks", lines = { "@@ -0,0 +1 @@", "+x" } } }
      local items = ri.items({ context = ctx, selection = sel })
      eq(context_item(ri, ctx), items[2], "the context item follows")
      return items[1].origin
    end
    eq(short(SHA) .. ":src/auth.ts:40-60", origin("head"))
    eq(short(PARENT) .. ":src/auth.ts:40-60", origin("base"))
  end)

  it("names a catch-up's sides by its to and from, and a branch's base by its merge base", function()
    local ri = require("lookout.core.relay_item")
    local function origin(ctx, side)
      local sel = { kind = "object", side = side, range = { first = 1, last = 2 }, diff = { kind = "unchanged", lines = { " a", " b" } } }
      return ri.items({ context = ctx, selection = sel })[1].origin
    end
    local cu = ri.context(catch_up_target({}), PATH)
    eq(short(TO) .. ":src/auth.ts:1-2", origin(cu, "head"))
    eq(short(FROM) .. ":src/auth.ts:1-2", origin(cu, "base"))
    eq(short(MB) .. ":src/auth.ts:1-2", origin(ri.context(branch_target(), PATH), "base"))
  end)

  it("strips control characters from diff lines, keeping tabs", function()
    local ri = require("lookout.core.relay_item")
    local ctx = ri.context(pr_target("open_pr"), PATH)
    local sel = { kind = "object", side = "head", range = { first = 1, last = 1 }, diff = { kind = "unchanged", lines = { " a\tb\27[31m\r" } } }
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
    local sel = { kind = "object", side = "base", range = { first = 45, last = 46 }, diff = { kind = "hunks", lines = diff } }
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
      return { kind = "object", side = side, range = { first = 1, last = 1 }, diff = { kind = "unchanged", lines = { " a" } } }
    end
    local file = { kind = "file", range = { first = 1, last = 1 }, lines = { "a" } }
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
