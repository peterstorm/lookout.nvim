-- relay.nvim with its transport replaced by a capturing agent, and what the message it received says: for the specs
-- of what lookout answers relay (tests/acceptance/integrations_spec.lua, tests/wiring/integrations_wiring_spec.lua,
-- tests/shell/relay_spec.lua).
--
--   local agent = require("acceptance.support.relay_agent")
--   local deliveries = agent.use_relay()
--   agent.send_lines(win, 47, 47)
--   local d = agent.delivered(deliveries)
--   local at = agent.expect_line(d, "src/auth.lua:47 @ 1234567 (PR #142 head)", "the origin")
--   eq({ "+x" }, agent.block_after(agent.lines_of(d.text), at).lines)

local world = require("support.world")
local driver = require("support.driver")
local screen = require("acceptance.support.review_screen")
local rw = require("acceptance.support.review_world")

local M = {}

---@class relay_agent.Delivery
---@field items table[]      the relay.Item list of the payload
---@field delivery string    "draft" | "submit"
---@field question string?
---@field text string        the message relay rendered for the agent

---Loads relay.nvim from its pinned checkout, its session discovery answering one Claude pane in the cwd and its tmux
---adapter recording each delivery, and runs relay's own setup with its default keys and `opts`. Returns the deliveries,
---in order.
---@param opts table?
---@return relay_agent.Delivery[]
function M.use_relay(opts)
  world.use_deps({ "relay.nvim" })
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
---@param deliveries relay_agent.Delivery[]
---@return relay_agent.Delivery
function M.delivered(deliveries)
  local d = driver.wait_for("relay to deliver to the agent", function()
    return deliveries[1]
  end)
  driver.settle(200)
  eq(1, #deliveries, "one delivery per key press")
  return d
end

---@param text string
---@return string[]
function M.lines_of(text)
  return vim.split(text, "\n", { plain = true })
end

---The row of the first line that is `expected`, alone or as relay's numbered item header ("2. <line>").
---@param lines string[]
---@param expected string
---@return integer?
function M.line_index(lines, expected)
  for i, line in ipairs(lines) do
    if line == expected or line:match("^%d+%. (.*)$") == expected then
      return i
    end
  end
  return nil
end

---The row of the message's line that is exactly `expected`; raises when it has none.
---@param d relay_agent.Delivery
---@param expected string
---@param what string
---@return integer
function M.expect_line(d, expected, what)
  local at = M.line_index(M.lines_of(d.text), expected)
  if at == nil then
    error(("%s: no line %q in the message the agent received:\n%s"):format(what, expected, d.text), 2)
  end
  return at
end

---The fenced block under row `at`, an item's origin or an attribution: its fence, info string and inner lines. The
---item's context line, when it is there, stands between.
---@param lines string[]
---@param at integer
---@return { fence: string, info: string, lines: string[] }?
function M.block_after(lines, at)
  if (lines[at + 1] or ""):find(" · see: git ", 1, true) then
    at = at + 1
  end
  local fence, info = (lines[at + 1] or ""):match("^(```+)(.*)$")
  if fence == nil then
    return nil
  end
  for j = at + 2, #lines do
    if lines[j] == fence then
      return { fence = fence, info = info, lines = vim.list_slice(lines, at + 2, j - 1) }
    end
  end
  return nil
end

---The context line of `pr`'s file `path` (types/relay.lua), spelled out.
---@param pr review_world.Pr
---@param path string
---@param title string?   the title as it must arrive (default: pr.title)
---@return string
function M.pr_line(pr, path, title)
  return ('PR #%d "%s" by %s · base %s · head %s · see: git diff %s...%s -- %s'):format(
    pr.number,
    title or pr.title,
    pr.author,
    rw.short(pr.base),
    rw.short(pr.head),
    pr.base,
    pr.head,
    path
  )
end

---Selects lines first..last of `win` (folds open) and presses relay's draft key on the selection.
---@param win integer
---@param first integer
---@param last integer
function M.send_lines(win, first, last)
  vim.api.nvim_set_current_win(win)
  driver.press(("zR%dGV%dG<leader>as"):format(first, last))
end

---K on `line` of `win`; returns the window, other than `win` and the panel (which lists the threads too), whose
---lookout buffer shows `needle` (the thread's peek).
---@param win integer
---@param line integer
---@param needle string
---@return integer
function M.peek_thread(win, line, needle)
  require("acceptance.support.comments_world").wait_signs(win, { line }) -- K on a line without a thread is the hover
  screen.focus(win, line)
  driver.press("K")
  return driver.wait_for("the thread's peek", function()
    local panel = screen.panel()
    for _, other in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local buf = vim.api.nvim_win_get_buf(other)
      if other ~= win and other ~= panel and screen.is_safe(buf) and table.concat(screen.buf_lines(buf), "\n"):find(needle, 1, true) then
        return other
      end
    end
    return nil
  end)
end

return M
