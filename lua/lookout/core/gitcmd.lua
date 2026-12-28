-- core/gitcmd: the closed set of git commands lookout runs (AD-8 "Arguments", FR-070, NFR-011). Pure.
--
-- Every op parses its arguments into typed values (core/path) and answers
-- Result<lookout.GitCmd { argv, kind, writes, answers }>:
--   argv    the arguments after `git`. Each starts with the global options --literal-pathspecs (a path
--           is never pathspec magic) and --no-optional-locks. `--` stands, per op:
--             before the paths: diff, blame_line, check_attr
--             before the remote and refspecs: fetch
--             before the directory and oid: worktree_add, worktree_remove
--             last, ending the revisions with no path after it: diff_files, rev_list_count, log, off_refs
--             nowhere, its path folded into <sha>:<path>: show
--             nowhere, its directory the value of the global -C: status_porcelain
--             nowhere, its revision after --end-of-options: rev_parse
--             nowhere, taking no path: facts, delete_ref, update_ref, merge_base, is_ancestor,
--               worktree_list, hash_object_stdin, list_refs, version
--           No element taken from an argument starts with "-", so none reads as an option.
--   kind    "fetch" for fetch (shell/git.lua arms it with fetch_ms), "local" for every other op (git_ms).
--   writes  what the command writes: refs only under refs/lookout/, worktrees only under
--           <common>/lookout/worktrees/<name>. Every other op writes nothing.
--   answers the exits that are git's answer: 0, and also 1 for the questions whose "no" git tells by its
--           exit (is_ancestor, rev_parse, facts' head and remotes). Any other exit is a failure.
-- fetch forces ("+<oid>:<ref>") only refs/lookout/pr/* and refs/lookout/base/*, which a force-push
-- moves; every other ref is "<oid>:<ref>", and refs/lookout/commit/<oid> must be named by its oid (FR-071).
-- An argument that does not parse (a ref outside refs/lookout/, a directory outside the private
-- worktrees, an option-like or malformed value, a value of the wrong type, a list whose keys are not
-- exactly 1..n) is refused as local_failed{op = "gitcmd.<op>"} whose detail names the argument; an op
-- never raises (AD-7).
-- classify(argv) answers the op that builds exactly that argv, or nil: what the write-confinement
-- matrix (tests/matrix/git_write_confinement_spec.lua) checks every argv run against.
--
-- Two signatures differ from the plan's sketch, both because a pure module cannot ask git:
--   * facts(part) is one of four reads (toplevel and common dir; HEAD's branch; the remote URLs; the
--     remote HEAD symrefs): no single git command reports them all, nor answers on an unborn HEAD.
--   * worktree_add, worktree_remove and status_porcelain take the git common directory first, the
--     directory their `dir` must lie under.

local generated = require("lookout.core.generated")
local path = require("lookout.core.path")
local refs = require("lookout.core.refs")
local result = require("lookout.core.result")

local M = {}

---@alias lookout.GitCmdKind "local" | "fetch"

---@class lookout.GitCmd
---@field argv string[]        the arguments after `git`
---@field kind lookout.GitCmdKind
---@field writes string[]      refs under refs/lookout/ and worktree directories the command writes
---@field answers integer[]     the exits that are an answer: 0, and for a question whose "no" git tells by its exit also 1

---@alias lookout.GitFactsPart "paths" | "head" | "remotes" | "remote_heads"

---@alias lookout.GitOp
---| "facts"
---| "fetch"
---| "delete_ref"
---| "update_ref"
---| "merge_base"
---| "diff"
---| "diff_files"
---| "show"
---| "rev_list_count"
---| "is_ancestor"
---| "log"
---| "blame_line"
---| "check_attr"
---| "worktree_add"
---| "worktree_remove"
---| "worktree_list"
---| "off_refs"
---| "status_porcelain"
---| "hash_object_stdin"
---| "rev_parse"
---| "list_refs"
---| "version"

local GLOBAL = { "--literal-pathspecs", "--no-optional-locks" }
local REF_ROOT = "refs/lookout/"
local COMMIT_REFS = REF_ROOT .. "commit/"
-- The refs a force-push moves non-fast-forward: a PR's head and base. Only a fetch into one of them
-- forces ("+"); any other ref, refs/lookout/commit/<oid> above all (named by the oid it holds, it never
-- moves), is fetched unforced (FR-071).
local MOVABLE_REFS = { REF_ROOT .. "pr/", REF_ROOT .. "base/" }
local WORKTREES = "/lookout/worktrees/"
local LOG_FORMAT = "--format=%H%x00%P%x00%ct%x00%an%x00%s%x00%b"
local CONTROL = "[%z\1-\31\127]"

---@type table<lookout.GitFactsPart, string[]>
local FACTS = {
  paths = { "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" },
  head = { "symbolic-ref", "--quiet", "HEAD" },
  remotes = { "config", "--null", "--get-regexp", "^remote\\..*\\.url$" },
  remote_heads = { "for-each-ref", "--format=%(refname)%00%(symref)", "refs/remotes/*/HEAD" },
}
---The parts git answers "none" to with exit 1: a detached HEAD names no branch, a repository may have no remote.
---@type table<lookout.GitFactsPart, true>
local FACTS_ASKED = { head = true, remotes = true }
local FACT_PARTS = { "paths", "head", "remotes", "remote_heads" }

-- Argument parsers: any value in, Result out ----------------------------------------------------------

---@param detail string
---@return lookout.Err
local function invalid(detail)
  return result.err({ kind = "local_failed", op = "gitcmd", detail = detail })
end

---@param v any
---@return boolean
local function is_integer(v)
  return type(v) == "number" and v == math.floor(v) and v > -math.huge and v < math.huge
end

---A parser that also accepts nil (answered as nil).
---@param parse fun(v: any): lookout.Result
---@return fun(v: any): lookout.Result
local function optional(parse)
  return function(v)
    if v == nil then
      return result.ok(nil)
    end
    return parse(v)
  end
end

---A parser of a list whose every element `parse` accepts; `nonempty` refuses an empty list. A table
---whose keys are not exactly 1..n (a hole, a [0], a named or fractional key) is refused whole: # and
---ipairs would each read only part of it.
---@param parse fun(v: any): lookout.Result
---@param nonempty boolean
---@return fun(v: any): lookout.Result
local function list_of(parse, nonempty)
  return function(v)
    if not vim.islist(v) then
      return invalid("not a list: " .. vim.inspect(v, { newline = " ", indent = "" }))
    elseif nonempty and #v == 0 then
      return invalid("an empty list")
    end
    local out = {}
    for i, e in ipairs(v) do
      local r = parse(e)
      if not r.ok then
        return invalid(("[%d]: %s"):format(i, r.error.detail))
      end
      out[i] = r.value
    end
    return result.ok(out)
  end
end

---A fetch source: a remote name, or the https URL of a GitHub repository (AD-14's FetchSource).
---@param v any
---@return lookout.Result<string>
local function remote(v)
  if type(v) == "string" and v:find("^https://[%w][%w.-]*:?%d*/[%w_][%w._-]*/[%w_][%w._-]*%.git$") then
    return result.ok(v)
  end
  return path.remote_name(v)
end

---One refspec of a fetch: a full object id and the ref under refs/lookout/ it lands in. A ref under
---refs/lookout/commit/ must be named by that very oid: refs/lookout/commit/<oid>.
---@param v any
---@return lookout.Result<lookout.FetchSpec>
local function fetch_spec(v)
  if type(v) ~= "table" then
    return invalid("not a fetch spec { oid, ref }: " .. vim.inspect(v))
  end
  local oid, ref = path.sha(v.oid), path.ref_name(v.ref)
  if not oid.ok then
    return invalid("oid: " .. oid.error.detail)
  elseif not ref.ok then
    return invalid("ref: " .. ref.error.detail)
  elseif vim.startswith(ref.value, COMMIT_REFS) and ref.value ~= COMMIT_REFS .. oid.value then
    return invalid(("ref: %s is not named by its oid %s"):format(ref.value, oid.value))
  end
  return result.ok({ oid = oid.value, ref = ref.value })
end

---The refspec fetching `spec`: forced ("+") only into a ref a force-push moves.
---@param spec lookout.FetchSpec
---@return string
local function refspec(spec)
  local movable = vim.iter(MOVABLE_REFS):any(function(prefix)
    return vim.startswith(spec.ref, prefix)
  end)
  return (movable and "+" or "") .. spec.oid .. ":" .. spec.ref
end

---A for-each-ref prefix: refs/lookout/ itself, or a ref under it, with or without a trailing "/".
---@param v any
---@return lookout.Result<string>
local function ref_prefix(v)
  if v == REF_ROOT then
    return result.ok(v)
  end
  local r = path.ref_name(type(v) == "string" and v:gsub("/$", "") or v)
  return r.ok and result.ok(v) or r
end

---@param v any
---@return lookout.Result<lookout.GitFactsPart>
local function facts_part(v)
  if type(v) == "string" and FACTS[v] then
    return result.ok(v)
  end
  return invalid("not one of " .. table.concat(FACT_PARTS, ", ") .. ": " .. vim.inspect(v))
end

---@param v any
---@return lookout.Result<0|3>
local function context(v)
  if v == 0 or v == 3 then
    return result.ok(v)
  end
  return invalid("not a context of 0 or 3 lines: " .. vim.inspect(v))
end

---@param v any
---@return lookout.Result<integer>
local function line_number(v)
  if is_integer(v) and v >= 1 then
    return result.ok(v)
  end
  return invalid("not a line number: " .. vim.inspect(v))
end

---@param v any
---@return lookout.Result<boolean>
local function boolean(v)
  if type(v) == "boolean" then
    return result.ok(v)
  end
  return invalid("not a boolean: " .. vim.inspect(v))
end

---A RevArg, parsed again: a full one's sha (answered lowercase) or a short one's revision; answers the
---text git resolves.
---@param v any
---@return lookout.Result<string>
local function rev_text(v)
  local kind = type(v) == "table" and v.kind or nil
  if kind == "full" then
    return path.sha(v.sha)
  elseif kind == "short" then
    local r = path.rev_arg(v.rev)
    return r.ok and result.ok(r.value.sha or r.value.rev) or r
  end
  return invalid("not a RevArg { kind = full, sha } | { kind = short, rev }: " .. vim.inspect(v))
end

---A log range: `<sha>` or `<sha>..<sha>`, each a full object id.
---@param v any
---@return lookout.Result<string>
local function log_range(v)
  if type(v) ~= "string" then
    return invalid("not a range: " .. vim.inspect(v))
  end
  local from, to = v:match("^(.-)%.%.(.*)$")
  local shas = vim.tbl_map(path.sha, from and { from, to } or { v })
  for _, r in ipairs(shas) do
    if not r.ok then
      return r
    end
  end
  return result.ok(table.concat(vim.tbl_map(function(r)
    return r.value
  end, shas), ".."))
end

---LogOpts: nil or { first_parent: boolean?, max_count: integer >= 1? }, answered as the options it adds.
---@param v any
---@return lookout.Result<string[]>
local function log_options(v)
  if v ~= nil and type(v) ~= "table" then
    return invalid("not log options: " .. vim.inspect(v))
  end
  local opts = v or {}
  if opts.first_parent ~= nil and type(opts.first_parent) ~= "boolean" then
    return invalid("first_parent: not a boolean: " .. vim.inspect(opts.first_parent))
  elseif opts.max_count ~= nil and not (is_integer(opts.max_count) and opts.max_count >= 1) then
    return invalid("max_count: not a count >= 1: " .. vim.inspect(opts.max_count))
  end
  local out = {}
  if opts.first_parent then
    out[#out + 1] = "--first-parent"
  end
  if opts.max_count then
    out[#out + 1] = ("--max-count=%d"):format(opts.max_count)
  end
  return result.ok(out)
end

---An absolute, normalized directory: no empty, "." or ".." segment, no trailing "/", no control character.
---@param v any
---@return boolean
local function is_absolute_dir(v)
  if type(v) ~= "string" or v:sub(1, 1) ~= "/" or #v < 2 or v:find(CONTROL) then
    return false
  end
  for _, seg in ipairs(vim.split(v:sub(2), "/", { plain = true })) do
    if seg == "" or seg == "." or seg == ".." then
      return false
    end
  end
  return true
end

---A private worktree's directory: <common>/lookout/worktrees/<name>, the name one segment of
---[A-Za-z0-9._-] not starting with "-" or ".". `v` is { common, dir }; answers dir.
---@param v { common: any, dir: any }
---@return lookout.Result<string>
local function worktree_dir(v)
  if not is_absolute_dir(v.common) then
    return invalid("common: not an absolute, normalized directory: " .. vim.inspect(v.common))
  end
  local under = v.common .. WORKTREES
  local name = type(v.dir) == "string" and vim.startswith(v.dir, under) and v.dir:sub(#under + 1) or ""
  if not name:find("^[%w_][%w._-]*$") then
    return invalid(("not a directory under %s: %s"):format(under, vim.inspect(v.dir)))
  end
  return result.ok(v.dir)
end

-- Building ---------------------------------------------------------------------------------------------

---@alias gitcmd.Arg { [1]: string, [2]: fun(v: any): lookout.Result, [3]: any }

---Parses each argument in order and builds the command from their values; the first argument that
---does not parse refuses the op, naming it.
---@param op lookout.GitOp
---@param args gitcmd.Arg[]   { name, parser, value }
---@param build fun(v: any[]): string[], string[]?, lookout.GitCmdKind?   argv after GLOBAL, writes, kind
---@param asks boolean?   the command asks a question whose "no" is exit 1 (GitCmd.answers)
---@return lookout.Result<lookout.GitCmd>
local function command(op, args, build, asks)
  local values = {}
  for i, a in ipairs(args) do
    local r = a[2](a[3])
    if not r.ok then
      return result.err({ kind = "local_failed", op = "gitcmd." .. op, detail = a[1] .. ": " .. r.error.detail })
    end
    values[i] = r.value
  end
  local rest, writes, kind = build(values)
  return result.ok({
    argv = vim.list_extend(vim.list_slice(GLOBAL), rest),
    kind = kind or "local",
    writes = writes or {},
    answers = asks and { 0, 1 } or { 0 },
  })
end

---Flattens its arguments into one list, skipping nils: a string is one element, a table its elements.
---@return string[]
local function flat(...)
  local out = {}
  for i = 1, select("#", ...) do
    local part = select(i, ...)
    if type(part) == "table" then
      vim.list_extend(out, part)
    elseif part ~= nil then
      out[#out + 1] = part
    end
  end
  return out
end

---@param part lookout.GitFactsPart
---@return lookout.Result<lookout.GitCmd>
function M.facts(part)
  return command("facts", { { "part", facts_part, part } }, function(v)
    return vim.list_slice(FACTS[v[1]])
  end, FACTS_ASKED[part])
end

---@param remote_or_url string
---@param specs lookout.FetchSpec[]
---@return lookout.Result<lookout.GitCmd>
function M.fetch(remote_or_url, specs)
  return command("fetch", { { "remote", remote, remote_or_url }, { "specs", list_of(fetch_spec, true), specs } }, function(v)
    local refspecs = vim.tbl_map(refspec, v[2])
    local writes = vim.tbl_map(function(s)
      return s.ref
    end, v[2])
    local argv = flat(
      "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--no-recurse-submodules", "--no-auto-maintenance",
      "--", v[1], refspecs
    )
    return argv, writes, "fetch"
  end)
end

---Deletes `ref` if it is still at `old` (compare-and-swap).
---@param ref lookout.RefName
---@param old lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.delete_ref(ref, old)
  return command("delete_ref", { { "ref", path.ref_name, ref }, { "old", path.sha, old } }, function(v)
    return { "update-ref", "--no-deref", "-d", v[1], v[2] }, { v[1] }
  end)
end

---Moves `ref` to `new` if it is at `old`, or creates it if `old` is nil and it does not exist yet.
---@param ref lookout.RefName
---@param new lookout.Sha
---@param old lookout.Sha?
---@return lookout.Result<lookout.GitCmd>
function M.update_ref(ref, new, old)
  local args = { { "ref", path.ref_name, ref }, { "new", path.sha, new }, { "old", optional(path.sha), old } }
  return command("update_ref", args, function(v)
    return { "update-ref", "--no-deref", v[1], v[2], v[3] or ("0"):rep(#v[2]) }, { v[1] }
  end)
end

---@param a lookout.Sha
---@param b lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.merge_base(a, b)
  return command("merge_base", { { "a", path.sha, a }, { "b", path.sha, b } }, function(v)
    return { "merge-base", v[1], v[2] }
  end)
end

---Unified diff of `paths` (all when empty) from `base` to `head`, or to the working tree when head is nil,
---with git's default a/ and b/ prefixes (core/hunks reads them).
---@param base lookout.Sha
---@param head lookout.Sha?
---@param paths lookout.RepoPath[]
---@param lines 0|3
---@return lookout.Result<lookout.GitCmd>
function M.diff(base, head, paths, lines)
  local args = {
    { "base", path.sha, base },
    { "head", optional(path.sha), head },
    { "paths", list_of(path.repo_path, false), paths },
    { "context", context, lines },
  }
  return command("diff", args, function(v)
    return flat(
      "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-relative", "--src-prefix=a/", "--dst-prefix=b/",
      "--find-renames", "-U" .. v[4], v[1], v[2], "--", v[3]
    )
  end)
end

---The changed files from `base` to `head` (or the working tree) as NUL-separated raw records: per
---change ":<mode> <mode> <id> <id> <status>", then its path, or from and to for a rename or a copy.
---The ids are full (--no-abbrev), so the head side's names the file's blob (CT-2 revision 3).
---@param base lookout.Sha
---@param head lookout.Sha?
---@return lookout.Result<lookout.GitCmd>
function M.diff_files(base, head)
  return command("diff_files", { { "base", path.sha, base }, { "head", optional(path.sha), head } }, function(v)
    return flat(
      "diff", "--no-color", "--no-ext-diff", "--no-relative", "--raw", "--no-abbrev", "-z", "--find-renames",
      "--find-copies", v[1], v[2], "--"
    )
  end)
end

---The blob at `file` in commit `rev`, unfiltered: `git show` prints a blob's bytes as stored (no smudge
---filter or eol conversion), and --no-textconv keeps a textconv driver from rewriting them.
---@param rev lookout.Sha
---@param file lookout.RepoPath
---@return lookout.Result<lookout.GitCmd>
function M.show(rev, file)
  return command("show", { { "rev", path.sha, rev }, { "path", path.repo_path, file } }, function(v)
    return { "show", "--no-textconv", v[1] .. ":" .. v[2] }
  end)
end

---How many commits `b` has that `a` does not (`a..b`).
---@param a lookout.Sha
---@param b lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.rev_list_count(a, b)
  return command("rev_list_count", { { "a", path.sha, a }, { "b", path.sha, b } }, function(v)
    return { "rev-list", "--count", v[1] .. ".." .. v[2], "--" }
  end)
end

---Exits 0 when `a` is an ancestor of `b`, 1 when not.
---@param a lookout.Sha
---@param b lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.is_ancestor(a, b)
  return command("is_ancestor", { { "a", path.sha, a }, { "b", path.sha, b } }, function(v)
    return { "merge-base", "--is-ancestor", v[1], v[2] }
  end, true)
end

---The commits of `range` (`<sha>` or `<sha>..<sha>`), newest first: per commit six NUL-terminated
---fields, sha, parents, commit time, author name, subject, body (%b: the message after the subject,
---"" when it has none; -z terminates it).
---@param range string
---@param opts lookout.LogOpts?
---@return lookout.Result<lookout.GitCmd>
function M.log(range, opts)
  return command("log", { { "range", log_range, range }, { "opts", log_options, opts } }, function(v)
    return flat("log", "--no-color", "--no-show-signature", "-z", LOG_FORMAT, v[2], v[1], "--")
  end)
end

---Porcelain blame of one line of `file` at `rev` (nil: the working tree); `with_contents` reads the
---file's contents from stdin.
---@param rev lookout.Sha?
---@param file lookout.RepoPath
---@param line integer
---@param with_contents boolean
---@return lookout.Result<lookout.GitCmd>
function M.blame_line(rev, file, line, with_contents)
  local args = {
    { "rev", optional(path.sha), rev },
    { "path", path.repo_path, file },
    { "line", line_number, line },
    { "with_contents", boolean, with_contents },
  }
  return command("blame_line", args, function(v)
    local contents = v[4] and { "--contents", "-" } or nil
    return flat("blame", "--porcelain", "-L", ("%d,%d"):format(v[3], v[3]), contents, v[1], "--", v[2])
  end)
end

---The generated-file attribute (core/generated) of `paths` as recorded at commit `source`, NUL-separated.
---@param source lookout.Sha
---@param paths lookout.RepoPath[]
---@return lookout.Result<lookout.GitCmd>
function M.check_attr(source, paths)
  local args = { { "source", path.sha, source }, { "paths", list_of(path.repo_path, true), paths } }
  return command("check_attr", args, function(v)
    return flat("check-attr", "-z", "--source=" .. v[1], generated.ATTRIBUTE, "--", v[2])
  end)
end

---Adds a private worktree at `dir`, detached at `oid`.
---@param common string  the git common directory
---@param dir string     <common>/lookout/worktrees/<name>
---@param oid lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.worktree_add(common, dir, oid)
  local args = { { "dir", worktree_dir, { common = common, dir = dir } }, { "oid", path.sha, oid } }
  return command("worktree_add", args, function(v)
    return { "worktree", "add", "--detach", "--quiet", "--", v[1], v[2] }, { v[1] }
  end)
end

---Removes the private worktree at `dir`; git refuses one that is not clean (no --force).
---@param common string
---@param dir string
---@return lookout.Result<lookout.GitCmd>
function M.worktree_remove(common, dir)
  return command("worktree_remove", { { "dir", worktree_dir, { common = common, dir = dir } } }, function(v)
    return { "worktree", "remove", "--", v[1] }, { v[1] }
  end)
end

---@return lookout.Result<lookout.GitCmd>
function M.worktree_list()
  return command("worktree_list", {}, function()
    return { "worktree", "list", "--porcelain", "-z" }
  end)
end

---The first commit `oid` reaches that no branch, tag, remote-tracking or lookout ref does; empty output: none.
---A rescued ref does not count (core/refs). `--all` would not do: it counts every worktree's HEAD as a ref.
---@param oid lookout.Sha
---@return lookout.Result<lookout.GitCmd>
function M.off_refs(oid)
  return command("off_refs", { { "oid", path.sha, oid } }, function(v)
    return { "rev-list", "--max-count=1", v[1], "--not", "--branches", "--tags", "--remotes", "--exclude=" .. refs.RESCUED .. "*", "--glob=" .. REF_ROOT .. "*", "--" }
  end)
end

---The status of the private worktree at `dir`, NUL-separated: its changes, its untracked files, and what git
---ignores (a wholly ignored directory as one entry, its files not listed). Empty output means clean.
---@param common string
---@param dir string
---@return lookout.Result<lookout.GitCmd>
function M.status_porcelain(common, dir)
  return command("status_porcelain", { { "dir", worktree_dir, { common = common, dir = dir } } }, function(v)
    return { "-C", v[1], "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching" }
  end)
end

---The blob id of stdin's bytes; writes no object.
---@return lookout.Result<lookout.GitCmd>
function M.hash_object_stdin()
  return command("hash_object_stdin", {}, function()
    return { "hash-object", "--stdin" }
  end)
end

---The commit a RevArg names: exits 1 with no output when it names none.
---@param rev lookout.RevArg
---@return lookout.Result<lookout.GitCmd>
function M.rev_parse(rev)
  return command("rev_parse", { { "rev", rev_text, rev } }, function(v)
    return { "rev-parse", "--verify", "--quiet", "--end-of-options", v[1] .. "^{commit}" }
  end, true)
end

---Every ref under `prefix` (refs/lookout/ or below), one "<oid> <ref>" per line.
---@param prefix string
---@return lookout.Result<lookout.GitCmd>
function M.list_refs(prefix)
  return command("list_refs", { { "prefix", ref_prefix, prefix } }, function(v)
    return { "for-each-ref", "--format=%(objectname) %(refname)", v[1] }
  end)
end

---git's own version ("git version X.Y.Z ..."): the global --version, which needs no repository.
---@return lookout.Result<lookout.GitCmd>
function M.version()
  return command("version", {}, function()
    return { "--version" }
  end)
end

-- classify ---------------------------------------------------------------------------------------------

---Packs arguments with their count, so trailing nils survive unpack.
local function pack(...)
  return { n = select("#", ...), ... }
end

---The index of the first `x` in `list`, or nil.
---@param list string[]
---@param x string
---@return integer?
local function index_of(list, x)
  for i, e in ipairs(list) do
    if e == x then
      return i
    end
  end
end

---The elements of `list` between `from` and `to` that do not start with "-".
local function operands(list, from, to)
  return vim.tbl_filter(function(e)
    return e:sub(1, 1) ~= "-"
  end, vim.list_slice(list, from, to))
end

---The common directory a private worktree's directory names.
---@param dir string?
---@return string?
local function common_of(dir)
  return dir and dir:match("^(.*)" .. vim.pesc(WORKTREES) .. "[^/]+$")
end

---Per op, the arguments that might have built `r` (the argv after GLOBAL), or nil. Loose on purpose:
---classify builds the op from them again and keeps it only when the argv is identical.
---@type { [1]: lookout.GitOp, [2]: fun(r: string[]): table? }[]
local DECODERS = {
  { "facts", function(r)
    for _, part in ipairs(FACT_PARTS) do
      if vim.deep_equal(r, FACTS[part]) then
        return pack(part)
      end
    end
  end },
  { "fetch", function(r)
    local dd = index_of(r, "--")
    if not dd then
      return nil
    end
    local specs = {}
    for k = dd + 2, #r do
      local oid, ref = r[k]:match("^%+?(%x+):(.*)$")
      specs[#specs + 1] = { oid = oid, ref = ref }
    end
    return pack(r[dd + 1], specs)
  end },
  { "delete_ref", function(r)
    return pack(r[4], r[5])
  end },
  { "update_ref", function(r)
    local old = r[5]
    return pack(r[3], r[4], old and not old:find("^0+$") and old or nil)
  end },
  { "merge_base", function(r)
    return pack(r[2], r[3])
  end },
  { "is_ancestor", function(r)
    return pack(r[3], r[4])
  end },
  { "diff", function(r)
    local dd = index_of(r, "--") or #r + 1
    local revs = operands(r, 2, dd - 1)
    local lines = tonumber((vim.tbl_filter(function(e)
      return e:find("^%-U%d$") ~= nil
    end, r)[1] or ""):sub(3))
    return pack(revs[1], revs[2], vim.list_slice(r, dd + 1), lines)
  end },
  { "diff_files", function(r)
    local revs = operands(r, 2, (index_of(r, "--") or #r + 1) - 1)
    return pack(revs[1], revs[2])
  end },
  { "show", function(r)
    local rev, file = (r[3] or ""):match("^(%x+):(.*)$")
    return pack(rev, file)
  end },
  { "rev_list_count", function(r)
    local a, b = (r[3] or ""):match("^(.-)%.%.(.*)$")
    return pack(a, b)
  end },
  { "log", function(r)
    local max = vim.tbl_filter(function(e)
      return e:find("^%-%-max%-count=") ~= nil
    end, r)[1]
    local opts = { first_parent = index_of(r, "--first-parent") and true or nil, max_count = max and tonumber(max:sub(13)) }
    return pack(r[#r - 1], opts)
  end },
  { "blame_line", function(r)
    local dd = index_of(r, "--") or #r + 1
    local rev = r[dd - 1] and r[dd - 1]:find("^%x+$") and r[dd - 1] or nil
    local line = tonumber((r[4] or ""):match("^(%d+),"))
    return pack(rev, r[dd + 1], line, index_of(r, "--contents") ~= nil)
  end },
  { "check_attr", function(r)
    local dd = index_of(r, "--") or #r + 1
    return pack((r[3] or ""):match("^%-%-source=(.*)$"), vim.list_slice(r, dd + 1))
  end },
  { "worktree_add", function(r)
    local dir = r[#r - 1]
    return pack(common_of(dir), dir, r[#r])
  end },
  { "worktree_remove", function(r)
    return pack(common_of(r[#r]), r[#r])
  end },
  { "worktree_list", function()
    return pack()
  end },
  { "off_refs", function(r)
    return pack(r[3])
  end },
  { "status_porcelain", function(r)
    return pack(common_of(r[2]), r[2])
  end },
  { "hash_object_stdin", function()
    return pack()
  end },
  { "rev_parse", function(r)
    local parsed = path.rev_arg((r[#r] or ""):match("^(.*)%^{commit}$"))
    return parsed.ok and pack(parsed.value) or nil
  end },
  { "list_refs", function(r)
    return pack(r[#r])
  end },
  { "version", function()
    return pack()
  end },
}

---The op that builds exactly `argv` (the arguments after `git`), or nil: anything that is not a list of
---strings, or that no op of the closed set builds from any arguments it accepts.
---@param argv any
---@return lookout.GitOp?
function M.classify(argv)
  if not vim.islist(argv) or #argv <= #GLOBAL then
    return nil
  end
  for i, a in ipairs(argv) do
    if type(a) ~= "string" or (i <= #GLOBAL and a ~= GLOBAL[i]) then
      return nil
    end
  end
  local rest = vim.list_slice(argv, #GLOBAL + 1)
  for _, d in ipairs(DECODERS) do
    local op, args = d[1], d[2](rest)
    local built = args and M[op](unpack(args, 1, args.n))
    if built and built.ok and vim.deep_equal(built.value.argv, argv) then
      return op
    end
  end
  return nil
end

return M
