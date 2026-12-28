-- core/target: `:Review`'s arguments, the default target, the PR targets and the pick list (FR-010,
-- FR-020 to FR-024; AD-8, AD-25, AD-27). Pure. Types: lua/lookout/types/target.lua (CT-4).
--
--   parse           the trust boundary for `:Review <args>`: blank -> the default target; a 1 to 6 digit
--                   number or `#<number>` -> a PR; a PR URL of the chosen repository -> that PR; 7 or
--                   more hex characters -> a commit; `since [<rev>]`; pick, worktree, refresh, close,
--                   done. Anything else is `invalid`, carrying the one usage line (FR-022).
--   choose_default  the open PR whose head branch is the current branch (the most recently updated; a PR
--                   from another repository only when HEAD is its head), else on the default branch its
--                   catch-up, else a branch review (FR-021)
--   of_detail       the only constructor of the PR targets: the variant follows the PR's state (AD-27)
--   pick_list       review requested, then mine, then the rest, each most recently updated (FR-024)
--   hidden_line     the one renderer of `showing <shown> of <total_open> open PRs` (FR-010)
--   is_pr           whether a ReviewTarget reviews a PR, by its kind
--   side_commits    the commit each side of a ReviewTarget shows, by which sides are commits
--   diff_key        what a ReviewTarget's diff is kept under: its span, or nil without a commit on a side

local path = require("lookout.core.path")
local repo = require("lookout.core.repo")

local M = {}

local USAGE =
  ":Review [<number> | #<number> | <PR URL> | <commit SHA> | since [<rev>] | pick | worktree | refresh | close | done]"

---The commands that take no argument, each its own ReviewCommand kind.
local WORDS = { pick = true, worktree = true, refresh = true, close = true, done = true }

---@param request lookout.TargetRequest
---@return lookout.ReviewCommand
local function open(request)
  return { kind = "open", request = request }
end

---A parse's value, or nil when it failed.
---@generic T
---@param r lookout.Result<T>
---@return T?
local function value(r)
  return r.ok and r.value or nil
end

---@param n lookout.PrNumber
---@return lookout.TargetRequest
local function pr_request(n)
  return { kind = "pr", number = n }
end

local PR_URL = "^(https?://[^/]+)/([^/]+)/([^/]+)/pull/(%d+)"

---The PR a URL names when it is a PR page of `of` (`http[s]://<host>/<owner>/<name>/pull/<n>`, then
---nothing or a trailing page, query or fragment); nil for any other URL. The host is read as
---core/repo.lua reads it (www.github.com is github.com); owner and name compare case-insensitively, as
---GitHub's do, and otherwise exactly, so `<name>.git` names no PR page. With no `of`, any repository's PR page.
---@param word string
---@param of lookout.GitHubRepo?
---@return lookout.PrNumber?
local function pr_of_url(word, of)
  local site, owner, name, digits = word:match(PR_URL .. "$")
  if not site then
    site, owner, name, digits = word:match(PR_URL .. "[/?#]")
  end
  local named = site and repo.parse_url(("%s/%s/%s"):format(site, owner, name))
  local same = named
    and (of == nil or (named.host == of.host:lower() and owner:lower() == of.owner:lower() and name:lower() == of.name:lower()))
  return same and value(path.pr_number(digits)) or nil
end

---One argument as a TargetRequest, or nil when it is none of the single-argument forms.
---@param word string
---@param of lookout.GitHubRepo?
---@return lookout.TargetRequest?
local function request_of(word, of)
  local number = word:match("^#(%d+)$") or word:match("^(%d%d?%d?%d?%d?%d?)$")
  if number then
    local n = value(path.pr_number(number))
    return n and pr_request(n)
  end
  if word:find("^%x%x%x%x%x%x%x+$") then
    local rev = value(path.rev_arg(word))
    return rev and { kind = "commit", rev = rev }
  end
  local n = pr_of_url(word, of)
  return n and pr_request(n)
end

---The command `words` spell, or nil when they spell none.
---@param words string[]
---@param of lookout.GitHubRepo?
---@return lookout.ReviewCommand?
local function command_of(words, of)
  local first, second = words[1], words[2]
  if first == nil then
    return open({ kind = "default" })
  elseif first == "since" and #words <= 2 then
    if second == nil then
      return open({ kind = "since" })
    end
    local rev = value(path.rev_arg(second))
    return rev and open({ kind = "since", rev = rev })
  elseif #words > 1 then
    return nil
  elseif WORDS[first] then
    return { kind = first }
  end
  local request = request_of(first, of)
  return request and open(request)
end

---`:Review <args>` as a ReviewCommand; never raises. `of` is the session's chosen repository
---(lookout.RepoChoice's repo), the only one whose PR URLs are accepted; nil while none is chosen: a PR URL of
---any repository then parses as the PR it numbers, for the caller to say why nothing can be opened.
---@param args string
---@param of lookout.GitHubRepo?
---@return lookout.ReviewCommand
function M.parse(args, of)
  local words = vim.split(vim.trim(args), "%s+", { trimempty = true })
  return command_of(words, of) or { kind = "invalid", text = args, usage = USAGE }
end

---The more recently updated of two PR summaries; a tie goes to the higher number, so orders are total.
---@param a lookout.PrSummary
---@param b lookout.PrSummary
---@return boolean
local function newer(a, b)
  if a.updated_at ~= b.updated_at then
    return a.updated_at > b.updated_at
  end
  return a.number > b.number
end

---Whether the branch `head` is on is `p`'s head branch. Another repository's branch may have the name of
---mine and hold unrelated work, so for a PR from one the name counts only when HEAD is the PR's head.
---@param p lookout.PrSummary
---@param head { name: string, oid: lookout.Sha }
---@return boolean
local function on_head_branch(p, head)
  return p.head_ref == head.name and (not p.cross_repository or p.head_oid == head.oid)
end

---What `:Review` with no argument reviews (FR-021). A detached HEAD has no branch name, so no PR's
---head branch is its own and it is a branch review.
---@param head lookout.HeadState
---@param default_branch string
---@param open_prs lookout.PrSummary[]
---@return lookout.DefaultTarget
function M.choose_default(head, default_branch, open_prs)
  if head.kind == "unborn" then
    return { kind = "unborn", branch = head.name }
  end
  if head.kind == "branch" then
    local own
    for _, p in ipairs(open_prs) do
      if on_head_branch(p, head) and (own == nil or newer(p, own)) then
        own = p
      end
    end
    if own then
      return { kind = "open_pr", number = own.number }
    elseif head.name == default_branch then
      return { kind = "since_last_look", branch = head.name }
    end
  end
  return { kind = "branch", head = head, base_branch = default_branch }
end

---PrState kind -> the PR target it makes.
---@type table<string, fun(d: lookout.PrDetail, mode: lookout.PrMode?): lookout.PrTarget>
local PR_TARGET = {
  open = function(d, mode)
    return { kind = "open_pr", pr = d.core, mode = mode or { kind = "snapshot" } }
  end,
  merged = function(d)
    return { kind = "merged_pr", pr = d.core, merged_by = d.state.merged_by, merged_at = d.state.merged_at }
  end,
  closed = function(d)
    return { kind = "closed_pr", pr = d.core, closed_by = d.state.closed_by, closed_at = d.state.closed_at }
  end,
}

---The PR target of a PR as GitHub reports it: the variant its state names. `mode` applies to an open
---PR only (nil: a snapshot). A state outside PrState was not built by gh_parse: a defect, raised.
---@param d lookout.PrDetail
---@param mode lookout.PrMode?
---@return lookout.PrTarget
function M.of_detail(d, mode)
  local make = PR_TARGET[d.state.kind]
  if not make then
    error("PR state outside PrState: " .. tostring(d.state.kind), 2)
  end
  return make(d, mode)
end

---@type table<lookout.PickOrder, integer>
local RANK = { review_requested = 1, mine = 2, rest = 3 }

---@param p lookout.PrSummary
---@param viewer string
---@return lookout.PickOrder
local function pick_group(p, viewer)
  if p.review_requested then
    return "review_requested"
  elseif p.author.kind == "user" and p.author.login:lower() == viewer:lower() then
    return "mine" -- GitHub logins ignore case
  end
  return "rest"
end

---What `:Review pick` shows (FR-010, FR-024): every PR of the index in PickOrder, with the index's
---counts for hidden_line; `none` when the index lists no PR. The index is not changed.
---@param index lookout.PrIndex
---@param viewer string  the viewer's login
---@return lookout.PickList
function M.pick_list(index, viewer)
  if #index.prs == 0 then
    return { kind = "none" }
  end
  local prs = vim.list_extend({}, index.prs)
  table.sort(prs, function(a, b)
    local ra, rb = RANK[pick_group(a, viewer)], RANK[pick_group(b, viewer)]
    if ra ~= rb then
      return ra < rb
    end
    return newer(a, b)
  end)
  return { kind = "prs", prs = prs, count = { shown = index.shown, total_open = index.total_open } }
end

---`showing <shown> of <total_open> open PRs`, or nil when no open PR is hidden (FR-010): the pick
---header and the health check's line.
---@param count lookout.OpenPrCount
---@return string?
function M.hidden_line(count)
  if count.total_open > count.shown then
    return ("showing %d of %d open PRs"):format(count.shown, count.total_open)
  end
  return nil
end

---The ReviewTarget kinds that review a PR: each carries `pr`, and its diff runs from the merge base.
---@type table<lookout.ReviewTargetKind, true>
local PR_KINDS = { open_pr = true, merged_pr = true, closed_pr = true }

---Whether `t` reviews a PR, by its kind; a kind outside lookout.ReviewTarget's closed set is a defect,
---raised.
---@param t lookout.ReviewTarget
---@return boolean
function M.is_pr(t)
  local kind = t.kind
  if PR_KINDS[kind] then
    return true
  elseif kind == "commit" or kind == "since_last_look" or kind == "branch" then
    return false
  end
  error(("core/target: a ReviewTarget kind outside the closed set: %s"):format(tostring(kind)), 2)
end

---The commit each side of a target shows, by which sides are commits. A narrowed view's object buffer
---shows another commit than `head`.
---@param t lookout.ReviewTarget
---@return lookout.TargetSides
function M.side_commits(t)
  if M.is_pr(t) then
    return { kind = "both", head = t.pr.head_oid, base = t.pr.base_oid }
  elseif t.kind == "since_last_look" then
    return { kind = "both", head = t.to, base = t.from }
  elseif t.kind == "branch" then
    return { kind = "worktree", base = t.merge_base }
  elseif t.parent then
    return { kind = "both", head = t.sha, base = t.parent }
  end
  return { kind = "root", head = t.sha }
end

---The commit a target ends at; a branch review's, whose head side is the working tree, is its HEAD.
---@param t lookout.ReviewTarget
---@return lookout.Sha
function M.tip(t)
  return M.side_commits(t).head or t.head.oid
end

---What a target's diff is kept under: its span, `<base>...<head>` for a PR, `<base>..<head>` otherwise.
---Nil when a side has no commit: a branch's, diffed against the working tree, and a root commit's, whose
---diff is read from its lines.
---@param t lookout.ReviewTarget
---@return string?
function M.diff_key(t)
  local sides = M.side_commits(t)
  if sides.kind ~= "both" then
    return nil
  end
  return (M.is_pr(t) and "%s...%s" or "%s..%s"):format(sides.base, sides.head)
end

return M
