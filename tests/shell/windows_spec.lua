-- shell/windows: a change that runs the user's autocommands happens whatever those raise, their error surfacing
-- once; Neovim's own refusal raises and changes nothing.

local patch = require("support.patch")

local function windows()
  return require("lookout.shell.windows")
end

---Runs `body` with an autocommand on `event` that raises; answers what surfaced.
---@param event string
---@param body fun()
---@return string[]
local function raising(event, body)
  local id = vim.api.nvim_create_autocmd(event, {
    callback = function()
      error("the user's " .. event)
    end,
  })
  local ok, surfaced = pcall(require("support.defects").surfaced_by, body)
  vim.api.nvim_del_autocmd(id)
  assert(ok, surfaced)
  return surfaced
end

---@param surfaced string[]
---@param event string
local function said_once(surfaced, event)
  eq(1, #surfaced, event .. ": " .. vim.inspect(surfaced))
  truthy(surfaced[1]:find("the user's " .. event, 1, true), surfaced[1])
end

after_each_check(function()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  vim.wo.winfixbuf = false
  vim.cmd("enew!")
end)

local function buffer()
  return vim.api.nvim_create_buf(true, false)
end

local EDITOR = { relative = "editor", row = 0, col = 0, width = 5, height = 2 }

describe("windows.show", function()
  for _, event in ipairs({ "BufLeave", "BufWinLeave", "BufHidden", "BufEnter", "BufWinEnter" }) do
    it("shows the buffer though a " .. event .. " autocommand raises, whose error surfaces once", function()
      local win, a, b = vim.api.nvim_get_current_win(), buffer(), buffer()
      vim.api.nvim_win_set_buf(win, a)
      local surfaced = raising(event, function()
        windows().show(win, b)
      end)
      eq(b, vim.api.nvim_win_get_buf(win))
      eq(true, vim.api.nvim_buf_is_loaded(a), "the buffer it showed is hidden")
      said_once(surfaced, event)
    end)
  end

  it("keeps the unsaved changes of the buffer it hides, 'hidden' set or not", function()
    patch.with_patched(patch.field(vim.o, "hidden", false), function()
      local win, a = vim.api.nvim_get_current_win(), buffer()
      vim.api.nvim_win_set_buf(win, a)
      vim.api.nvim_buf_set_lines(a, 0, -1, false, { "unsaved" })
      windows().show(win, buffer())
      eq({ true, { "unsaved" } }, { vim.bo[a].modified, vim.api.nvim_buf_get_lines(a, 0, -1, false) })
      vim.bo[a].modified = false
    end)
  end)

  it("raises, the window as it was, when Neovim refuses", function()
    local win, a, b = vim.api.nvim_get_current_win(), buffer(), buffer()
    vim.api.nvim_win_set_buf(win, a)
    vim.wo[win].winfixbuf = true
    local ok, err = pcall(windows().show, win, b)
    eq(false, ok)
    truthy(tostring(err):find("E1513", 1, true), tostring(err))
    eq(a, vim.api.nvim_win_get_buf(win))
  end)
end)

describe("windows.diff", function()
  it("switches diff mode though an OptionSet autocommand raises, whose error surfaces at most once", function()
    local win = vim.api.nvim_get_current_win()
    for _, on in ipairs({ true, true, false, false }) do
      local surfaced = raising("OptionSet", function()
        windows().diff(win, on)
      end)
      eq(on, vim.wo[win].diff)
      truthy(#surfaced <= 1, vim.inspect(surfaced))
    end
  end)
end)

describe("windows.open, close, wipe and enter", function()
  it("happen though an autocommand raises, whose error surfaces once", function()
    local buf, here, win = buffer(), vim.api.nvim_get_current_win(), nil
    said_once(raising("BufWinEnter", function()
      win = windows().open(buf, EDITOR)
    end), "BufWinEnter")
    eq({ buf, here }, { vim.api.nvim_win_get_buf(win), vim.api.nvim_get_current_win() }, "open, not entered")
    said_once(raising("WinEnter", function()
      windows().enter(win)
    end), "WinEnter")
    eq(win, vim.api.nvim_get_current_win())
    vim.api.nvim_set_current_win(here)
    said_once(raising("WinClosed", function()
      windows().close(win)
    end), "WinClosed")
    eq(false, vim.api.nvim_win_is_valid(win))
    raising("BufWipeout", function() -- Neovim shows this one itself
      windows().wipe(buf)
    end)
    eq(false, vim.api.nvim_buf_is_valid(buf))
  end)

  it("a list float is replaced by its next one though a WinClosed autocommand raises, whose error surfaces once", function()
    local cfg = require("lookout.core.config").parse({}).value
    local open = require("lookout.shell.list_float").new({ view = "log", title = "t", what = "the list", cursor = "first" })
    local first = open({ "one" }, cfg)
    local second
    said_once(raising("WinClosed", function()
      second = open({ "two" }, cfg)
    end), "WinClosed")
    eq({ false, true }, { vim.api.nvim_win_is_valid(first.win), vim.api.nvim_win_is_valid(second.win) })
    windows().close(second.win)
  end)

  it("closing what was never opened, or closing or wiping what is gone, does nothing", function()
    windows().close(nil)
    local buf = buffer()
    local win = windows().open(buf, EDITOR)
    for _ = 1, 2 do
      windows().close(win)
      windows().wipe(buf)
    end
  end)

  it("raise what Neovim refuses: a window it has no place for, the last one closed", function()
    local buf, wins = buffer(), #vim.api.nvim_list_wins()
    eq(false, (pcall(windows().open, buf, { relative = "nowhere" })))
    eq(wins, #vim.api.nvim_list_wins())
    local last = vim.api.nvim_get_current_win()
    eq(false, (pcall(windows().close, last)))
    eq(true, vim.api.nvim_win_is_valid(last))
  end)
end)
