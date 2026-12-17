-- The telescope backend of shell/picker.lua (AD-11), required only once telescope loads. The prompt
-- title is the pick's header, else `lookout`; entries keep the pick's order and show their labels; the
-- previewer shows the selected entry's precomputed lines in a fresh safe_buf buffer (wiped when the next
-- selection replaces it), so it runs no async work and every line is sanitized (AD-8). The choice is
-- answered after the picker closed: the entry `<CR>` (select_default) chose, or nil for any way the
-- prompt goes away (<C-c>, <Esc>, leaving it, and after a `<CR>` too). Answers are scheduled in the
-- order they happen and `answer` comes once-guarded from shell/picker.lua, so the first one wins.

local safe_buf = require("lookout.shell.safe_buf")

local M = {}

---Shows `entry`'s preview in telescope's preview window.
---@param entry { value: lookout.PickerEntry }
---@param status { layout: { preview: { winid: integer } } }
local function show_preview(_, entry, status)
  local made = safe_buf.create({ kind = "scratch" })
  safe_buf.set_lines(made.bufnr, 0, -1, entry.value.preview)
  vim.bo[made.bufnr].modifiable = false
  -- as telescope's own previewers swap buffers: without autocommands, so no handler sees a half-shown one
  require("telescope.utils").win_set_buf_noautocmd(status.layout.preview.winid, made.bufnr)
end

---@param pick lookout.Pick
---@param answer fun(entry: lookout.PickerEntry?)   keeps the first answer only
function M.pick(pick, answer)
  local actions = require("telescope.actions")
  local action_state = require("telescope.actions.state")
  local conf = require("telescope.config").values

  ---@param entry lookout.PickerEntry?
  local function answer_later(entry)
    vim.schedule(function()
      answer(entry)
    end)
  end

  require("telescope.pickers")
    .new({}, {
      prompt_title = pick.header or "lookout",
      finder = require("telescope.finders").new_table({
        results = pick.items,
        ---@param item lookout.PickerItem
        entry_maker = function(item)
          return { value = item.entry, display = item.label, ordinal = item.label }
        end,
      }),
      sorter = conf.generic_sorter({}),
      previewer = require("telescope.previewers").new({ title = "lookout preview", preview_fn = show_preview }),
      attach_mappings = function(prompt_bufnr)
        vim.api.nvim_create_autocmd("BufWipeout", {
          buffer = prompt_bufnr,
          once = true,
          callback = function()
            answer_later(nil)
          end,
        })
        actions.select_default:replace(function()
          local selected = action_state.get_selected_entry()
          answer_later(selected and selected.value)
          actions.close(prompt_bufnr)
        end)
        return true
      end,
    })
    :find()
end

return M
