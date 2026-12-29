-- setup/review_seam: the one seam between the review wiring and the wiring after it (AD-1: orchestrators never
-- require each other; init.lua's own part, handed to the wiring modules as deps.reviews).
--
-- One module provides each Session's lookout.ReviewParts (wiring/review: its Review, review keys, Store and pane),
-- built at the Session's first `parts` call; every on_parts subscriber (wiring/comments, wiring/history) runs with
-- them, in attach order, before `parts` answers, so a subscriber's review:on_open is in place before the first tab
-- opens. One module provides each Session's catch-up (wiring/history); `catch_up` asks it at each call, so the
-- Targets built inside the parts reach History's catch-up without either module requiring the other. `complete`
-- raises at setup when either has no provider, so no key press ever meets the gap.
--
-- A tab is one Review's: `of_tab` answers whose, and `tabs` lists every open review tab, whatever its Session.

local async = require("lookout.async")
local registration = require("lookout.setup.registration")
local line_log = require("lookout.shell.ports").line_log

local M = {}

---Where a comment key pressed now acts in a review tab: the file the pane shows, the side and window it
---was pressed in (the pane's head window when pressed in the panel) and that window's cursor line.
---`base` is the commit the pane's base side shows.
---@class lookout.PanePlace
---@field path lookout.RepoPath
---@field base lookout.Sha
---@field side lookout.Side
---@field win integer
---@field line integer

---The review tab's file pane as Comments' wiring reaches it.
---@class lookout.ReviewPane
---@field signs lookout.SignsView
---@field jump_sign fun(tab: integer, dir: 1|-1, count: integer)   ]t / [t
---@field place fun(tab: integer): lookout.PanePlace?               nil: the tab's pane shows no file
---@field line_map fun(tab: integer): (fun(line: integer): integer)?   where a line of the version shown is in the head window's buffer now; nil as for `place`

---One Session's review machinery, as the module that provides it builds it (deps.reviews).
---@class lookout.ReviewParts
---@field session lookout.Session
---@field ports lookout.LateSessionPorts
---@field review lookout.ReviewOrchestrator
---@field keys lookout.ReviewKeysPort                 the review tab's keys: an action's one handler, and its Visual-mode twin's
---@field store lookout.HistoryStorePort              the Session's one Store, as History reads its commit-prs cache
---@field pane lookout.ReviewPane

---The seam (see the header). provide, on_parts and provide_catch_up register during attach only; from then on parts
---and catch_up have their providers.
---@class lookout.ReviewSeam
---@field provide fun(build: fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts)   one module
---@field on_parts fun(fn: fun(parts: lookout.ReviewParts))   fn for the parts built so far, then for each Session's as it is built
---@field parts fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts   built at the Session's first call (its repository chosen)
---@field provide_catch_up fun(of: fun(session: lookout.Session): lookout.CatchUpFn)   one module
---@field catch_up fun(session: lookout.Session, request: lookout.CatchUpRequest, cb: lookout.Callback<lookout.SinceLastLookTarget>)   the provider's, asked at each call
---@field of_tab fun(tab: integer): lookout.ReviewParts?, lookout.ReviewHandle?   the parts whose Review holds the tab; nil: no review tab
---@field tabs fun(): integer[]   every open review tab

---The seam of one setup, and `complete`, called once every attach returned: it raises when a provider is missing.
---@param during_attach fun(register: function): function
---@return lookout.ReviewSeam seam
---@return fun() complete
function M.new(during_attach)
  local build ---@type (fun(session: lookout.Session, ports: lookout.LateSessionPorts): lookout.ReviewParts)?
  local catch_up_of ---@type (fun(session: lookout.Session): lookout.CatchUpFn)?
  local parts_of = {} ---@type table<lookout.Session, lookout.ReviewParts>
  local built = {} ---@type lookout.ReviewParts[]  in build order
  local subscribers = {} ---@type fun(parts: lookout.ReviewParts)[]

  ---@generic T
  ---@param provider T?
  ---@param what string
  ---@return T
  local function provided(provider, what)
    return provider or error(("lookout: no wiring module provides %s"):format(what), 3)
  end

  ---@type lookout.ReviewSeam
  local seam = {
    provide = during_attach(function(fn)
      if build then
        return registration.twice("provider of", "review parts")
      end
      build = fn
    end),
    on_parts = during_attach(function(fn)
      subscribers[#subscribers + 1] = fn
      for _, parts in ipairs(built) do
        fn(parts)
      end
    end),
    parts = function(session, ports)
      if parts_of[session] then
        return parts_of[session]
      end
      local parts = provided(build, "the review parts")(session, ports)
      parts_of[session] = parts
      built[#built + 1] = parts
      for _, fn in ipairs(subscribers) do
        async.reporting(line_log(ports.log), fn, parts)
      end
      return parts
    end,
    provide_catch_up = during_attach(function(of)
      if catch_up_of then
        return registration.twice("provider of", "catch_up")
      end
      catch_up_of = of
    end),
    catch_up = function(session, request, cb)
      provided(catch_up_of, "the catch-up")(session)(request, cb)
    end,
    of_tab = function(tab)
      for _, parts in ipairs(built) do
        local handle = parts.review:handle(tab)
        if handle then
          return parts, handle
        end
      end
      return nil
    end,
    tabs = function()
      local open = {}
      for _, parts in ipairs(built) do
        vim.list_extend(open, parts.review:tabs())
      end
      return open
    end,
  }
  return seam, function()
    provided(build, "the review parts")
    provided(catch_up_of, "the catch-up")
  end
end

return M
