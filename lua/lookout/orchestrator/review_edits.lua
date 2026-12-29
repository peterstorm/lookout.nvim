-- orchestrator/review_edits: the edits of a branch review's files, taken one file at a time in the order they were made
-- (FR-064). One per tab. An edit's relocations start from the content the one before left, so a file's edits never
-- overlap; of those made while one is being taken only the last is taken after it.

local async = require("lookout.async")

local M = {}

---@param live lookout.Token
---@param take fun(snap: lookout.BufferSnapshot)   awaits; runs in a flow of the tab's
---@param log fun(line: string)   given each defect, with its traceback
---@return fun(snap: lookout.BufferSnapshot) edited   `snap` is of a file of the working tree
function M.new(live, take, log)
  local taking = {} ---@type table<lookout.RepoPath, { next: lookout.BufferSnapshot? }>

  return function(snap)
    local path = assert(snap.path, "review_edits: an edit is of a file of the working tree")
    if taking[path] then
      taking[path].next = snap
      return
    end
    local running = {}
    taking[path] = running
    async.view(live, function()
      local at = snap ---@type lookout.BufferSnapshot?
      while at do
        running.next = nil
        take(at)
        at = running.next
      end
      taking[path] = nil
    end, {
      log = log,
      on_defect = function()
        taking[path] = nil
      end,
    })
  end
end

return M
