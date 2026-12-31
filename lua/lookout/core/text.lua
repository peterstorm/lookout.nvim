-- Pure text cleaners behind every line lookout puts on screen or in a notification (AD-8).
-- `shell/safe_buf.lua` runs `sanitize` over every displayed line; what must be one line, every notification included,
-- goes through `clean`; quoted code is fenced with `fence_for`. `range` is how every place names lines, `short_sha` how
-- it names a commit, and `key_hints` how a float names its keys.

local M = {}

-- C0 controls but \t, and DEL. A line break (LF, VT, FF) becomes one space, so the words on either
-- side stay apart; CR and every other control is deleted (CRLF thus reads as one space).
local C0 = {}
for b = 0, 31 do
  C0[string.char(b)] = ""
end
C0["\127"] = ""
C0["\t"] = nil
C0["\n"], C0["\v"], C0["\f"] = " ", " ", " "

---The C0 pattern's class is every key of C0. `%z` is NUL (Lua 5.1 patterns cannot hold a raw \0).
local C0_PATTERN = "[%z\1-\8\10-\31\127]"

---A UTF-8 C1 control (U+0080..U+009F): always the lead byte C2 and a byte 80..9F. C2 never occurs
---inside another character's encoding, so this never cuts a multi-byte character. NEL (U+0085) is a
---line break and becomes a space; the rest are deleted.
local C1_PATTERN = "\194[\128-\159]"
local function c1(seq)
  return seq == "\194\133" and " " or ""
end

---Strips every control character but `\t`: C0, DEL and C1 (ESC, CR, NUL, CSI, ...). Line breaks (LF,
---VT, FF, NEL) become one space each; a CR is deleted. Idempotent; text without controls is unchanged.
---@param s string
---@return string
function M.sanitize(s)
  s = s:gsub(C0_PATTERN, C0)
  -- Deleting a C1 can join a stray C2 to a following 80..9F byte (`C2 C2 80 80`): repeat until none.
  local n
  repeat
    s, n = s:gsub(C1_PATTERN, c1)
  until n == 0
  return s
end

---One line: every run of whitespace, line breaks included (CR, LF, VT, FF, NEL, U+2028, U+2029),
---becomes one space, and both ends are trimmed. Idempotent. Run after `sanitize`, it collapses the
---spaces sanitize leaves for line breaks too.
---@param s string
---@return string
function M.single_line(s)
  s = s:gsub("\226\128[\168\169]", " "):gsub("\194\133", " ")
  return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

---Text from outside lookout (GitHub, git, the user) as one line without control characters.
---@param s string
---@return string
function M.clean(s)
  return M.single_line(M.sanitize(s))
end

---A backtick fence for quoting `s` in markdown: at least three backticks, and longer than any
---backtick run inside `s`, so nothing in `s` can close it.
---@param s string
---@return string
function M.fence_for(s)
  local longest = 0
  for run in s:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  return ("`"):rep(math.max(3, longest + 1))
end

---`n` for one line, `first-last` for more.
---@param r lookout.LineRange
---@return string
function M.range(r)
  return r.first == r.last and tostring(r.first) or ("%d-%d"):format(r.first, r.last)
end

---A commit as lookout names it on screen: the first 7 characters of its id.
---@param sha lookout.Sha
---@return string
function M.short_sha(sha)
  return sha:sub(1, 7)
end

---What each bound key of a float does, e.g. "<C-s> send"; none for a key set to false.
---@param keys table<string, string>   config.view_keys' answer
---@param actions { [1]: string, [2]: string }[]   each action and its label, in order
---@return string[]
function M.key_hints(keys, actions)
  local out = {}
  for _, a in ipairs(actions) do
    if keys[a[1]] then
      out[#out + 1] = keys[a[1]] .. " " .. a[2]
    end
  end
  return out
end

---`name`, then a float's key hints after two spaces, when it has any.
---@param name string
---@param hints string[]
---@return string
function M.key_title(name, hints)
  return #hints == 0 and name or (name .. "  " .. table.concat(hints, " · "))
end

return M
