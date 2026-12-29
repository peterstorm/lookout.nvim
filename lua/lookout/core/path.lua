-- core/path: the parsers of every typed value that reaches argv, a URL or the store (AD-8 "Arguments",
-- "Paths"; AD-27). Pure. Untrusted text enters here once and leaves as a typed value, or as
-- local_failed{op = "path.<parser>"} whose detail names the reason and the rejected value. No parsed
-- text starts with "-", so none reads as an option where it lands in argv. Every parser is
-- idempotent on what it accepts: parsing its value again answers an equal value. rev_arg's value is a
-- table, so for it the law holds on accepted text: the sha or rev it carries parses back to an equal
-- RevArg.

local result = require("lookout.core.result")

local M = {}

---A git ref name under refs/lookout/ (the only refs lookout writes, FR-070), built only here.
---@alias lookout.RefName string

---A git remote name of [A-Za-z0-9._/-] that cannot read as an option or a path, built only here.
---@alias lookout.RemoteName string

---A pull request number: an integer in 1 .. 2^31 - 1 (GitHub's GraphQL Int), built only here.
---@alias lookout.PrNumber integer

local PR_MAX = 2147483647

-- C0 (NUL and tab included) and DEL, and the UTF-8 encoding of C1 (U+0080..U+009F).
local CONTROL = "[%z\1-\31\127]"
local C1 = "\194[\128-\159]"

---What every ref lookout writes starts with. core/refs names the refs under it.
M.REF_ROOT = "refs/lookout/"

---@param s string
---@return boolean
local function has_control(s)
  return s:find(CONTROL) ~= nil or s:find(C1) ~= nil
end

---@param s string
---@return string[]
local function segments(s)
  return vim.split(s, "/", { plain = true })
end

---@param v any
---@return boolean
local function is_full_hex(v)
  return type(v) == "string" and (#v == 40 or #v == 64) and v:find("^%x+$") ~= nil
end

---@param v any
---@return boolean
local function is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

---A parser from a `problem` function (the reason the value is rejected, nil when it is not) and the
---value's typed form, built from the accepted input.
---@generic T
---@param op string  path.<parser>
---@param problem fun(v: any): string?
---@param build (fun(v: any): T)?  nil: the input itself
---@return fun(v: any): lookout.Result<T>
local function parser(op, problem, build)
  return function(v)
    local reason = problem(v)
    if reason then
      local shown = type(v) == "string" and v or vim.inspect(v, { newline = " ", indent = "" })
      return result.err({ kind = "local_failed", op = op, detail = reason .. ": " .. shown })
    end
    return result.ok(build and build(v) or v)
  end
end

local SHA_REASON = "not a full object id (40 or 64 hex characters)"

---A full object id: 40 (SHA-1) or 64 (SHA-256) hex characters in any case, answered lowercase.
---@type fun(v: any): lookout.Result<lookout.Sha>
M.sha = parser("path.sha", function(v)
  return not is_full_hex(v) and SHA_REASON or nil
end, string.lower)

---A repository-relative path: not absolute, no "..", "." or empty segment, no NUL or other control
---character, no segment starting with "-".
---@type fun(v: any): lookout.Result<lookout.RepoPath>
M.repo_path = parser("path.repo_path", function(v)
  if type(v) ~= "string" or v == "" then
    return "not a repository path"
  elseif has_control(v) then
    return "holds a control character"
  elseif v:sub(1, 1) == "/" then
    return "absolute, not repository-relative"
  end
  for _, seg in ipairs(segments(v)) do
    if seg == "" then
      return "an empty segment"
    elseif seg == "." then
      return "a . segment"
    elseif seg == ".." then
      return "a .. segment escapes the repository"
    elseif seg:sub(1, 1) == "-" then
      return "a segment starts with -"
    end
  end
end)

---A ref name under refs/lookout/, within git's ref-name rules (check-ref-format): no control
---character, space or any of ~^:?*[\, no ".." or "@{", no empty segment, no segment starting with "."
---or ending with ".lock", no trailing ".".
---@type fun(v: any): lookout.Result<lookout.RefName>
M.ref_name = parser("path.ref_name", function(v)
  if type(v) ~= "string" then
    return "not a ref name"
  elseif not vim.startswith(v, M.REF_ROOT) or #v == #M.REF_ROOT then
    return "not under " .. M.REF_ROOT
  elseif has_control(v) or v:find("[ ~^:?*%[\\]") then
    return "holds a control character, a space or one of ~^:?*[\\"
  elseif v:find("..", 1, true) or v:find("@{", 1, true) then
    return "holds .. or @{"
  elseif v:sub(-1) == "." then
    return "ends with ."
  end
  for _, seg in ipairs(segments(v)) do
    if seg == "" then
      return "an empty segment"
    elseif seg:sub(1, 1) == "." then
      return "a segment starts with ."
    elseif vim.endswith(seg, ".lock") then
      return "a segment ends with .lock"
    end
  end
end)

---A pull request number, from an integer or its decimal text (no sign, no leading zero).
---@type fun(v: any): lookout.Result<lookout.PrNumber>
M.pr_number = parser("path.pr_number", function(v)
  local n = type(v) == "string" and v:find("^[1-9]%d*$") and tonumber(v) or v
  if not is_integer(n) or n < 1 or n > PR_MAX then
    return "not a pull request number"
  end
end, tonumber)

---A typed revision (AD-8): full{sha} for 40 or 64 hex; else short{rev}, a ref name or abbreviated
---hex of [A-Za-z0-9._/-] that does not start with "-" and holds no "..". A short one is resolved by
---gitcmd.rev_parse before any other use.
---@type fun(v: any): lookout.Result<lookout.RevArg>
M.rev_arg = parser("path.rev_arg", function(v)
  if is_full_hex(v) then
    return nil
  elseif type(v) ~= "string" or v == "" then
    return "not a revision"
  elseif v:sub(1, 1) == "-" then
    return "a revision starts with -"
  elseif not v:find("^[A-Za-z0-9._/-]+$") then
    return "a revision holds a character outside [A-Za-z0-9._/-]"
  elseif v:find("..", 1, true) then
    return "a range, not a revision"
  end
end, function(v)
  if is_full_hex(v) then
    return { kind = "full", sha = v:lower() }
  end
  return { kind = "short", rev = v }
end)

---A remote name: [A-Za-z0-9._/-], not starting with "-", and, as git's own remote-name rules
---(`git remote add` refuses the rest), no "..", no empty segment (so no leading or trailing "/"), no
---segment starting with "." or ending with ".lock", so it never reads as an option or a filesystem path.
---@type fun(v: any): lookout.Result<lookout.RemoteName>
M.remote_name = parser("path.remote_name", function(v)
  if type(v) ~= "string" or v == "" then
    return "not a remote name"
  elseif v:sub(1, 1) == "-" then
    return "a remote name starts with -"
  elseif not v:find("^[A-Za-z0-9._/-]+$") then
    return "a remote name holds a character outside [A-Za-z0-9._/-]"
  elseif v:find("..", 1, true) then
    return "a remote name holds .."
  end
  for _, seg in ipairs(segments(v)) do
    if seg == "" or seg:sub(1, 1) == "." then
      return "a remote name reads as a path"
    elseif vim.endswith(seg, ".lock") then
      return "a remote name segment ends with .lock"
    end
  end
end)

---A 1-based inclusive line range, 1 <= first <= last, copied from the input.
---@type fun(v: any): lookout.Result<lookout.LineRange>
M.line_range = parser("path.line_range", function(v)
  if type(v) ~= "table" or not is_integer(v.first) or not is_integer(v.last) or v.first < 1 or v.first > v.last then
    return "not a line range (1 <= first <= last)"
  end
end, function(v)
  return { first = v.first, last = v.last }
end)

return M
