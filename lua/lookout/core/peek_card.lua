-- core/peek_card: what the peek float (shell/peek) shows of a PR on a line (AS-012, AS-013, FR-011) or of a blame
-- answer (FR-060, AS-053, AS-054), what its keys then do, and how large it is. Pure: widths are measured by the caller.

local actor = require("lookout.core.actor")
local text = require("lookout.core.text")
local urls = require("lookout.core.urls")

local M = {}

local ROWS_MAX = 20
local WIDTH_MIN = 30
local WIDTH_MAX = 100

---Where `o` leads and what `y` copies; an uncommitted line has neither.
---@alias lookout.peek_card.Link
---| { kind: "review", request: lookout.TargetRequest, at: { path: lookout.RepoPath, line: integer }?, url: string }
---| { kind: "none" }

---Everything one float shows.
---@class lookout.PeekCard
---@field title string
---@field lines string[]
---@field filetype string
---@field link lookout.peek_card.Link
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

---A PR on the line, its diff as the lines.
---@param p lookout.Peek
---@param path lookout.RepoPath
---@return lookout.PeekCard
function M.of_peek(p, path)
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

---Plain text, the 1st of 1.
---@param title string
---@param lines string[]
---@param link lookout.peek_card.Link
---@return lookout.PeekCard
local function plain(title, lines, link)
  return { title = title, lines = lines, filetype = "", link = link, index = 1, count = 1 }
end

---A blame answer: a PR as "#<n> <title>", a commit as "<short> <subject>", an uncommitted line as such.
---@param answer lookout.BlameAnswer
---@param repo lookout.GitHubRepo
---@return lookout.PeekCard
function M.of_blame(answer, repo)
  if answer.kind == "pr" then
    local pr = answer.pr
    return plain(
      one_line(("#%d %s"):format(pr.number, pr.title)),
      { ("by %s · %s"):format(actor.name(pr.author), state_text(pr.state, pr.base_ref)), "commit " .. short(answer.commit) },
      { kind = "review", request = { kind = "pr", number = pr.number }, url = urls.pr(repo, pr.number) }
    )
  elseif answer.kind == "commit" then
    return plain(
      one_line(short(answer.commit) .. " " .. answer.summary),
      { "by " .. answer.git_author, "pushed directly, without a pull request" },
      { kind = "review", request = { kind = "commit", rev = { kind = "full", sha = answer.commit } }, url = urls.commit(repo, answer.commit) }
    )
  end
  return plain("not committed yet", { "No commit holds this line yet: it is an unsaved or uncommitted edit." }, { kind = "none" })
end

---Which PR on the line is `by` steps from the one `card` shows, wrapping at both ends; nil when it is the only one.
---@param card lookout.PeekCard
---@param by integer
---@return integer?
function M.step(card, by)
  if card.count <= 1 then
    return nil
  end
  return (card.index - 1 + by) % card.count + 1
end

---The peek's position among several PRs, then each bound key that does something and what it does.
---@param card lookout.PeekCard
---@param keys table<string, string>
---@return string
local function footer(card, keys)
  local parts, actions = {}, {}
  if card.count > 1 then
    parts[1] = ("%d/%d"):format(card.index, card.count)
    vim.list_extend(actions, { { "next", "next" }, { "prev", "prev" } })
  end
  if card.link.kind == "review" then
    vim.list_extend(actions, { { "open", "review" }, { "yank", "copy URL" } })
  end
  actions[#actions + 1] = { "close", "close" }
  return one_line(table.concat(vim.list_extend(parts, text.key_hints(keys, actions)), " · "))
end

---The most a float may take of the editor: the editor less the float's border and a margin, and less
---the command line in height. Either may be below 1 on a tiny editor; the float still gets 1.
---@class lookout.peek_card.Room
---@field width integer
---@field height integer

---The float's size, title and footer (its place is set once, when it opens): as wide as its widest line, title or
---footer within [WIDTH_MIN, WIDTH_MAX], one row per line up to ROWS_MAX, never more than `room` nor less than 1.
---@param card lookout.PeekCard
---@param keys table<string, string>
---@param room lookout.peek_card.Room
---@param measure fun(s: string): integer   the cells a string takes in the float
---@return { width: integer, height: integer, title: string, title_pos: "left", footer: string, footer_pos: "right" }
function M.frame(card, keys, room, measure)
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

return M
