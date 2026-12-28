-- orchestrator/review_loads: which load of a review tab wins. A tab reads its target, a view of it and a file for its
-- pane, each over awaits a later one may overtake; the tab is live all along, so its token does not tell. Every load
-- starts here and gets a function answering whether it is still the latest of its kind; one that is not changes and
-- says nothing.
--
--   target()     the target's files. It ends a view being read too: that is the target's before this one.
--   view(asked)  a view's files; `loading` is the view asked for until `view_read`, or until the target is read again.
--   pane()       claims the pane for a file, or for none. A key claims it as it is pressed, so its file wins over an
--                earlier key's still on its way. `reading_file` says which file the claim reads, `file` answers it
--                until `file_read` or a later claim.
--   ask()        numbers an R or a `:Review worktree` as it starts. `take(ask)` is false when the target a later one
--                resolved was taken already: of two the one asked later wins, whichever ends last.
--
-- No I/O and no flow: Review's flows call it.

local async = require("lookout.async")

local M = {}

---The file being read for the pane, and the line asked for.
---@alias lookout.review_loads.File { path: lookout.RepoPath, line: integer? }

---Whether the load it was given to is still the latest of its kind.
---@alias lookout.review_loads.Latest fun(): boolean

---@class lookout.review_loads.Loads
---@field target fun(self: lookout.review_loads.Loads): lookout.review_loads.Latest
---@field view fun(self: lookout.review_loads.Loads, asked: lookout.ReviewView): lookout.review_loads.Latest
---@field view_read fun(self: lookout.review_loads.Loads)
---@field loading fun(self: lookout.review_loads.Loads): lookout.ReviewView?
---@field pane fun(self: lookout.review_loads.Loads): lookout.review_loads.Latest
---@field reading_file fun(self: lookout.review_loads.Loads, file: lookout.review_loads.File)
---@field file_read fun(self: lookout.review_loads.Loads)
---@field file fun(self: lookout.review_loads.Loads): lookout.review_loads.File?
---@field ask fun(self: lookout.review_loads.Loads): integer
---@field take fun(self: lookout.review_loads.Loads, ask: integer): boolean
---@field taken fun(self: lookout.review_loads.Loads): integer   the ask taken last

---@return lookout.review_loads.Loads
function M.new()
  local latest = async.Generations.new()
  local view, file ---@type lookout.ReviewView?, lookout.review_loads.File?
  local asked, taken = 0, 0
  local loads = {}

  function loads:target()
    view = nil
    latest:drop("view")
    return latest:bump("target")
  end

  function loads:view(wanted)
    view = wanted
    return latest:bump("view")
  end

  function loads:view_read()
    view = nil
  end

  function loads:loading()
    return view
  end

  function loads:pane()
    file = nil
    return latest:bump("pane")
  end

  function loads:reading_file(wanted)
    file = wanted
  end

  function loads:file_read()
    file = nil
  end

  function loads:file()
    return file
  end

  function loads:ask()
    asked = asked + 1
    return asked
  end

  function loads:take(ask)
    if ask < taken then
      return false
    end
    taken = ask
    return true
  end

  function loads:taken()
    return taken
  end

  return loads
end

return M
