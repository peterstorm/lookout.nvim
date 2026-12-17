-- core/generated: which files the review panel collapses into its one "generated" line (FR-032).
-- Pure (INV-1): the repository's marks, read from `git check-attr -z linguist-generated` output, and
-- the configured lockfile names in; a verdict per path out. The shell runs check-attr at the PR head
-- (`--source` needs git 2.40); below that it passes no marks and the lockfile names alone decide.
--
-- Semantics follow GitHub's linguist: the attribute set or given any value but `false` marks a file
-- generated; `false` marks it not generated. Unlike linguist, an unset attribute (`-linguist-generated`)
-- also marks it not generated, so a repository can show a lockfile's diff. With no mark, a file is
-- generated when its name is one of the lockfile names.

local result = require("lookout.core.result")

local M = {}

---The attribute read: the argv that asks git for it and the parser that checks git's answer agree on it.
M.ATTRIBUTE = "linguist-generated"

---@alias lookout.GeneratedMark "generated" | "not_generated"

local NUL = "\0"

-- Well-known lockfiles by file name; config `generated.lockfiles` replaces the list.
local LOCKFILES = {
  "package-lock.json",
  "npm-shrinkwrap.json",
  "yarn.lock",
  "pnpm-lock.yaml",
  "bun.lock",
  "bun.lockb",
  "deno.lock",
  "Cargo.lock",
  "Gemfile.lock",
  "poetry.lock",
  "Pipfile.lock",
  "pdm.lock",
  "uv.lock",
  "pixi.lock",
  "composer.lock",
  "go.sum",
  "go.work.sum",
  "flake.lock",
  "mix.lock",
  "rebar.lock",
  "pubspec.lock",
  "Podfile.lock",
  "Package.resolved",
  "Cartfile.resolved",
  "packages.lock.json",
  "paket.lock",
  "gradle.lockfile",
  "MODULE.bazel.lock",
  "stack.yaml.lock",
  "cabal.project.freeze",
  "conan.lock",
  "shard.lock",
  "lazy-lock.json",
}

---The default lockfile names, as a fresh list the caller may keep or change.
---@return string[]
function M.default_lockfiles()
  return { unpack(LOCKFILES) }
end

---@param info string check-attr's third field: "set", "unset", "unspecified" or the value
---@return lookout.GeneratedMark?
local function mark_of(info)
  if info == "unspecified" then
    return nil
  end
  return (info == "unset" or info == "false") and "not_generated" or "generated"
end

---@param detail string
---@return lookout.Result
local function refused(detail)
  return result.err({ kind = "local_failed", op = "check_attr", detail = detail })
end

---Parses `git check-attr -z linguist-generated -- <paths>` output: NUL-terminated path, attribute and
---info triples. A path whose attribute is unspecified gets no mark. Never raises; output that is not
---whole triples for this attribute is refused as `local_failed{op = "check_attr"}`.
---@param stdout string
---@return lookout.Result value: table<string, lookout.GeneratedMark>
function M.parse_check_attr(stdout)
  local marks = {}
  local pos = 1
  local function next_field()
    local stop = stdout:find(NUL, pos, true)
    if stop == nil then
      return nil
    end
    local field = stdout:sub(pos, stop - 1)
    pos = stop + 1
    return field
  end
  while pos <= #stdout do
    local path, attr, info = next_field(), next_field(), next_field()
    if info == nil then -- a missing field leaves every later one missing too
      return refused("output ends inside a record")
    end
    if path == "" then
      return refused("a record has an empty path")
    end
    if attr ~= M.ATTRIBUTE then
      return refused(("a record is for %q, not %s"):format(attr, M.ATTRIBUTE))
    end
    marks[path] = mark_of(info)
  end
  return result.ok(marks)
end

---Whether the review panel collapses `path` as generated: the repository's mark decides; with none, a
---file named like a lockfile is generated.
---@param path string repository-relative, as check-attr printed it
---@param marks table<string, lookout.GeneratedMark> parse_check_attr's value; {} without check-attr
---@param lockfiles string[] lockfile names (config `generated.lockfiles`)
---@return boolean
function M.is_generated(path, marks, lockfiles)
  local mark = marks[path]
  if mark ~= nil then
    return mark == "generated"
  end
  return vim.tbl_contains(lockfiles, path:match("[^/]*$"))
end

return M
