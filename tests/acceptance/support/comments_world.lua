-- The threads-and-drafts world (CT-6; CT-7 extends it with submit scenarios): CT-5's review world for
-- PR #142 (tests/acceptance/support/review_world.lua documents the repository and src/auth.lua's lines)
-- with GitHub's review threads on it, the stand-in gh's answers to reply, resolve and unresolve (or
-- GitHub's refusals), and read-only views of the review file lookout keeps on disk. Like the other worlds
-- it never calls setup, dispatches or waits (AD-9, AD-15).
--
--   local cw = require("acceptance.support.comments_world")
--   local w = cw.new()                         -- review world for #142 carrying cw.THREADS
--   cw.serve(w, { reply = "locked", resolve = "ok", delay_ms = 1000 })
--   w:enter(); require("lookout").setup(w:setup_opts())
--   cw.drafts(w)                               -- the live drafts in the review file(s) on disk
--
-- Threads (tests/fixtures/graphql/comments/threads.json, head lines of src/auth.lua):
--   PRRT_open      line 40, open: alice "should this be httpOnly?", then bob's markdown reply
--   PRRT_resolved  line 52, resolved: bob "use a constant here"
-- The model's `resolved` flags (w:pr().threads[i].resolved) are what GitHub has: change one and serve
-- again for the stand-in to answer the new state, as when someone else resolved a thread meanwhile.

local gh = require("support.gh")
local content = require("acceptance.support.review_content")
local github = require("acceptance.support.review_github")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")

local M = {}

---The CT-6 GitHub operations (lookout.CommentsGhOperation in types/comments.lua).
M.OPS = {
  threads = github.OPS.threads, -- LookoutReviewThreads
  reply = "LookoutAddPullRequestReviewThreadReply", -- variables { threadId, body }
  resolve = "LookoutResolveReviewThread", -- variables { threadId }
  unresolve = "LookoutUnresolveReviewThread", -- variables { threadId }
}

---The mutation each operation runs: its field in GitHub's answer.
local MUTATION = {
  [M.OPS.reply] = "addPullRequestReviewThreadReply",
  [M.OPS.resolve] = "resolveReviewThread",
  [M.OPS.unresolve] = "unresolveReviewThread",
}

local FIXTURE = "graphql/comments/threads.json"

---GitHub's reasons in the recorded refusals.
M.REASONS = {
  forbidden = fixture(FIXTURE).refusals.forbidden.stdout.errors[1].message, -- no permission
  locked = fixture(FIXTURE).refusals.locked.stdout.errors[1].message, -- a locked conversation
}

---The threads on #142 as the model holds them: CT-5's (review_world.THREADS), whose ids the fixture's
---nodes carry; serve answers them from the fixture.
M.THREADS = content.THREADS

---A fresh review world (review_world.new) whose #142 carries M.THREADS.
---@return review_world.World
function M.new()
  local w = rw.new()
  w:pr().threads = vim.deepcopy(M.THREADS)
  return w
end

---The model thread with this id.
---@param w review_world.World
---@param id string
---@return table
function M.thread(w, id)
  for _, t in ipairs(w:pr().threads) do
    if t.id == id then
      return t
    end
  end
  error("no thread " .. id)
end

-- The stand-in gh's answers (pure over the model) ------------------------------------------------------------

---The LookoutReviewThreads answer: the fixture's nodes for the model's threads, with the model's
---resolved state and the PR head's commit.
---@param w review_world.World
---@return table
local function threads_body(w)
  local body = fixture(FIXTURE)[M.OPS.threads]
  local conn = body.data.repository.pullRequest.reviewThreads
  local by_id = {}
  for _, node in ipairs(conn.nodes) do
    by_id[node.id] = node
  end
  local nodes = {}
  for _, t in ipairs(w:pr().threads) do
    local node = assert(by_id[t.id], "the fixture has no thread " .. t.id)
    node.isResolved = t.resolved
    node.viewerCanResolve = not t.resolved
    node.viewerCanUnresolve = t.resolved
    for _, c in ipairs(node.comments.nodes) do
      c.commit.oid = w:pr().head
      c.originalCommit.oid = w:pr().head
    end
    nodes[#nodes + 1] = node
  end
  conn.nodes = nodes
  conn.totalCount = #nodes
  return body
end

---A successful mutation answer, echoing the call's variables (a template: tests/support/gh.lua expands
---templates only in `append` values and `stdout_state`).
---@param op string
---@param w review_world.World
---@return table
local function accepted_template(op, w)
  local body = fixture(FIXTURE)[op]
  local field = body.data[MUTATION[op]]
  if op == M.OPS.reply then
    local c = field.comment
    c.id = "PRRC_reply_${seq}"
    c.databaseId = "$seq"
    c.author = { login = content.VIEWER }
    c.body = "$variables.body"
    c.createdAt = "$now"
    c.url = ("%s/pull/%d#discussion_r${seq}"):format(content.URL, w:pr().number)
    c.commit.oid = w:pr().head
    c.originalCommit.oid = w:pr().head
  else
    field.thread.id = "$variables.threadId"
  end
  return body
end

---The server-state list each accepted mutation is recorded in (gh.list reads it).
local ACCEPTED = "accepted"

---The response accepting a mutation: GitHub's answer built from the call, the call recorded in
---gh.list("accepted") as { op, threadId, body? }.
---@param op string
---@param w review_world.World
---@return table
local function accepted(op, w)
  return {
    append = { to = ACCEPTED, value = { op = op, threadId = "$variables.threadId", body = "$variables.body" } },
    stdout_state = { list = ACCEPTED, template = accepted_template(op, w) },
  }
end

---GitHub's refusal of a mutation: the recorded answer for `reason`, re-keyed to the mutation.
---@param op string
---@param reason "forbidden"|"locked"
---@return table response (stdout, stderr, exit)
local function refused(op, reason)
  local r = fixture(FIXTURE).refusals[reason]
  local field = MUTATION[op]
  r.stdout.data = { [field] = vim.NIL }
  r.stdout.errors[1].path = { field }
  return { stdout = r.stdout, stderr = r.stderr, exit = 1 }
end

---@class comments_world.ServeOpts
---@field reply ("ok"|"forbidden"|"locked")?     how GitHub answers replies (default "ok")
---@field resolve ("ok"|"forbidden"|"locked")?   how GitHub answers resolve and unresolve (default "ok")
---@field delay_ms integer?                      delay of every reply, resolve and unresolve answer
---@field review review_world.ServeOpts?         passed on to review_world's serve

---Points the stand-in gh at the review world's scenario plus the threads and the mutations (a fresh call
---log and server state). Every answer repeats.
---@param w review_world.World
---@param opts comments_world.ServeOpts?
---@return { path: string, log: string, state: string }
function M.serve(w, opts)
  opts = opts or {}
  local function answer(op, how)
    local r = (how or "ok") == "ok" and accepted(op, w) or refused(op, how)
    r.delay_ms = opts.delay_ms
    r.repeats = true
    return { r }
  end
  local review = vim.deepcopy(opts.review or {})
  review.responses = vim.tbl_extend("force", {
    [M.OPS.threads] = { { stdout = threads_body(w), repeats = true } },
    [M.OPS.reply] = answer(M.OPS.reply, opts.reply),
    [M.OPS.resolve] = answer(M.OPS.resolve, opts.resolve),
    [M.OPS.unresolve] = answer(M.OPS.unresolve, opts.resolve),
  }, review.responses or {})
  return w:serve(review)
end

---The calls the stand-in logged for one operation, in order.
---@param op string
---@return lookout.test.GhCall[]
function M.calls(op)
  return vim.tbl_filter(function(c)
    return c.operationName == op
  end, gh.calls())
end

-- The review file on disk (reads only) ----------------------------------------------------------------------
--
-- lookout keeps each review in <git common dir>/lookout/reviews/<repo key>/<target key>.json (AD-4); its
-- layout is CT-8's (lookout.ReviewDoc, types/store.lua): five sections, each a table of items keyed by
-- id, an item live (`deleted` false, its value in `value`) or a tombstone. `items` is the one reader of
-- that layout (every other reader here goes through it); `live` answers a section's live values across
-- the repository's files, and drafts, refused and records are its sections' (lookout.Draft,
-- RefusedReply, SubmissionRecord), so a spec states no value's shape to find it. A spec that rewrites a
-- file (the store's corruption and crash cases) decodes it with document(path, { raw = true }), finds
-- what it changes with item and live_item, and writes the document back itself. `stored` walks the whole
-- document for a value a predicate names, for what no section reader covers.

---Every review file of the repository (not its .lock or .tmp companions).
---@param w review_world.World
---@return string[]
function M.review_files(w)
  local files = vim.fn.globpath(w.git_dir .. "/lookout/reviews", "**/*.json", false, true)
  table.sort(files)
  return files
end

---The one review file of the repository; raises when there is none or several.
---@param w review_world.World
---@return string
function M.review_file(w)
  local files = M.review_files(w)
  if #files ~= 1 then
    error(("expected one review file under %s/lookout/reviews, found %d: %s"):format(w.git_dir, #files, vim.inspect(files)), 2)
  end
  return files[1]
end

---@class comments_world.DocumentOpts
---@field raw boolean?  keep JSON nulls and empty objects as decoded, so a document written back changes
---                     only what the caller edited (the store spec's corruption and crash cases)

---A review file's decoded document. lookout writes a review file by rename (AD-4), so one that exists is
---whole: a file that cannot be read or is no JSON object is a defect, raised, never read as holding no
---drafts. Answers nil only for a file removed since review_files listed it.
---@param path string
---@param opts comments_world.DocumentOpts?
---@return table?
function M.document(path, opts)
  local fd, open_err = io.open(path, "rb")
  if not fd then
    if vim.uv.fs_stat(path) == nil then
      return nil
    end
    error(("cannot read review file %s: %s"):format(path, open_err), 0)
  end
  local text = fd:read("*a")
  fd:close()
  local decode_opts = (opts and opts.raw) and {} or { luanil = { object = true, array = true } }
  local ok, doc = pcall(vim.json.decode, text, decode_opts)
  if not ok or type(doc) ~= "table" then
    error(("review file %s is not a JSON object: %s"):format(path, ok and type(doc) or tostring(doc)), 0)
  end
  return doc
end

---Every table in the review files satisfying `pred`, depth first.
---@param w review_world.World
---@param pred fun(v: table): boolean
---@return table[]
function M.stored(w, pred)
  local found = {}
  local function walk(v)
    if type(v) ~= "table" then
      return
    end
    if pred(v) then
      found[#found + 1] = v
    end
    for _, child in pairs(v) do
      walk(child)
    end
  end
  for _, path in ipairs(M.review_files(w)) do
    walk(M.document(path))
  end
  return found
end

---The sections of a review document (lookout.StoreSection).
---@alias comments_world.Section "drafts"|"viewed"|"notes"|"refused"|"submissions"

local SECTIONS = { drafts = true, viewed = true, notes = true, refused = true, submissions = true }

---@class comments_world.Item
---@field deleted boolean   false: live, its value in `value`; true: a tombstone
---@field value table?
---@field rev any

---A decoded document's items of `section`, keyed by id (none when the section is absent). A section that
---is not a table of items, or an item neither live with a value nor a tombstone, is a defect in the
---file, raised, never read as holding none. `where` names the document in the error (its path).
---@param doc table
---@param section comments_world.Section
---@param where string?
---@return table<string, comments_world.Item>
function M.items(doc, section, where)
  assert(SECTIONS[section], "no review-document section " .. tostring(section))
  where = where or "review document"
  local items = doc[section]
  if items == nil or items == vim.NIL then
    return {}
  end
  if type(items) ~= "table" then
    error(("%s: section %s is not a table of items"):format(where, section), 0)
  end
  for key, item in pairs(items) do
    if type(item) ~= "table" or (item.deleted ~= true and (item.deleted ~= false or type(item.value) ~= "table")) then
      error(("%s: %s item %s is neither live nor a tombstone: %s"):format(where, section, tostring(key), vim.inspect(item)), 0)
    end
  end
  return items
end

---The item of `section` stored under `id` in a decoded document, live or a tombstone; nil when none is.
---@param doc table
---@param section comments_world.Section
---@param id string
---@return comments_world.Item?
function M.item(doc, section, id)
  return M.items(doc, section)[id]
end

---The id and item of the one live item of `section` whose value satisfies `pred`; raises when none does,
---or more than one.
---@param doc table
---@param section comments_world.Section
---@param pred fun(value: table): boolean
---@return string id
---@return comments_world.Item item
function M.live_item(doc, section, pred)
  local found_id, found ---@type string?, comments_world.Item?
  for id, item in pairs(M.items(doc, section)) do
    if item.deleted == false and pred(item.value) then
      if found_id ~= nil then
        error(("two live %s items match: %s and %s"):format(section, found_id, id), 2)
      end
      found_id, found = id, item
    end
  end
  if found_id == nil then
    error(("no live %s item matches"):format(section), 2)
  end
  return found_id, assert(found)
end

---The values of a section's live items across the repository's review files (raises as `items` does).
---@param w review_world.World
---@param section comments_world.Section
---@return table[]
function M.live(w, section)
  assert(SECTIONS[section], "no review-document section " .. tostring(section))
  local found = {}
  for _, path in ipairs(M.review_files(w)) do
    local doc = M.document(path)
    if doc then
      for _, item in pairs(M.items(doc, section, "review file " .. path)) do
        if item.deleted == false then
          found[#found + 1] = item.value
        end
      end
    end
  end
  return found
end

---The live drafts stored for the repository (lookout.Draft values).
---@param w review_world.World
---@return table[]
function M.drafts(w)
  return M.live(w, "drafts")
end

---The live draft whose body is `body`, or nil.
---@param w review_world.World
---@param body string
---@return table?
function M.draft(w, body)
  for _, d in ipairs(M.drafts(w)) do
    if d.body == body then
      return d
    end
  end
  return nil
end

---The live refused replies stored for the repository (lookout.RefusedReply values, `id` the thread's).
---@param w review_world.World
---@return table[]
function M.refused(w)
  return M.live(w, "refused")
end

---The live submission records stored for the repository (lookout.SubmissionRecord values; at most one is
---live per review, AD-5).
---@param w review_world.World
---@return table[]
function M.records(w)
  return M.live(w, "submissions")
end

-- What the comments UI shows (reads only) ----------------------------------------------------------------------

---Every sign lookout drew in a buffer with a LookoutThread* sign_hl_group: { line (1-based), hl, text }.
---@param buf integer
---@return { line: integer, hl: string, text: string }[]
function M.signs(buf)
  local out = {}
  for _, m in ipairs(screen.marks(buf)) do
    local hl = m.details.sign_hl_group
    if type(hl) == "string" and vim.startswith(hl, "LookoutThread") then
      out[#out + 1] = { line = m.row + 1, hl = hl, text = vim.trim(m.details.sign_text or "") }
    end
  end
  return out
end

---The lines carrying a sign of group `hl`, ascending and distinct.
---@param buf integer
---@param hl string
---@return integer[]
function M.sign_lines(buf, hl)
  local set = {}
  for _, s in ipairs(M.signs(buf)) do
    if s.hl == hl then
      set[s.line] = true
    end
  end
  local lines = vim.tbl_keys(set)
  table.sort(lines)
  return lines
end

---Waits until the buffer `win` shows carries a thread sign (any state) on every line of `lines`: the
---file's threads and drafts are placed, so a thread key (]t, [t, K) acts on them rather than on a file
---whose threads are still being read. Raises naming the lines it saw after `ms` (default WAIT_MS).
---@param win integer
---@param lines integer[]
---@param ms integer?
function M.wait_signs(win, lines, ms)
  local function placed()
    local set = {}
    for _, s in ipairs(M.signs(vim.api.nvim_win_get_buf(win))) do
      set[s.line] = true
    end
    return set
  end
  local ok = vim.wait(ms or require("support.world").WAIT_MS, function()
    local set = placed()
    for _, l in ipairs(lines) do
      if not set[l] then
        return false
      end
    end
    return true
  end, 10)
  if not ok then
    local seen = vim.tbl_keys(placed())
    table.sort(seen)
    error(("timed out waiting for thread signs on lines %s; signed: %s"):format(vim.inspect(lines), vim.inspect(seen)), 2)
  end
end

---A window's title as text (chunks joined), "" without one: support.display's reader, the one the worlds'
---float readers use.
M.title = require("support.display").win_title

---Every lookout buffer shown in a window of the current tab (floats included): { win, buf, lines }.
---@return { win: integer, buf: integer, lines: string[] }[]
function M.lookout_windows()
  local out = {}
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if screen.is_safe(buf) then
      out[#out + 1] = { win = win, buf = buf, lines = screen.buf_lines(buf) }
    end
  end
  return out
end

---The thread view's conversation: a read-only lookout buffer of the current tab (not a reply area or
---composer, which may be markdown too) with filetype markdown holding `needle`, or nil.
---@param needle string
---@return { win: integer, buf: integer, lines: string[] }?
function M.conversation(needle)
  for _, v in ipairs(M.lookout_windows()) do
    local markdown = vim.bo[v.buf].filetype == "markdown" and vim.bo[v.buf].buftype ~= "acwrite"
    if markdown and table.concat(v.lines, "\n"):find(needle, 1, true) then
      return v
    end
  end
  return nil
end

---The current window when it holds an editable lookout buffer (buftype acwrite): a composer or a reply
---area. Returns its buffer, or nil.
---@return integer?
function M.editing()
  local buf = vim.api.nvim_get_current_buf()
  if screen.is_safe(buf) and vim.bo[buf].buftype == "acwrite" then
    return buf
  end
  return nil
end

---The code a composer float shows: its buffer's virtual lines and the lines of the tab's other lookout
---floats (never the composer's own text).
---@param composer_win integer
---@return string[]
function M.composer_code(composer_win)
  local buf = vim.api.nvim_win_get_buf(composer_win)
  local lines = {}
  for _, v in ipairs(screen.virt_lines(buf)) do
    vim.list_extend(lines, v.lines)
  end
  for _, f in ipairs(screen.floats()) do
    if f.win ~= composer_win and f.safe then
      vim.list_extend(lines, f.lines)
    end
  end
  return lines
end

return M
