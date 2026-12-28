-- The lookout map a buffer holds for a key, for the view specs: one place that knows how Neovim reports a
-- buffer map, on every supported version (NFR-024).
--
--   local keymap = require("support.keymap")
--   keymap.lookout_map(buf, "n", "<C-s>")   -- the map's nvim_buf_get_keymap entry, or nil
--
-- A control key such as `<C-s>` is stored in its modifier form (lhsraw "\128\252\4S"); 0.11+ also gives
-- its plain control byte as lhsrawalt, 0.10 does not. Both forms read back as the same key name through
-- keytrans(), so the key is matched by name as well as by its bytes.

local M = {}

---The buffer-local map `buf` holds for `lhs` in `mode` whose desc starts with "lookout", or nil.
---@param buf integer
---@param mode string
---@param lhs string
---@return table?
function M.lookout_map(buf, mode, lhs)
  local want = vim.api.nvim_replace_termcodes(lhs, true, true, true)
  local want_name = vim.fn.keytrans(want)
  for _, m in ipairs(vim.api.nvim_buf_get_keymap(buf, mode)) do
    local raw = m.lhsraw or vim.api.nvim_replace_termcodes(m.lhs, true, true, true)
    local hit = raw == want or m.lhsrawalt == want or vim.fn.keytrans(raw) == want_name
    if hit and type(m.desc) == "string" and m.desc:find("^lookout") then
      return m
    end
  end
  return nil
end

---lookout_map in normal mode.
---@param buf integer
---@param lhs string
---@return table?
function M.normal_map(buf, lhs)
  return M.lookout_map(buf, "n", lhs)
end

return M
