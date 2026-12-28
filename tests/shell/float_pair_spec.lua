-- shell/float_pair: the two floats of one tab that the thread and the submit view are, over real windows. What each
-- view puts in them is in thread_view_spec and submit_view_spec.
--   open   a read-only float above a text area; the cursor goes to the text area only in the current tab
--   gone   runs once, a tick after a float was closed another way than close, while `of` still answers the pair
--   close  closes both floats and reports nothing

require("support.world")

local view = require("support.view")
local driver = require("support.driver")
local case = view.case

---Lets scheduled callbacks (WinClosed handlers) run.
local function settle()
  driver.settle(30)
end

---@return integer
local function this_tab()
  return vim.api.nvim_get_current_tabpage()
end

---Opens a pair in `tab`; its `gone` calls are recorded and close it.
---@param pairs_of lookout.FloatPairs
---@param tab integer
---@return lookout.FloatPair pair
---@return table[] gone   each call: the pair it was given, whether `of` answered it, whether it was whole
local function open(pairs_of, tab)
  local gone = {}
  local pair = pairs_of.open(tab, {
    layout = pairs_of.layout(3, "above", "below"),
    held = "held",
    area = { name = "pair", lines = { "typed" }, write = function() return true end, discard = function() end },
    gone = function(pair)
      gone[#gone + 1] = { pair = pair, recorded = pairs_of.of(tab) == pair, whole = require("lookout.shell.float_pair").whole(pair) }
      pairs_of.close(tab)
    end,
  })
  return pair, gone
end

---@return lookout.FloatPairs
local function new()
  return require("lookout.shell.float_pair").new({ group = "lookout_float_pair_spec", lower_rows = 4 })
end

describe("float_pair", function()
  case("opens a read-only float above a text area with the cursor in it, recorded with what its view holds", function()
    local pairs_of = new()
    local pair = open(pairs_of, this_tab())
    eq(pair.lower.win, vim.api.nvim_get_current_win())
    eq({ false, true }, { vim.bo[pair.upper.bufnr].modifiable, vim.bo[pair.lower.bufnr].modifiable })
    eq({ "typed" }, vim.api.nvim_buf_get_lines(pair.lower.bufnr, 0, -1, false))
    local above, below = vim.api.nvim_win_get_config(pair.upper.win), vim.api.nvim_win_get_config(pair.lower.win)
    eq({ 3, 4 }, { above.height, below.height })
    truthy(above.row + above.height + 2 <= below.row, "the two do not overlap, borders included")
    truthy(rawequal(pair, pairs_of.of(this_tab())))
    eq("held", pair.held)
    eq(true, require("lookout.shell.float_pair").whole(pair))
  end)

  case("in a tab that is not current it opens there and leaves the cursor where it is", function()
    local pairs_of, first = new(), this_tab()
    vim.cmd("tabnew")
    local here = vim.api.nvim_get_current_win()
    local pair = open(pairs_of, first)
    eq(here, vim.api.nvim_get_current_win())
    eq(first, vim.api.nvim_win_get_tabpage(pair.lower.win))
    pairs_of.close(first)
    vim.cmd("tabclose")
  end)

  case("either float closed another way reports once, a tick later, the pair still recorded", function()
    for _, which in ipairs({ "upper", "lower" }) do
      local pairs_of = new()
      local pair, gone = open(pairs_of, this_tab())
      vim.api.nvim_win_close(pair[which].win, true)
      eq({}, gone, which .. ": nothing while the close is in progress")
      settle()
      eq(1, #gone, which)
      truthy(rawequal(pair, gone[1].pair))
      eq({ true, false }, { gone[1].recorded, gone[1].whole })
      eq({}, view.floats(), which .. ": both closed")
      eq(nil, pairs_of.of(this_tab()))
    end
  end)

  case("close, and a pair another replaced in the same tick, report nothing", function()
    local pairs_of = new()
    local _, closed = open(pairs_of, this_tab())
    pairs_of.close(this_tab())
    local first, replaced = open(pairs_of, this_tab())
    vim.api.nvim_win_close(first.upper.win, true)
    pairs_of.close(this_tab())
    local second = open(pairs_of, this_tab())
    settle()
    eq({ {}, {} }, { closed, replaced })
    truthy(rawequal(second, pairs_of.of(this_tab())), "the second pair is untouched")
    eq(2, #view.floats())
    pairs_of.close(this_tab())
    pairs_of.close(this_tab())
  end)

  case("map binds a key in both floats, and nothing for a key that is off", function()
    local float_pair = require("lookout.shell.float_pair")
    local pair = open(new(), this_tab())
    local pressed = 0
    float_pair.map(pair, "Q", function() pressed = pressed + 1 end, "count")
    float_pair.map(pair, nil, error, "nothing")
    for _, part in ipairs({ pair.upper, pair.lower }) do
      vim.api.nvim_set_current_win(part.win)
      driver.press("Q")
    end
    eq(2, pressed)
  end)
end)
