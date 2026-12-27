-- tests/support/view.lua: the view specs' scaffolding, so the float-cleanup rule they share holds.
require("support.world") -- its after-each cleanup closes every tab and window
local view = require("support.view")

---Opens a float over `buf` (a fresh scratch buffer holding `lines` by default) in the current tab.
---@param lines string[]?
---@return integer win
local function open_float(lines)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines or { "x" })
  return vim.api.nvim_open_win(buf, false, { relative = "editor", row = 1, col = 1, width = 10, height = 1 })
end

describe("support.view", function()
  it("config answers the parsed Config and raises naming a parse error", function()
    eq("table", type(view.config()))
    local ok, e = pcall(view.config, { keys = { next_hunk = 7 } })
    eq(false, ok)
    truthy(tostring(e):find("next_hunk", 1, true), tostring(e))
  end)

  it("floats lists the current tab's floats with their lines, a given tab's, or every tab's", function()
    local here = open_float({ "here" })
    local first = vim.api.nvim_get_current_tabpage()
    vim.cmd("tabnew")
    local there = open_float({ "there" })
    eq({ { win = there, buf = vim.api.nvim_win_get_buf(there), lines = { "there" } } }, view.floats())
    eq({ here }, vim.tbl_map(function(f)
      return f.win
    end, view.floats({ tab = first })))
    local all = vim.tbl_map(function(f)
      return f.win
    end, view.floats({ tab = "all" }))
    table.sort(all)
    eq({ here, there }, all)
  end)

  it("tidy closes every float after a body that fails, runs `after`, then re-raises the body's error with its traceback", function()
    local after = 0
    local ok, e = pcall(view.tidy(function()
      open_float()
      vim.cmd("tabnew")
      open_float()
      error("the body failed")
    end, function()
      eq({}, view.floats({ tab = "all" }), "floats already closed when after runs")
      after = after + 1
    end))
    eq(false, ok)
    truthy(tostring(e):find("the body failed", 1, true) and tostring(e):find("stack traceback", 1, true), tostring(e))
    eq(1, after)
    eq({}, view.floats({ tab = "all" }))
  end)

  it("tidy answers nothing and closes the floats a passing body left", function()
    view.tidy(function()
      open_float()
    end)()
    eq({}, view.floats({ tab = "all" }))
  end)
end)
