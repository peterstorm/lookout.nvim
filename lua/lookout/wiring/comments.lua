-- wiring/comments: threads, drafts, local notes and submission in the review tab (AD-1; FR-050 to
-- FR-058, FR-102, FR-105, FR-107). attach(deps) builds one Comments (orchestrator/comments) per Session
-- as wiring/review publishes the Session's review parts (deps.reviews.on_parts), subscribes it to the
-- Review's on_open before the first tab opens, and registers its keys on the parts' keys port. No rule of
-- the comments lives here: a key press becomes a ComposeRequest or a Comments call.
--
-- Comments' ports: the Session's gh (its CommentsGhPort subset), the views, the LSP hover looked up at
-- each call, random ids, notify, now and the config. The three views (shell/composer, shell/thread_view
-- and shell/submit_view) are built once per attach and shared by every Session's Comments: the thread
-- and submit views keep one view per tab themselves, whichever Session's Comments opened it, and the
-- composer opens a float where it is asked. Only the signs are each Session's own (its parts' pane).
--
-- Keys, each acting on the tab it is pressed in:
--   c (comment), S (suggest)   the cursor line of the file shown where it was pressed, or a Visual range
--                              (ReviewKeysPort.ranged); in the panel, the pane's file at the pane's cursor
--                              line. A suggestion changes the head: S on the base's side says so in one
--                              line and opens nothing (so does c there in a branch review: Comments' to say)
--   C (file_comment)           the whole file shown; on a draft's panel entry, that draft as a file-level
--                              draft (AS-046)
--   ]t / [t                    the pane's next / previous thread or draft sign
--   K (thread_peek)            the threads on the line, else the LSP hover; in a tab whose pane shows no
--                              file, the hover
--   s (submit), y (copy_notes) the tab's submission and local notes
-- A comment key in a tab whose pane shows no file (its window closed, or none read) says so. The panel's
-- thread and draft lines are Comments' own (attach subscribes them).

local Comments = require("lookout.orchestrator.comments")
local threads = require("lookout.core.threads")
local composer = require("lookout.shell.composer")
local ports_mod = require("lookout.shell.ports")
local submit_view = require("lookout.shell.submit_view")
local thread_view = require("lookout.shell.thread_view")
local shared = require("lookout.wiring.shared")

local M = {}

-- Pure --------------------------------------------------------------------------------------------------

---What c, S or C asks for at `place` over `range` (lookout.ComposeRequest).
---@param id "comment"|"suggest"|"file_comment"
---@param place lookout.PanePlace
---@param range lookout.LineRange
---@return lookout.ComposeRequest
local function request(id, place, range)
  if id == "file_comment" then
    return { kind = "file", path = place.path, side = place.side }
  elseif id == "suggest" then
    return { kind = "suggestion", path = place.path, range = range }
  end
  return { kind = "comment", path = place.path, side = place.side, range = range }
end

-- Shell ---------------------------------------------------------------------------------------------------

---@param deps lookout.WiringDeps
function M.attach(deps)
  local cfg = deps.config
  ---@type lookout.CommentsViews
  local views = { ---@diagnostic disable-line: missing-fields  signs: each Session's pane
    composer = composer.new(cfg),
    thread = thread_view.new({ config = cfg, markdown = threads.markdown, notify = deps.notify }),
    submit = submit_view.new(cfg),
  }

  deps.reviews.on_parts(function(parts)
    local gh = parts.ports.gh
    local comments = Comments.new(parts.session:objects(), {
      gh = {
        viewer = gh.viewer,
        threads = gh.threads,
        reply = gh.reply,
        set_resolved = gh.set_resolved,
        my_reviews = gh.my_reviews,
        submit_review = gh.submit_review,
      },
      view = vim.tbl_extend("error", views, { signs = parts.pane.signs }),
      hover = deps.ui.hover,
      new_id = shared.random_id,
      notify = deps.notify,
      log = ports_mod.line_log(parts.ports.log),
      now = deps.now,
      config = cfg,
    })
    parts.review:on_open(function(h)
      comments:attach(h)
    end)

    ---Opens the composer `id` asks for over `range` (nil: the line where it acts).
    ---@param id "comment"|"suggest"|"file_comment"
    ---@param tab integer
    ---@param range lookout.LineRange?
    local function compose(id, tab, range)
      local place = parts.pane.place(tab)
      if not place then
        return deps.notify("lookout: the review shows no file to comment on: open one from the panel first", vim.log.levels.WARN)
      elseif id == "suggest" and place.side == "LEFT" then
        return deps.notify("lookout: a suggestion changes the head's lines: press S on the head's side", vim.log.levels.WARN)
      end
      comments:compose(tab, request(id, place, range or { first = place.line, last = place.line }), {
        win = place.win,
        line = range and range.last or place.line,
      })
    end

    local keys = parts.keys
    for _, id in ipairs({ "comment", "suggest" }) do
      keys.register(id, function(ctx)
        compose(id, ctx.tab)
      end)
      parts.keys.ranged(id, function(ctx, range)
        compose(id, ctx.tab, range)
      end)
    end
    keys.register("file_comment", function(ctx)
      if ctx.action and ctx.action.kind == "draft" then
        return comments:to_file(ctx.tab, ctx.action.id) -- C on a draft's panel entry (AS-046)
      end
      compose("file_comment", ctx.tab)
    end)
    keys.register("next_thread", function(ctx)
      parts.pane.jump_sign(ctx.tab, 1, vim.v.count1)
    end)
    keys.register("prev_thread", function(ctx)
      parts.pane.jump_sign(ctx.tab, -1, vim.v.count1)
    end)
    keys.register("thread_peek", function(ctx)
      local place = parts.pane.place(ctx.tab)
      if not place then
        return deps.ui.hover()
      end
      local in_buffer = place.side == "RIGHT" and parts.pane.line_map(ctx.tab) or nil
      comments:peek(ctx.tab, place.path, { win = place.win, line = place.line }, in_buffer)
    end)
    keys.register("submit", function(ctx)
      comments:submit(ctx.tab)
    end)
    keys.register("copy_notes", function(ctx)
      comments:copy_notes(ctx.tab)
    end)
  end)
end

return M
