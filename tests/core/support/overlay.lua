-- An Overlay as plain tables, for the specs that decide one (core/overlay, orchestrator/overlay).

local M = {}

---Its marks as { [line] = { "kind:style:pr", … } }, in the order build returned them.
---@param ov lookout.Overlay
---@return table<integer, string[]>
function M.marks_by_line(ov)
  local out = {}
  for _, m in ipairs(ov.marks) do
    out[m.line] = out[m.line] or {}
    table.insert(out[m.line], ("%s:%s:%d"):format(m.kind, m.style, m.pr))
  end
  return out
end

---@param ov lookout.Overlay
---@return table<integer, string>
function M.labels_by_line(ov)
  local out = {}
  for _, l in ipairs(ov.labels) do
    out[l.line] = l.text
  end
  return out
end

return M
