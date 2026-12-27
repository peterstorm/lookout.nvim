-- shell/relay: the optional relay.nvim bridge (AD-10, FR-151, FR-152). With relay loaded, a review buffer
-- or peek float gets buffer-local shadows of relay's own selection keys (draft, ask, add to basket: the
-- global maps whose desc starts with `relay: `), at the same lhs and mode, and lookout adds no key of its
-- own. A shadow hands the selected lines (Visual mode) or the whole buffer (Normal mode) to the caller's
-- source, which answers the RelaySend; core/relay_item builds what relay sends:
--   draft  -> relay.send(items, { delivery = "draft" })
--   ask    -> a question from relay's default questions or typed, then
--             relay.send(items, { delivery = "submit", question = q })
--   basket -> relay.add(snapshot): one text item, the selection's origin, the context line and the
--             selection fenced.
-- relay.nvim runs from its pinned checkout (tests/deps) with its transport replaced by a capturing fake,
-- as CT-12's acceptance does; every other relay module is relay's own. world's after-each cleanup
-- unloads lookout and relay and removes relay's keys, so each testcase starts without relay.

local world = require("support.world")

local SHA_BASE = ("b"):rep(40)
local SHA_HEAD = ("a"):rep(40)
local PATH = "src/auth.lua"
local LINES = { "local M = {}", "", "local secure = false", "local samesite = 'lax'", "", "return M" }
local SELECTION_KEYS = { "s", "S", "a", "A", "b" } -- relay's draft, draft as text, ask, ask with text, add

---@return table
local function shell_relay()
  return require("lookout.shell.relay")
end

---@return table
local function relay_item()
  return require("lookout.core.relay_item")
end

local press = require("support.driver").press

---The `n`th vim.ui.select relay opened (world's capturing stand-in), once it is open.
---@param n integer
---@param what string
---@return lookout.test.Select
local function picker(n, what)
  return await(function()
    return world.selects()[n]
  end, nil, what)
end

---Runs `body` with vim.ui.input answering through `answer(opts, on_confirm)`, restored however it ends.
---@param answer fun(opts: table, on_confirm: fun(text: string?))
---@param body fun()
local function with_input(answer, body)
  local patch = require("support.patch")
  patch.with_patched(patch.field(vim.ui, "input", answer), body)
end

---Deletes relay's global maps after the testcase: world removes what sourcing relay's plugin/ files
---added, but relay's keys come from its setup().
local function forget_relay_keys()
  local unregister
  unregister = after_each_check(function()
    unregister()
    for _, mode in ipairs({ "n", "x" }) do
      for _, m in ipairs(vim.api.nvim_get_keymap(mode)) do
        if type(m.desc) == "string" and vim.startswith(m.desc, "relay: ") then
          pcall(vim.keymap.del, mode, m.lhs)
        end
      end
    end
  end)
end

---Loads relay.nvim from its pinned checkout with its transport replaced by a capturing fake, and runs
---relay's own setup with `opts`. Returns the deliveries, in order.
---@param opts table?
---@return { items: table[], delivery: string, question: string?, text: string }[]
local function use_relay(opts)
  world.use_deps({ "relay.nvim" })
  forget_relay_keys()
  local deliveries = {}
  package.loaded["relay.shell.probe"] = {
    take = function(config)
      local cwd = assert(vim.uv.fs_realpath(vim.fn.getcwd()))
      return {
        cwd = cwd,
        home = vim.env.HOME,
        tmux = { kind = "panes", raw = ("%%1\t@1\tclaude\t%s\tagent:0.0\n"):format(cwd) },
        registrations = {},
        terminals = {},
        claude_commands = config.claude_commands,
      }
    end,
    tree_pids = function()
      return {}
    end,
  }
  package.loaded["relay.shell.tmux"] = {
    deliver = function(_, payload, text, _, cb)
      deliveries[#deliveries + 1] = {
        items = vim.deepcopy(payload.items),
        delivery = payload.delivery,
        question = payload.question,
        text = text,
      }
      cb({ ok = true })
    end,
  }
  require("relay").setup(vim.tbl_extend("force", { replies = { enabled = false }, ui = { picker = "native" } }, opts or {}))
  return deliveries
end

---The one delivery a key press made.
local function delivered(deliveries)
  local d = await(function()
    return deliveries[1]
  end, nil, "relay to deliver to the agent")
  vim.wait(100)
  eq(1, #deliveries, "one delivery per key press")
  return d
end

---Gives the event loop a moment, then asserts relay delivered nothing.
local function nothing_delivered(deliveries)
  vim.wait(200)
  eq({}, deliveries, "nothing reaches the agent")
end

---relay's basket items, once it holds any; waits for them as `what`.
---@param what string
---@return table[]
local function basket_items(what)
  return await(function()
    local items = require("relay").basket().items
    return #items > 0 and items or nil
  end, nil, what)
end

---PR #142's context for PATH.
---@return lookout.RelayPrContext
local function pr_context()
  return {
    kind = "pr",
    path = PATH,
    pr = { number = 142, title = "Refactor auth", author = { kind = "user", login = "alice" } },
    base = SHA_BASE,
    head = SHA_HEAD,
  }
end

---A source answering an object selection of PR #142's head for the range it is handed; records ranges.
---@return fun(range: lookout.LineRange): lookout.RelaySend, lookout.LineRange[]
local function object_source()
  local ranges = {}
  return function(range)
    ranges[#ranges + 1] = range
    return {
      context = pr_context(),
      selection = {
        kind = "object",
        side = "head",
        commit = SHA_HEAD,
        range = range,
        diff = { kind = "hunks", lines = { "@@ -3,1 +3,2 @@", "-local secure = true", "+local secure = false", "+local samesite = 'lax'" } },
      },
    }
  end,
    ranges
end

---A source answering buffer `b`'s lines as a real file's of PR #142, saved or not.
---@param b integer
---@param saved boolean
---@return lookout.RelaySource
local function file_source(b, saved)
  return function(range)
    return {
      context = pr_context(),
      selection = {
        kind = "file",
        path = PATH,
        saved = saved,
        filetype = "lua",
        range = range,
        lines = vim.api.nvim_buf_get_lines(b, range.first - 1, range.last, true),
      },
    }
  end
end

---A shown buffer holding LINES, the cursor on line 1.
---@return integer
local function review_buffer()
  local b = vim.api.nvim_create_buf(true, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, true, LINES)
  vim.api.nvim_win_set_buf(0, b)
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  return b
end

---"<mode> <lhs>" -> desc of the maps in `maps`.
local function by_key(maps)
  local out = {}
  for _, m in ipairs(maps) do
    out[m.mode .. " " .. m.lhs] = m.desc or ""
  end
  return out
end

---Buffer-local maps of `b` in Normal and Visual mode.
local function buffer_maps(b)
  local all = vim.list_extend(vim.api.nvim_buf_get_keymap(b, "n"), vim.api.nvim_buf_get_keymap(b, "x"))
  return by_key(all)
end

---Global maps in Normal and Visual mode.
local function global_maps()
  return by_key(vim.list_extend(vim.api.nvim_get_keymap("n"), vim.api.nvim_get_keymap("x")))
end

---The "<mode> <lhs>" keys relay maps under `prefix` for its selection keys, in Normal and Visual mode.
---Read before attaching: maparg answers a buffer-local map first.
local function relay_selection_keys(prefix)
  local keys = {}
  for _, suffix in ipairs(SELECTION_KEYS) do
    for _, mode in ipairs({ "n", "x" }) do
      local m = vim.fn.maparg(prefix .. suffix, mode, false, true)
      truthy(type(m) == "table" and m.desc and vim.startswith(m.desc, "relay: "), "precondition: relay maps " .. mode .. " " .. prefix .. suffix)
      keys[#keys + 1] = mode .. " " .. m.lhs
    end
  end
  table.sort(keys)
  return keys
end

local function sorted_keys(t)
  local keys = vim.tbl_keys(t)
  table.sort(keys)
  return keys
end

-- Parsing relay's keys ----------------------------------------------------------------------------------

local ACTIONS = { "draft", "ask", "add" }

describe("relay.action_of", function()
  it("names the action of each of relay's selection keys, in both of relay's modes", function()
    local verbs = { draft = "draft", ["draft as text"] = "draft", ask = "ask", ["ask with text"] = "ask", ["add to basket"] = "add" }
    for verb, action in pairs(verbs) do
      for _, scope in ipairs({ "selection", "buffer" }) do
        local desc = ("relay: %s (%s)"):format(verb, scope)
        eq(action, shell_relay().action_of(desc), desc)
      end
    end
  end)

  it("names no action for relay's other keys, another plugin's key, a near miss or no desc", function()
    local descs = {
      "relay: send the basket",
      "relay: show the basket",
      "relay: pin a session for this tab",
      "relay: show or hide replies",
      "relay: reply history",
      "relay: close",
      "relay: drafty (selection)",
      "relay:draft (selection)",
      "Relay: draft (selection)",
      " relay: draft (selection)",
      "lookout: relay: draft (selection)",
      "draft (selection)",
      "",
    }
    for _, desc in ipairs(descs) do
      eq(nil, shell_relay().action_of(desc), ("%q"):format(desc))
    end
    eq(nil, shell_relay().action_of(nil), "a map without a desc")
  end)

  it("the action is relay's verb when that verb is one of draft, ask and add, and nothing otherwise", function()
    local pieces = { "relay: ", "relay:", "draft", "ask", "add", "send", " ", "(selection)", "as text", "x", "D", ":" }
    property(function(rand)
      local parts = {}
      for i = 1, rand(1, 5) do
        parts[i] = pieces[rand(#pieces)]
      end
      return table.concat(parts)
    end, function(desc)
      local verb = desc:match("^relay: (%a+)")
      local expected = vim.tbl_contains(ACTIONS, verb) and verb or nil
      eq(expected, shell_relay().action_of(desc))
    end)
  end)
end)

-- Attaching ---------------------------------------------------------------------------------------------

describe("relay.attach without relay", function()
  it("maps nothing, loads no relay and says nothing about relay", function()
    eq({}, vim.api.nvim_get_runtime_file("lua/relay/init.lua", false), "precondition: relay is not installed")
    local b = review_buffer()
    local globals = global_maps()
    shell_relay().attach(b, object_source())
    eq({}, buffer_maps(b), "no buffer-local key")
    eq(globals, global_maps(), "no global key")
    eq(nil, package.loaded["relay"], "relay is not loaded")
    eq({}, world.notifications(), "no notification")
  end)

  it("raises relay's own error when relay is installed but fails to load, never taking it for absent", function()
    package.preload["relay"] = function()
      error("relay: broken install", 0)
    end
    local ok, err = pcall(shell_relay().attach, review_buffer(), object_source())
    package.preload["relay"] = nil
    package.loaded["relay"] = nil -- LuaJIT leaves its loading sentinel behind a loader that raised
    eq(false, ok, "attach raises")
    truthy(tostring(err):find("relay: broken install", 1, true), "relay's error, got " .. tostring(err))
  end)
end)

describe("relay.attach with relay", function()
  it("shadows exactly relay's draft, ask and add-to-basket keys, buffer-locally, in Normal and Visual mode", function()
    use_relay()
    local b = review_buffer()
    local globals = global_maps()
    local expected = relay_selection_keys("<leader>a")
    shell_relay().attach(b, object_source())
    local local_maps = buffer_maps(b)
    eq(expected, sorted_keys(local_maps), "the shadows are relay's selection keys, and only those")
    for key, desc in pairs(local_maps) do
      truthy(vim.startswith(desc, "lookout: relay: "), ("%s is described as lookout's shadow of relay's key, got %q"):format(key, desc))
    end
    eq(globals, global_maps(), "no global key added, relay's own unchanged")
  end)

  it("follows relay's own prefix: the shadows sit on whatever lhs relay mapped", function()
    use_relay({ prefix = "<leader>x" })
    local b = review_buffer()
    local expected = relay_selection_keys("<leader>x")
    shell_relay().attach(b, object_source())
    eq(expected, sorted_keys(buffer_maps(b)))
  end)

  it("maps nothing when relay was set up without its keys", function()
    use_relay({ keymaps = false })
    local b = review_buffer()
    shell_relay().attach(b, object_source())
    eq({}, buffer_maps(b))
  end)

  it("leaves other buffers alone", function()
    use_relay()
    local other = vim.api.nvim_create_buf(true, true)
    local b = review_buffer()
    shell_relay().attach(b, object_source())
    eq({}, buffer_maps(other), "a buffer not attached has no shadow")
  end)

  it("attaching again replaces the shadows: the later source answers, and no key is doubled", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local first, first_ranges = object_source()
    local second, second_ranges = object_source()
    shell_relay().attach(b, first)
    local maps = buffer_maps(b)
    shell_relay().attach(b, second)
    eq(maps, buffer_maps(b), "the same shadows")
    press("<leader>as")
    delivered(deliveries)
    eq({}, first_ranges, "the replaced source is not asked")
    eq(1, #second_ranges, "the later source answers")
  end)
end)

-- Draft -------------------------------------------------------------------------------------------------

describe("relay's draft key in an attached buffer", function()
  it("in Visual mode sends relay_item's items for the selected lines as a draft, and leaves Visual mode", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source, ranges = object_source()
    shell_relay().attach(b, source)
    press("3GV5G<leader>as")
    local d = delivered(deliveries)
    eq({ { first = 3, last = 5 } }, ranges, "the source is handed the selected lines")
    eq(relay_item().items(source({ first = 3, last = 5 })), d.items, "relay_item's items, as relay_item built them")
    eq("draft", d.delivery)
    eq(nil, d.question)
    eq("n", vim.api.nvim_get_mode().mode, "Visual mode is left")
  end)

  it("a selection made upwards is the same lines", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source, ranges = object_source()
    shell_relay().attach(b, source)
    press("5GV3G<leader>as")
    delivered(deliveries)
    eq({ { first = 3, last = 5 } }, ranges)
  end)

  it("in Normal mode hands the source the whole buffer", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source, ranges = object_source()
    shell_relay().attach(b, source)
    press("<leader>as")
    local d = delivered(deliveries)
    eq({ { first = 1, last = #LINES } }, ranges)
    eq("draft", d.delivery)
  end)

  it("relay's draft-as-text key drafts the same items", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source = object_source()
    shell_relay().attach(b, source)
    press("3GV4G<leader>aS")
    local d = delivered(deliveries)
    eq(relay_item().items(source({ first = 3, last = 4 })), d.items)
    eq("draft", d.delivery)
  end)

  it("a real file's lines go as relay's ref and the context line, rendered by relay for the agent", function()
    local deliveries = use_relay()
    local b = review_buffer()
    shell_relay().attach(b, file_source(b, true))
    press("3GV4G<leader>as")
    local d = delivered(deliveries)
    eq({ kind = "ref", path = PATH, range = { first = 3, last = 4 } }, d.items[1])
    local line = ('PR #142 "Refactor auth" by alice · base bbbbbbb · head aaaaaaa · see: git diff %s...%s -- %s'):format(SHA_BASE, SHA_HEAD, PATH)
    truthy(d.text:find(line, 1, true), "the context line reaches the agent:\n" .. d.text)
  end)

  it("AS-070: display_path names a file as relay itself names it, under the cwd and outside it", function()
    use_relay()
    local relay_core = require("relay.core.item")
    for _, c in ipairs({
      { "/repo/src/auth.lua", "/repo" },
      { "/repo/.git/lookout/worktrees/o_r-142/src/auth.lua", "/repo/docs" },
      { "/repo-2/src/auth.lua", "/repo" },
      { "/repo/src/auth.lua", "/" },
    }) do
      eq(relay_core.display_path(c[1], c[2]), relay_item().display_path(c[1], c[2]), vim.inspect(c))
    end
  end)
end)

-- Ask ---------------------------------------------------------------------------------------------------

describe("relay's ask key in an attached buffer", function()
  it("offers relay's default questions and a typed one; a preset submits the items with that question", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source = object_source()
    shell_relay().attach(b, source)
    press("3GV5G<leader>aa")
    local ask = picker(1, "the question picker")
    local questions = require("relay").defaults.questions
    eq(#questions + 1, #ask.items, "relay's default questions, then the typed one")
    eq(questions, vim.list_slice(ask.items, 1, #questions))
    eq({}, deliveries, "nothing is sent before a question is chosen")
    ask.choose(2)
    local d = delivered(deliveries)
    eq("submit", d.delivery)
    eq(questions[2], d.question)
    eq(relay_item().items(source({ first = 3, last = 5 })), d.items)
  end)

  it("the typed choice asks for the question and submits the items with it", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source = object_source()
    shell_relay().attach(b, source)
    local prompts = {}
    with_input(function(opts, on_confirm)
      prompts[#prompts + 1] = opts.prompt
      on_confirm("Why is secure off?")
    end, function()
      press("<leader>aA")
      local ask = picker(1, "the question picker")
      ask.choose(#ask.items)
      local d = delivered(deliveries)
      eq(1, #prompts, "one question asked")
      eq("submit", d.delivery)
      eq("Why is secure off?", d.question)
      eq(relay_item().items(source({ first = 1, last = #LINES })), d.items)
    end)
  end)

  it("a dismissed picker, a dismissed input and a blank question send nothing", function()
    local deliveries = use_relay()
    local b = review_buffer()
    shell_relay().attach(b, object_source())
    local answers = { nil, "   " }
    local asked = 0
    with_input(function(_, on_confirm)
      asked = asked + 1
      on_confirm(answers[asked])
    end, function()
      press("<leader>aa")
      picker(1, "the first picker").cancel()
      for i = 2, 3 do
        press("<leader>aa")
        local ask = picker(i, "picker " .. i)
        ask.choose(#ask.items)
      end
      eq(2, asked, "the typed choice asked twice")
      nothing_delivered(deliveries)
    end)
  end)
end)

-- Basket ------------------------------------------------------------------------------------------------

describe("relay's add-to-basket key in an attached buffer", function()
  it("adds one text item to relay's basket: the selection's origin, the context line and the hunk fenced as a diff", function()
    local deliveries = use_relay()
    local b = review_buffer()
    local source = object_source()
    shell_relay().attach(b, source)
    press("3GV5G<leader>ab")
    local basket = basket_items("the basket to hold the selection")
    local items = relay_item().items(source({ first = 3, last = 5 }))
    eq({
      {
        kind = "text",
        origin = ("#142:%s:3-5 (head %s)"):format(PATH, SHA_HEAD),
        lang = "markdown",
        text = table.concat({ items[2].text, "", "```diff", items[1].text, "```" }, "\n"),
      },
    }, basket)
    nothing_delivered(deliveries)
  end)

  it("a real file's lines go into the basket as text (AD-10's accepted limit), cleaned of control characters", function()
    use_relay()
    local b = review_buffer()
    vim.api.nvim_buf_set_lines(b, 2, 3, true, { "local secure = '\27[31mred'" })
    shell_relay().attach(b, file_source(b, true))
    press("3GV4G<leader>ab")
    local basket = basket_items("the basket to hold the selection")
    eq({
      {
        kind = "text",
        origin = PATH .. ":3-4",
        lang = "markdown",
        text = table.concat({
          relay_item().context_line(pr_context()),
          "",
          "```lua",
          "local secure = '[31mred'",
          "local samesite = 'lax'",
          "```",
        }, "\n"),
      },
    }, basket)
  end)

  it("a real file's unsaved lines go into the basket marked unsaved", function()
    use_relay()
    local b = review_buffer()
    shell_relay().attach(b, file_source(b, false))
    press("3GV3G<leader>ab")
    local basket = basket_items("the basket to hold the selection")
    eq(PATH .. ":3 (unsaved)", basket[1].origin)
    truthy(vim.endswith(basket[1].text, "```lua\n" .. LINES[3] .. "\n```"), basket[1].text)
  end)

  it("a thread's quotes go into the basket under a fence longer than any inside them", function()
    use_relay()
    local b = review_buffer()
    local send = {
      context = pr_context(),
      selection = {
        kind = "thread",
        anchor = { kind = "lines", range = { first = 3, last = 3 } },
        opener = { author = { kind = "user", login = "bob" }, body = "Use ```secure = true```" },
        replies = {},
      },
    }
    shell_relay().attach(b, function()
      return send
    end)
    press("<leader>ab")
    local basket = basket_items("the basket to hold the thread")
    local items = relay_item().items(send)
    eq(("#142:%s:3 (GitHub thread)"):format(PATH), basket[1].origin)
    eq(table.concat({ items[2].text, "", "`````markdown", items[1].text, "`````" }, "\n"), basket[1].text, "the quote's own fence is four backticks")
  end)

  it("adding the same selection twice keeps one basket item (relay's own dedupe)", function()
    use_relay()
    local b = review_buffer()
    shell_relay().attach(b, object_source())
    press("3GV5G<leader>ab")
    basket_items("the first add")
    press("3GV5G<leader>ab")
    vim.wait(100)
    eq(1, #require("relay").basket().items)
  end)
end)
