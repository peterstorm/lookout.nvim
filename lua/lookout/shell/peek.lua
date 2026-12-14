-- The peek float (AS-012, AS-013, FR-011) and the blame answer (FR-060, AS-053, AS-054). Every buffer
-- comes from safe_buf (AD-8); every title and footer passes core/text.
--
-- show(path, source) opens a float under the cursor on source(1), a lookout.Peek (the Overlay's
-- `peek(bufnr, line, i)` bound to a buffer and line): titled by the model's title, its diff as the
-- lines. A line no PR touches (source(1) is nil) opens nothing. blame(answer, repo) shows a BlameAnswer
-- in the same float: a PR as "#<n> <title>", a commit as "<short> <subject>", an uncommitted line as
-- such. Both floats take the cursor; at most one is open, and showing another replaces it. Keys are
-- config.view_keys(cfg, "peek"); a key set to false is not mapped:
--   next (<Tab>), prev (<S-Tab>)   peek only: asks the source for the next or previous PR on the line,
--                                  wrapping, and redraws in place; with one PR it leaves the float as it
--                                  is; a PR the source no longer answers closes the float
--   yank (y)                       the PR's (or commit's) GitHub URL into the "+" and unnamed registers
--   open (o)                       closes the float and opens the review: a peek's PR at the file and the
--                                  model's line, a blame answer's PR or commit
--   close (q), close_alt (<Esc>)   closes the float
-- Closing returns the cursor to the window the float was opened from. An uncommitted line maps neither
-- yank nor open: it has no review and no URL.

local config = require("lookout.core.config")
local safe_buf = require("lookout.shell.safe_buf")
local text = require("lookout.core.text")
local urls = require("lookout.core.urls")

local M = {}

local GROUP = "lookout_peek"
local ROWS_MAX = 20
local WIDTH_MIN = 30
local WIDTH_MAX = 100

-- Pure: what a float says and what its keys do --------------------------------------------------------

---Where `o` leads and what `y` copies; an uncommitted line has neither.
---@alias lookout.peek.Link
---| { kind: "review", request: lookout.TargetRequest, at: { path: lookout.RepoPath, line: integer }?, url: string }
---| { kind: "none" }

---Everything one float shows.
---@class lookout.peek.Card
---@field title string
---@field lines string[]
---@field filetype string
---@field link lookout.peek.Link
---@field index integer   which of the PRs on the line a peek shows; a blame answer is the 1st of 1
---@field count integer

---@param s string
---@return string
local function one_line(s)
  return text.single_line(text.sanitize(s))
end

---@param sha lookout.Sha
---@return string
local function short(sha)
  return sha:sub(1, 7)
end

---@param actor lookout.Actor
---@return string
local function who(actor)
  return actor.kind == "user" and actor.login or "unknown"
end

---The index `by` steps from `index` among `count`, wrapping at both ends.
---@param index integer
---@param count integer
---@param by integer
---@return integer
local function step(index, count, by)
  return (index - 1 + by) % count + 1
end

---@param p lookout.Peek
---@param path lookout.RepoPath
---@return lookout.peek.Card
local function peek_card(p, path)
  return {
    title = one_line(p.title),
    lines = p.diff,
    filetype = "diff",
    link = { kind = "review", request = { kind = "pr", number = p.pr.number }, at = { path = path, line = p.line }, url = p.url },
    index = p.index,
    count = p.count,
  }
end

---@param state lookout.PrRefState
---@param base string
---@return string
local function state_text(state, base)
  if state.kind == "merged" then
    return "merged into " .. base
  elseif state.kind == "closed" then
    return "closed without merging into " .. base
  end
  return "open against " .. base
end

---A blame answer's card: plain text, the 1st of 1.
---@param title string
---@param lines string[]
---@param link lookout.peek.Link
---@return lookout.peek.Card
local function blame_shape(title, lines, link)
  return { title = title, lines = lines, filetype = "", link = link, index = 1, count = 1 }
end

---@param answer lookout.BlameAnswer
---@param repo lookout.GitHubRepo
---@return lookout.peek.Card
local function blame_card(answer, repo)
  if answer.kind == "pr" then
    local pr = answer.pr
    return blame_shape(
      one_line(("#%d %s"):format(pr.number, pr.title)),
      { ("by %s · %s"):format(who(pr.author), state_text(pr.state, pr.base_ref)), "commit " .. short(answer.commit) },
      { kind = "review", request = { kind = "pr", number = pr.number }, url = urls.pr(repo, pr.number) }
    )
  elseif answer.kind == "commit" then
    return blame_shape(
      one_line(short(answer.commit) .. " " .. answer.summary),
      { "by " .. answer.git_author, "pushed directly, without a pull request" },
      { kind = "review", request = { kind = "commit", rev = { kind = "full", sha = answer.commit } }, url = urls.commit(repo, answer.commit) }
    )
  end
  return blame_shape(
    "not committed yet",
    { "No commit holds this line yet: it is an unsaved or uncommitted edit." },
    { kind = "none" }
  )
end

---The footer: the peek's position among several PRs, then each bound key and what it does.
---@param card lookout.peek.Card
---@param keys table<string, string>
---@return string
local function footer(card, keys)
  local parts = {}
  local function add(action, label)
    if keys[action] then
      parts[#parts + 1] = keys[action] .. " " .. label
    end
  end
  if card.count > 1 then
    parts[#parts + 1] = ("%d/%d"):format(card.index, card.count)
    add("next", "next")
    add("prev", "prev")
  end
  if card.link.kind == "review" then
    add("open", "review")
    add("yank", "copy URL")
  end
  add("close", "close")
  return one_line(table.concat(parts, " · "))
end

---The most a float may take of the editor: the editor less the float's border and a margin, and less
---the command line in height. Either may be below 1 on a tiny editor; the float still gets 1.
---@class lookout.peek.Room
---@field width integer
---@field height integer

---The cells `s` takes in the current buffer as safe_buf shows it, after text.sanitize: most controls
---are deleted and each line break becomes one space, so a NUL never reaches strdisplaywidth (which
---raises E976 on one). A tab takes the current buffer's 'tabstop'.
---@param s string
---@return integer
local function measure(s)
  return vim.fn.strdisplaywidth(text.sanitize(s))
end

---The float's size, title and footer for `card` (its place is set once, when it opens): as wide as its
---widest line, title or footer within [WIDTH_MIN, WIDTH_MAX], one row per line up to ROWS_MAX, never
---more than `room` nor less than 1 in either. Every string is measured by `measure`, in the current
---buffer, which must be the float's own (see `fit`).
---@param card lookout.peek.Card
---@param keys table<string, string>
---@param room lookout.peek.Room
---@return vim.api.keyset.win_config
local function frame(card, keys, room)
  local bottom = footer(card, keys)
  local longest = math.max(measure(card.title), measure(bottom))
  for _, l in ipairs(card.lines) do
    longest = math.max(longest, measure(l))
  end
  return {
    width = math.max(1, math.min(math.max(longest, WIDTH_MIN), WIDTH_MAX, room.width)),
    height = math.max(1, math.min(#card.lines, ROWS_MAX, room.height)),
    title = card.title,
    title_pos = "left",
    footer = bottom,
    footer_pos = "right",
  }
end

-- Shell -----------------------------------------------------------------------------------------------

---@class lookout.peek.Deps
---@field config lookout.Config
---@field open_review fun(request: lookout.TargetRequest, at: { path: lookout.RepoPath, line: integer }?)   review:open, injected

---@class lookout.PeekView
---@field show fun(path: lookout.RepoPath, source: fun(i: integer): lookout.Peek?)
---@field blame fun(answer: lookout.BlameAnswer, repo: lookout.GitHubRepo)

---The float on screen: its window and buffer, the window it came from, and the card it shows (cycling
---replaces the card).
---@class lookout.peek.Shown
---@field win integer
---@field buf integer
---@field from integer
---@field card lookout.peek.Card

---@param win integer?
---@return boolean
local function valid(win)
  return win ~= nil and vim.api.nvim_win_is_valid(win)
end

---The editor's room for a float now.
---@return lookout.peek.Room
local function room()
  return { width = vim.o.columns - 4, height = vim.o.lines - vim.o.cmdheight - 4 }
end

---@param url string
local function copy(url)
  vim.fn.setreg("+", url)
  vim.fn.setreg('"', url)
end

---@param deps lookout.peek.Deps
---@return lookout.PeekView
function M.new(deps)
  local keys = config.view_keys(deps.config, "peek")
  local shown ---@type lookout.peek.Shown?

  ---Sizes, titles and footers the float for its card, measured in the float's own buffer: a tab takes
  ---that buffer's 'tabstop', not the one of the buffer the float was opened from.
  ---@param s lookout.peek.Shown
  local function fit(s)
    vim.api.nvim_win_set_config(s.win, vim.api.nvim_buf_call(s.buf, function()
      return frame(s.card, keys, room())
    end))
  end

  ---Closes the float on screen, the cursor back in the window it came from.
  local function close()
    local s = shown
    shown = nil
    if s == nil then
      return
    end
    if vim.api.nvim_get_current_win() == s.win and valid(s.from) then
      vim.api.nvim_set_current_win(s.from)
    end
    if valid(s.win) then
      vim.api.nvim_win_close(s.win, true)
    end
  end

  ---Binds the float's keys and forgets it once its window closes, however that happens.
  ---@param s lookout.peek.Shown
  ---@param cycle (fun(s: lookout.peek.Shown, by: integer))?   peek floats only
  local function bind(s, cycle)
    local function map(lhs, fn, desc)
      if lhs then
        vim.keymap.set("n", lhs, fn, { buffer = s.buf, nowait = true, desc = "lookout: " .. desc })
      end
    end
    map(keys.close, close, "close the float")
    map(keys.close_alt, close, "close the float")
    if cycle then
      map(keys.next, function()
        cycle(s, 1)
      end, "the next PR on the line")
      map(keys.prev, function()
        cycle(s, -1)
      end, "the previous PR on the line")
    end
    if s.card.link.kind == "review" then
      map(keys.yank, function()
        copy(s.card.link.url)
      end, "copy the URL")
      map(keys.open, function()
        local link = s.card.link
        close()
        deps.open_review(link.request, link.at)
      end, "open the review")
    end
    vim.api.nvim_create_autocmd("WinClosed", {
      group = vim.api.nvim_create_augroup(GROUP, { clear = false }),
      pattern = tostring(s.win),
      once = true,
      callback = function()
        if shown == s then
          shown = nil
        end
      end,
    })
  end

  ---Opens `card` in a float under the cursor of the current window, replacing any float on screen.
  ---@param card lookout.peek.Card
  ---@param cycle (fun(s: lookout.peek.Shown, by: integer))?   peek floats only
  local function open(card, cycle)
    close()
    local from = vim.api.nvim_get_current_win()
    local float = {
      relative = "win",
      win = from,
      bufpos = { vim.api.nvim_win_get_cursor(from)[1] - 1, 0 },
      row = 1,
      col = 0,
      width = 1, -- `fit` sizes it once its buffer exists
      height = 1,
      border = "rounded",
      style = "minimal",
    }
    local made = safe_buf.create({ kind = "scratch", filetype = card.filetype, float = float, enter = true })
    local s = { win = made.win --[[@as integer]], buf = made.bufnr, from = from, card = card }
    safe_buf.set_lines(s.buf, 0, -1, card.lines)
    vim.bo[s.buf].modifiable = false
    fit(s)
    shown = s
    bind(s, cycle)
  end

  ---@param path lookout.RepoPath
  ---@param source fun(i: integer): lookout.Peek?
  local function show(path, source)
    local first = source(1)
    if first == nil then
      return
    end
    open(peek_card(first, path), function(s, by)
      if s.card.count <= 1 then
        return
      end
      local p = source(step(s.card.index, s.card.count, by))
      if p == nil then
        close()
        return
      end
      s.card = peek_card(p, path)
      safe_buf.set_lines(s.buf, 0, -1, s.card.lines)
      fit(s)
    end)
  end

  ---@param answer lookout.BlameAnswer
  ---@param repo lookout.GitHubRepo
  local function blame(answer, repo)
    open(blame_card(answer, repo))
  end

  return { show = show, blame = blame }
end

return M
