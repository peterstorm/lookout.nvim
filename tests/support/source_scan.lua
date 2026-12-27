-- Static scans of lookout's shipped Lua source, for the matrix catch-all specs (AD-9): every shipped
-- file, its text, the text with comments (and optionally string contents) masked, and the matches of a
-- set of Lua patterns in what is left, by line.
--
--   local scan = require("support.source_scan")
--   for _, rel in ipairs(scan.shipped_lua()) do
--     local hits = scan.code_hits(scan.read(rel), { "%f[%w_]vim%s*%.%s*notify%f[^%w_]" })
--   end
--   scan.offenders(scan.shipped_lua(), { ["lua/lookout/shell/notify.lua"] = true }, function(src)
--     return scan.find_all(scan.mask(src, { strings = true }), scan.require_patterns("lookout.core.notice"))
--   end)
--
-- Masking keeps every byte position and line break: a comment (and, with `strings`, a string's
-- contents) becomes spaces, so a position in the masked text is the same position in the source and
-- line_of answers the source line. It reads Lua's lexical forms the way the best of the copies did
-- (stale_work_spec's mask): `--` line comments, `--[=*[ ... ]=*]` long comments, quoted strings with
-- backslash escapes (an escaped newline continues the string), `[=*[ ... ]=*]` long strings, and a
-- quoted string left unterminated at a line break or a long bracket left open at the end of the file
-- (masked to where it stops, never past the end).
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s15, s18-s20):
--   shipped_lua()      every matrix spec's shipped_lua (lua/, plugin/, ftplugin/, after/; repo-relative,
--                      sorted).
--   read(path)         every matrix spec's read(rel): a repo-relative path is read under ROOT, an
--                      absolute one as is (stale_work_spec's read(path) passed absolute paths).
--   mask(src, opts?)   strip_comments(src) (notify_text, background_notice, store_writes, safe_display,
--                      object_refetch) is mask(src). stale_work_spec's mask(src, keep) inverts the
--                      `strings` flag: its mask(src, {}) is mask(src, { strings = true }), its
--                      mask(src, { strings = true }) is mask(src), and `annotations` keeps its meaning.
--                      submit_events_spec's strip_comments removed comments instead of blanking them:
--                      every pattern its callers search is unaffected by the extra spaces, and lines now
--                      keep their numbers. object_refetch's blank_strings(code) (short strings only) is
--                      covered by mask(src, { strings = true }), which also blanks long-string contents.
--   line_of(src, pos)  every line_of copy.
--   find_all(code, patterns)
--                      background_notice and object_refetch's hits_in(code, patterns): "line N: text" for
--                      each match, pattern by pattern, in source order within a pattern (a pattern that
--                      matches the empty string ends instead of looping, as the copies would have).
--   code_hits(src, patterns)
--                      notify_text's code_hits: find_all(mask(src), patterns).
--   require_patterns(name)
--                      background_notice's require_patterns.
--   offenders(files, allowed, scan)
--                      object_refetch's offenders: "file line N: text" for each hit `scan(read(file))`
--                      answers in a file not in the `allowed` set.

local M = {}

---The repository root (absolute, normalized).
M.ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h"))

---The directories lookout ships Lua from.
M.SHIPPED_DIRS = { "lua", "plugin", "ftplugin", "after" }

---Every shipped Lua file, repo-relative, sorted.
---@return string[]
function M.shipped_lua()
  local files = {}
  for _, dir in ipairs(M.SHIPPED_DIRS) do
    for _, f in ipairs(vim.fn.globpath(M.ROOT .. "/" .. dir, "**/*.lua", false, true)) do
      files[#files + 1] = vim.fs.normalize(f):sub(#M.ROOT + 2)
    end
  end
  table.sort(files)
  return files
end

---A file's bytes: `path` repo-relative (read under ROOT) or absolute. Raises "cannot read <path>".
---@param path string
---@return string
function M.read(path)
  local full = path:sub(1, 1) == "/" and path or (M.ROOT .. "/" .. path)
  local fd = assert(io.open(full, "rb"), "cannot read " .. path)
  local text = fd:read("*a")
  fd:close()
  return text
end

---@param s string
---@return string
local function blank(s)
  return (s:gsub("[^\n]", " "))
end

---@class support.source_scan.MaskOpts
---@field strings boolean?      blank the contents of every string too (quotes and brackets stay)
---@field annotations boolean?  keep `---@` annotation line comments as they are

---`src` with every comment blanked to spaces, line breaks kept: the same length, so a position in the
---answer is the same position in `src`.
---@param src string
---@param opts support.source_scan.MaskOpts?
---@return string
function M.mask(src, opts)
  opts = opts or {}
  local out, i, n = {}, 1, #src
  while i <= n do
    local j = src:find("[-\"'%[]", i)
    if not j then
      out[#out + 1] = src:sub(i)
      break
    end
    out[#out + 1] = src:sub(i, j - 1)
    i = j
    local c = src:sub(i, i)
    local long = src:match("^%[(=*)%[", c == "[" and i or i + 2)
    if c == "-" and src:sub(i + 1, i + 1) ~= "-" then
      out[#out + 1] = c
      i = i + 1
    elseif c == "-" then -- a comment: long, a ---@ annotation, or to the end of the line
      local stop
      if long then
        local _, e = src:find("]" .. long .. "]", i + 4 + #long, true)
        stop = e or n
      else
        stop = (src:find("\n", i, true) or n + 1) - 1
      end
      local text = src:sub(i, stop)
      out[#out + 1] = (opts.annotations and not long and text:match("^%-%-%-@")) and text or blank(text)
      i = stop + 1
    elseif c == "[" and long then -- a long string
      local open = #long + 2
      local _, e = src:find("]" .. long .. "]", i + open, true)
      local body, close
      if e then
        body, close = src:sub(i + open, e - open), src:sub(e - open + 1, e)
      else -- left open: its contents run to the end of the file
        e = n
        body, close = src:sub(i + open), ""
      end
      out[#out + 1] = src:sub(i, i + open - 1) .. (opts.strings and blank(body) or body) .. close
      i = e + 1
    elseif c == "[" then
      out[#out + 1] = c
      i = i + 1
    else -- a quoted string, to its closing quote or an (unescaped) line break
      local k = i + 1
      while k <= n do
        local d = src:sub(k, k)
        if d == "\\" then
          k = k + 2
        elseif d == c or d == "\n" then
          break
        else
          k = k + 1
        end
      end
      local body = src:sub(i + 1, math.min(k - 1, n))
      out[#out + 1] = c .. (opts.strings and blank(body) or body) .. src:sub(k, k)
      i = k + 1
    end
  end
  return table.concat(out)
end

---The 1-based line of byte position `pos` in `src`.
---@param src string
---@param pos integer
---@return integer
function M.line_of(src, pos)
  local _, breaks = src:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

---Each match of any of `patterns` in `code` (already masked), as "line N: text": pattern by pattern, in
---source order within each.
---@param code string
---@param patterns string[]
---@return string[]
function M.find_all(code, patterns)
  local hits = {}
  for _, pattern in ipairs(patterns) do
    local from = 1
    while from <= #code + 1 do
      local s, e = code:find(pattern, from)
      if not s then
        break
      end
      hits[#hits + 1] = ("line %d: %s"):format(M.line_of(code, s), code:sub(s, e))
      from = math.max(e, s) + 1
    end
  end
  return hits
end

---Each match of any of `patterns` in `src`'s code (comments masked), as "line N: text".
---@param src string
---@param patterns string[]
---@return string[]
function M.code_hits(src, patterns)
  return M.find_all(M.mask(src), patterns)
end

---Patterns for a `require` of module `name` (dots literal) in any call form: require("x"), require 'x',
---require [[x]]. Each is a prefix: extend it to match what follows the call.
---@param name string
---@return string[]
function M.require_patterns(name)
  local quoted = vim.pesc(name)
  return {
    "%f[%w_]require%s*%(?%s*[\"']" .. quoted .. "[\"']",
    "%f[%w_]require%s*%(?%s*%[%[" .. quoted .. "%]%]",
  }
end

---Every hit `scan(read(file))` answers in a file of `files` not in the `allowed` set, as
---"<file> <hit>".
---@param files string[]
---@param allowed table<string, boolean>?
---@param scan fun(src: string): string[]
---@return string[]
function M.offenders(files, allowed, scan)
  allowed = allowed or {}
  local found = {}
  for _, rel in ipairs(files) do
    if not allowed[rel] then
      for _, hit in ipairs(scan(M.read(rel))) do
        found[#found + 1] = rel .. " " .. hit
      end
    end
  end
  return found
end

return M
