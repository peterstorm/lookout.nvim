-- core/submit_summary: what the submit view says and which event is chosen in it (AS-047 to AS-049, FR-055, FR-056).
--   choose       the event the last open chose, while it is offered; else the first
--   next_choice  the event after the chosen one, wrapping
--   lines        the event line, the drafts going inline, and those going into the body with their code
--   body_of      the typed body, its trailing empty lines dropped
--   editor_title the configured keys

local pr = require("core.support.pr")
local submit = require("lookout.core.submit")
local summary = require("lookout.core.submit_summary")

local HEAD = ("a"):rep(40)

---What bob may do on `author`'s open PR.
---@param author string
---@return lookout.PermittedEvent[]
local function events(author)
  local core = pr.core({ head_oid = HEAD, author = { kind = "user", login = author }, viewer_is_author = author == "bob" })
  return submit.allowed_events({ kind = "open_pr", pr = core, mode = { kind = "snapshot" } }, "bob")
end

---@param over table?
---@return lookout.SubmitViewModel
local function model(over)
  return vim.tbl_extend("force", { pr = 142, events = events("alice"), inline = {}, to_body = {}, body = "" }, over or {})
end

---@param kind string
---@param over table
---@return lookout.Draft
local function draft(kind, over)
  return vim.tbl_extend("force", { kind = kind, id = "d", path = "src/auth.lua", side = "RIGHT", commit = HEAD, body = "" }, over)
end

---@param shown lookout.submit_summary.Choice
---@return string
local function event_line(shown)
  return summary.lines(shown)[1]
end

describe("submit_summary.choose and next_choice", function()
  it("a first open chooses Comment, and each next event the one after it, wrapping (AS-047)", function()
    local shown = summary.choose(model(), nil)
    local seen = { event_line(shown) }
    for i = 2, 4 do
      shown = summary.next_choice(shown)
      seen[i] = event_line(shown)
    end
    eq({
      "Event: [Comment]  Approve  Request changes",
      "Event: Comment  [Approve]  Request changes",
      "Event: Comment  Approve  [Request changes]",
      "Event: [Comment]  Approve  Request changes",
    }, seen)
  end)

  it("on the viewer's own PR Comment alone is offered, and the next event is it again (AS-048)", function()
    local shown = summary.choose(model({ events = events("bob") }), nil)
    eq({ "Event: [Comment]", "Event: [Comment]" }, { event_line(shown), event_line(summary.next_choice(shown)) })
  end)

  it("the event chosen before stays chosen while the new model offers it, as that model's own value", function()
    local before, again = model(), model()
    local approve = before.events[2]
    truthy(rawequal(again.events[2], summary.choose(again, approve).event))
    local own = model({ events = events("bob") })
    truthy(rawequal(own.events[1], summary.choose(own, approve).event), "no longer offered: Comment")
  end)
end)

describe("submit_summary.lines", function()
  it("lists the inline drafts and, per draft going into the body, path:line with its code quoted (AS-049)", function()
    local at_32 = draft("line", { line = 32, snapshot = { "code 32" }, body = "draft at 32\nmore" })
    local range = draft("range", { range = { first = 45, last = 46 }, snapshot = { "a", "b" }, body = "range at 45" })
    local suggestion = draft("suggestion", { path = "src/util.lua", range = { first = 7, last = 7 }, snapshot = { "old" }, replacement = { "new" }, body = "use new" })
    local left = draft("range", { side = "LEFT", range = { first = 20, last = 21 }, snapshot = { "code 20", "code 21" }, body = "on the base" })
    eq({
      "Event: [Comment]  Approve  Request changes",
      "Inline  4",
      "  src/auth.lua:32  draft at 32",
      "  src/auth.lua:45-46  range at 45",
      "  README.md  file note",
      "  src/util.lua:7  use new",
      "Into the body  3",
      "  docs/old.md  gone file",
      "  src/auth.lua:32  draft at 32",
      "    > code 32",
      "  src/auth.lua:20-21 (LEFT)  on the base",
      "    > code 20",
      "    > code 21",
    }, summary.lines(summary.choose(model({
      inline = { at_32, range, draft("file", { path = "README.md", body = "file note" }), suggestion },
      to_body = { draft("file", { path = "docs/old.md", body = "gone file" }), at_32, left },
    }), nil)))
  end)

  it("both section headers show with 0 when empty, and a draft with no text by its place alone (FR-056)", function()
    eq({ "Event: [Comment]  Approve  Request changes", "Inline  0", "Into the body  0" }, summary.lines(summary.choose(model(), nil)))
    local blank = draft("line", { line = 3, snapshot = { "x" } })
    eq("  src/auth.lua:3", summary.lines(summary.choose(model({ inline = { blank } }), nil))[3])
  end)
end)

describe("submit_summary.body_of and editor_title", function()
  it("the body is the typed lines, trailing empty ones dropped, inner ones kept", function()
    eq("Looks good\n\nsecond", summary.body_of({ "Looks good", "", "second", "", "" }))
    eq({ "", "" }, { summary.body_of({ "" }), summary.body_of({}) })
  end)

  it("the title names the configured keys", function()
    eq("review body  <Tab> event · <C-s> submit · q cancel", summary.editor_title({ next_event = "<Tab>", confirm = "<C-s>", cancel = "q" }))
    eq("review body  <C-n> event", summary.editor_title({ next_event = "<C-n>" }))
  end)
end)
