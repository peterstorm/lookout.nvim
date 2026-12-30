-- shell/relay: the optional relay.nvim bridge (ADR-0036, FR-151, FR-152). `offer` gives relay the source that
-- answers for lookout's buffers; relay asks it for every selection it sends or adds to its basket, by key,
-- command or Lua. Here: what the source is asked, what its answers become, and what is said of a relay that is
-- absent, broken or too old. relay.nvim runs from its pinned checkout with its transport replaced by a capturing
-- agent (acceptance/support/relay_agent.lua); every other relay module is relay's own.

local world = require("support.world")
local agent = require("acceptance.support.relay_agent")
local driver = require("support.driver")
local patch = require("support.patch")

local press, delivered = driver.press, agent.delivered

local SHA_BASE, SHA_HEAD = ("b"):rep(40), ("a"):rep(40)
local PATH = "src/auth.lua"
local LINES = { "local M = {}", "", "local secure = false", "local samesite = 'lax'", "", "return M" }
local CONTEXT = {
  kind = "pr",
  path = PATH,
  pr = { number = 142, title = "Refactor auth", author = { kind = "user", login = "alice" } },
  base = SHA_BASE,
  head = SHA_HEAD,
}

local function shell_relay()
  return require("lookout.shell.relay")
end

local function item_of(send)
  return require("lookout.core.relay_item").item(send)
end

---What the head's lines `range` send.
local function object_send(range, lines)
  return {
    context = CONTEXT,
    selection = { kind = "object", side = "head", commit = SHA_HEAD, range = range, diff = { kind = "unchanged", lines = lines or { " x" } } },
  }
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

---A bridge and what it notified.
local function bridge()
  local said = {}
  return shell_relay().new(function(msg, level)
    said[#said + 1] = { msg = msg, level = level }
  end), said
end

---relay set up, its source answering `answer(press)` for the buffer `b` alone: the presses it was asked about, and
---the deliveries.
local function offered(b, answer)
  local deliveries, presses = agent.use_relay(), {}
  bridge().offer(function(p)
    if p.bufnr ~= b then
      return nil
    end
    presses[#presses + 1] = p
    return answer(p)
  end)
  return presses, deliveries
end

describe("relay.offer: what the source is asked", function()
  it("a key in Visual mode, a key in Normal mode and a command each ask with their lines", function()
    local b = review_buffer()
    local presses, deliveries = offered(b, function(p)
      return object_send(p.range)
    end)
    press("3GV5G<leader>as")
    press("5GV3G<leader>as")
    press("<leader>as")
    vim.cmd("2,4RelaySend")
    local text = table.concat(LINES, "\n", 3, 5)
    eq({
      { bufnr = b, range = { first = 3, last = 5 }, text = text, inline = false },
      { bufnr = b, range = { first = 3, last = 5 }, text = text, inline = false },
      { bufnr = b, range = { first = 1, last = #LINES }, text = table.concat(LINES, "\n"), inline = false },
      { bufnr = b, range = { first = 2, last = 4 }, text = table.concat(LINES, "\n", 2, 4), inline = false },
    }, presses)
    eq(4, #deliveries)
  end)

  it("a selection cutting through its lines, and a send asking for the text, ask for the text inline", function()
    local b = review_buffer()
    local presses = offered(b, function(p)
      return object_send(p.range)
    end)
    press("3G0wviw<leader>as")
    press("3GV<leader>aS")
    vim.cmd("3RelaySend!")
    eq({ "secure", LINES[3], LINES[3] }, vim.tbl_map(function(p)
      return p.text
    end, presses))
    for _, p in ipairs(presses) do
      eq(true, p.inline)
    end
  end)
end)

describe("relay.offer: what the answer becomes", function()
  it("drafts, asks with the user's own questions and collects the one item relay_item builds", function()
    local b = review_buffer()
    local _, deliveries = offered(b, function(p)
      return object_send(p.range)
    end)
    require("relay").setup({ questions = { "Is this safe?" }, replies = { enabled = false }, ui = { picker = "native" } })
    local expected = { item_of(object_send({ first = 3, last = 5 })) }
    press("3GV5G<leader>as")
    eq({ expected, "draft" }, { deliveries[1].items, deliveries[1].delivery })
    press("3GV5G<leader>aa")
    local ask = world.selects()[1]
    eq("Is this safe?", ask.items[1])
    ask.choose(1)
    eq({ expected, "submit", "Is this safe?" }, { deliveries[2].items, deliveries[2].delivery, deliveries[2].question })
    press("3GV5G<leader>ab")
    vim.cmd("3,5RelayAdd")
    eq(expected, require("relay").basket().items, "added twice, kept once")
  end)

  it("a buffer that is not lookout's is relay's own", function()
    local _, deliveries = offered(-1, error)
    review_buffer()
    press("3GV4G<leader>as")
    local d = delivered(deliveries)
    eq({ { kind = "text", origin = "[No Name]", lang = "", range = { first = 3, last = 4 }, text = table.concat(LINES, "\n", 3, 4) } }, d.items)
  end)

  it("a source that can send nothing, or only blank lines, sends nothing, and relay says why", function()
    local b = review_buffer()
    local why
    local _, deliveries = offered(b, function(p)
      if why then
        return nil, why
      end
      return object_send(p.range, { " " })
    end)
    press("2GV<leader>as")
    why = "the review's diff gave no answer"
    press("<leader>ab")
    eq({}, deliveries)
    eq({}, require("relay").basket().items)
    eq(
      { "relay: nothing sent, lookout: nothing selected", "relay: nothing sent, lookout: the review's diff gave no answer" },
      vim.tbl_map(function(n)
        return n.msg
      end, world.notifications())
    )
  end)

  it("offering again replaces the source", function()
    local b = review_buffer()
    offered(b, error)
    local asked = 0
    bridge().offer(function(p)
      asked = asked + 1
      return object_send(p.range)
    end)
    press("<leader>as")
    eq(1, asked)
  end)
end)

describe("relay.offer and relay.state without a relay that takes a source", function()
  local function refuse() end

  it("an absent relay is not loaded, and nothing is said", function()
    eq({}, vim.api.nvim_get_runtime_file("lua/relay/init.lua", false), "precondition: relay is not installed")
    local b, said = bridge()
    b.offer(refuse)
    eq({ kind = "absent" }, shell_relay().state())
    eq(nil, package.loaded["relay"])
    eq({}, said)
  end)

  it("a relay that raises while it loads is told once, on one line, never taken for absent", function()
    package.preload["relay"] = function()
      error("relay: broken\n install\27[31m", 0)
    end
    local b, said = bridge()
    local ok, err = pcall(function()
      b.offer(refuse)
      package.loaded["relay"] = nil -- LuaJIT leaves its loading sentinel behind a loader that raised
      b.offer(refuse)
      package.loaded["relay"] = nil
      eq("broken", shell_relay().state().kind)
    end)
    package.preload["relay"], package.loaded["relay"] = nil, nil
    assert(ok, err)
    eq({ { msg = "lookout: relay.nvim sends review files without their review: it failed to load: relay: broken install[31m", level = vim.log.levels.WARN } }, said)
  end)

  it("a relay too old to take a source is told once, naming the way out", function()
    local b, said = bridge()
    patch.with_patched(patch.field(package.loaded, "relay", { send = function() end }), function()
      eq({ kind = "outdated" }, shell_relay().state())
      b.offer(refuse)
      b.offer(refuse)
    end)
    eq(1, #said)
    truthy(said[1].msg:find("update relay.nvim", 1, true), said[1].msg)
  end)
end)
