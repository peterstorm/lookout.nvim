-- The pinned telescope as a user meets it: its prompt, its entries, keys typed into it.
--
--   local telescope = require("support.telescope")
--   it("…", telescope.wide(function()
--     world.use_deps(telescope.DEPS); …
--     local tp = telescope.wait_picker(3)
--     eq({ "#142 …" }, telescope.displayed(tp)); telescope.prompt_keys("<CR>"); telescope.wait_closed()
--   end))

local driver = require("support.driver")
local view = require("support.view")

local M = {}

M.DEPS = { "plenary.nvim", "telescope.nvim" }

local function prompt_buf()
  return vim.iter(vim.api.nvim_list_bufs()):find(function(b)
    return vim.api.nvim_buf_is_valid(b) and vim.bo[b].filetype == "TelescopePrompt"
  end)
end

---The telescope picker, once its prompt is open.
---@return table
function M.wait_open()
  return require("telescope.actions.state").get_current_picker(driver.wait_for("the telescope prompt", prompt_buf))
end

---The open telescope picker, once it lists `count` entries.
---@param count integer
---@return table
function M.wait_picker(count)
  local tp = M.wait_open()
  driver.wait_for(count .. " telescope entries", function()
    return type(tp.manager) == "table" and tp.manager:num_results() == count
  end)
  return tp
end

---What the picker's results show, in order.
---@param tp table
---@return string[]
function M.displayed(tp)
  local out = {}
  for e in tp.manager:iter() do
    out[#out + 1] = type(e.display) == "function" and e.display(e) or e.display
  end
  return out
end

---Keys typed into the prompt in Insert mode: a "x" feed ends Insert mode, so re-enter it with "A".
---@param lhs string
function M.prompt_keys(lhs)
  vim.api.nvim_feedkeys("", "x", false)
  driver.press("A" .. lhs)
end

---Waits until no prompt is left and no float is open.
function M.wait_closed()
  driver.wait_for("telescope to close", function()
    return prompt_buf() == nil and #view.floats({ tab = "all" }) == 0
  end)
end

---`body` on a screen wide enough for telescope's previewer (hidden below 120 columns). After it, failed or not, every
---float is closed, Insert mode left and the screen size restored.
---@param body fun()
---@return fun()
function M.wide(body)
  return function()
    local columns, lines = vim.o.columns, vim.o.lines
    vim.o.columns, vim.o.lines = 200, 50
    view.tidy(body, function()
      vim.cmd("stopinsert")
      vim.o.columns, vim.o.lines = columns, lines
    end)()
  end
end

return M
