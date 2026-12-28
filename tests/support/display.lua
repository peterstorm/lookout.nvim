-- What a user reads on screen, for the safe-display specs (NFR-021, AD-30): whether a text carries a
-- control character, and a float's title or footer as one string.
--
--   local display = require("support.display")
--   truthy(not display.has_control(line, { tab = true }), "a buffer line may keep its tabs")
--   truthy(not display.has_control(message), "a notification holds no control character, not even a tab")
--   eq("lookout preview", display.win_title(win))
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s12, s13, s15, s24, s25):
--   has_control(s, opts?)  path_spec and result_spec's has_control (a tab counts) is has_control(s);
--                          the copies in text_spec, relay_item_spec, safe_display_spec, safe_buf_spec,
--                          object_buf_spec, overlay_view_spec, picker_spec, start_picker_spec and
--                          submit_view_spec (a tab allowed) are shows_control(s).
--   title_text(v)          the chunk join inside review_world's float_title, comments_world.title,
--                          overlay_world.floats and target_spec's preview_float: a string as is, a
--                          list of [text, hl] chunks (or bare strings) joined, nil as "".
--   win_title(win)         every `title_of(win)` copy (composer, submit_view, safe_display, peek,
--                          thread_view, picker): title_text of the window's config title.
--                          help_view and log_view's trimmed copies are vim.trim(win_title(win)).
--   win_footer(win)        the same for the footer.

local M = {}

---@class support.display.ControlOpts
---@field tab boolean?  a tab is allowed (it is still a C0 character)

---Whether `s` holds a control character: C0 (NUL to US, the tab too unless opts.tab), DEL, or a C1
---character in its UTF-8 form (U+0080 to U+009F, "\194\128" to "\194\159").
---@param s string
---@param opts support.display.ControlOpts?
---@return boolean
function M.has_control(s, opts)
  local c0 = (opts and opts.tab) and "[%z\1-\8\10-\31\127]" or "[%z\1-\31\127]"
  return s:find(c0) ~= nil or s:find("\194[\128-\159]") ~= nil
end

---Whether a buffer line holds a control character it may not: has_control, a tab allowed.
---@param s string
---@return boolean
function M.shows_control(s)
  return M.has_control(s, { tab = true })
end

---A float title or footer as one string: `v` as Neovim answers it (a string, or a list of [text, hl]
---chunks, a chunk possibly a bare string), "" when nil.
---@param v string|(string|[string, string?])[]|nil
---@return string
function M.title_text(v)
  if type(v) == "table" then
    return table.concat(vim.tbl_map(function(chunk)
      return type(chunk) == "table" and tostring(chunk[1] or "") or tostring(chunk)
    end, v))
  end
  return v and tostring(v) or ""
end

---Window `win`'s title as one string ("" when it has none).
---@param win integer
---@return string
function M.win_title(win)
  return M.title_text(vim.api.nvim_win_get_config(win).title)
end

---Window `win`'s footer as one string ("" when it has none).
---@param win integer
---@return string
function M.win_footer(win)
  return M.title_text(vim.api.nvim_win_get_config(win).footer)
end

return M
