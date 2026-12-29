-- core/git_parse: git's output and exit, read into lookout's typed answers (AD-2, FR-004). Pure (INV-1):
-- stdout arrives as a string and a run's end as plain lookout.ProcessOutput data, and nothing here raises.
-- What each function answers:
--   * the readers of git's output (parse_*, sha_line, head_state, head_and_remotes, version,
--     missing_commit, and the decoder raw_changes returns) answer a lookout.Result;
--   * the readers of an exit that is the caller's to judge (ancestry, resolved, and the decoder on_success
--     returns) answer a lookout.Result for the exits they decide and nil for any other exit;
--   * the framing helpers answer plain values: lines_of and nul_fields a string[], exit_detail a string,
--     on_success and raw_changes a decoder function, and the error constructors a lookout.Err.
-- shell/git.lua runs the argv core/gitcmd builds and hands the output here; what only a process or the
-- disk can tell (a timeout, which commits to probe for and when, where a work tree is, a directory's real
-- path) stays there.
--
-- Output that does not parse into the typed answer is the op's local_failed with an "unexpected git
-- output: " detail; parse_generated alone answers core/generated's local_failed{op = "check_attr"} as it
-- is, its detail without that prefix. A failing exit is described by `exit_detail`: git's status and a
-- cleaned excerpt of what it said, never decided from git's (localized) message.

local generated = require("lookout.core.generated")
local path = require("lookout.core.path")
local result = require("lookout.core.result")
local text = require("lookout.core.text")

local M = {}

local DETAIL_CHARS = 200
local LOG_FIELDS = 6 -- sha, parents, commit time, author, subject, body: gitcmd's log format

---What a raw diff record's status letter answers as a lookout.FileStatus. A type change (T) changed content in
---place, so it answers "M". So does an unmerged path (U), which git prints only in a diff against the index:
---against a commit, as diff_files always asks, a conflicted file is an M already.
---@type table<string, lookout.FileStatus>
local STATUS = { A = "A", M = "M", D = "D", R = "R", C = "C", T = "M", U = "M" }

-- Errors -------------------------------------------------------------------------------------------------

---@param op string
---@param detail string
---@return lookout.Err
function M.local_failed(op, detail)
  return result.err({ kind = "local_failed", op = op, detail = detail })
end

---@param op string
---@param what string  what did not parse
---@return lookout.Err
function M.unexpected(op, what)
  return M.local_failed(op, "unexpected git output: " .. what)
end

---@param op string
---@param detail string
---@param git_login lookout.GitLogin?  when git could not log in
---@return lookout.Err
function M.fetch_failed(op, detail, git_login)
  return result.err({ kind = "fetch_failed", from = "remote", op = op, detail = detail, git_login = git_login })
end

---@param sha lookout.Sha
---@return lookout.Err
function M.object_missing(sha)
  return result.err({ kind = "object_missing", sha = sha })
end

---A command stopped at its timeout: the remote's fetch_failed for a fetch, op's local_failed for any other.
---@param op string
---@param kind lookout.GitCmdKind
---@param ms integer
---@return lookout.Err
function M.timed_out(op, kind, ms)
  local detail = ("timed out after %d ms"):format(ms)
  if kind == "fetch" then
    return M.fetch_failed(op, detail)
  end
  return M.local_failed(op, detail)
end

-- Exits ----------------------------------------------------------------------------------------------------

---The byte length of the character starting at byte `i`, counted as Neovim's strchars counts: a lead byte
---and every continuation byte its UTF-8 length calls for, else that one byte alone.
---@param s string
---@param i integer
---@return integer
local function char_len(s, i)
  local b = s:byte(i)
  local n = b < 0xC0 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or b < 0xF8 and 4 or b < 0xFC and 5 or b < 0xFE and 6 or 1
  for k = i + 1, i + n - 1 do
    local c = s:byte(k)
    if c == nil or c < 0x80 or c > 0xBF then
      return 1
    end
  end
  return n
end

---`s` when it holds at most `max` characters; else its first `max - 1` and "…".
---@param s string
---@param max integer
---@return string
local function clipped(s, max)
  local i, count, keep = 1, 0, 0
  while i <= #s do
    count = count + 1
    if count > max then
      return s:sub(1, keep) .. "…"
    end
    i = i + char_len(s, i)
    if count == max - 1 then
      keep = i - 1
    end
  end
  return s
end

---git's exit status and what it said, cleaned to one line of at most DETAIL_CHARS characters.
---@param out lookout.ProcessOutput
---@return string
function M.exit_detail(out)
  local said = clipped(text.single_line(text.sanitize(out.stderr)), DETAIL_CHARS)
  local status = ("git exited %d"):format(out.code)
  return said == "" and status or (status .. ": " .. said)
end

---What git says when it could not log in to an `https://` remote, each naming its URL. shell/process asks for
---git's messages untranslated.
---@type { said: string, state: "missing" | "refused" }[]
local LOGIN_SAID = {
  { said = "could not read Username for 'https://([^'/]+)", state = "missing" },
  { said = "could not read Password for 'https://([^'/]+)", state = "missing" },
  { said = "Authentication failed for 'https://([^'/]+)", state = "refused" },
}

---The login git lacked for a fetch that failed, from its stderr; nil when that is not why, or when the URL
---names no plain host.
---@param stderr string
---@return lookout.GitLogin?
function M.git_login(stderr)
  for _, s in ipairs(LOGIN_SAID) do
    local authority = stderr:match(s.said)
    -- user and password before the last "@"; a port after the host
    local host = authority and authority:gsub("^.*@", ""):gsub(":%d*$", ""):match("^%w[%w.-]*$")
    if host then
      return { host = host:lower(), state = s.state }
    end
  end
  return nil
end

---A decoder of a run that exited 0, through `parse` of its stdout; nil for any other exit.
---@param parse fun(stdout: string): lookout.Result
---@return fun(out: lookout.ProcessOutput): lookout.Result?
function M.on_success(parse)
  return function(out)
    return out.code == 0 and parse(out.stdout) or nil
  end
end

-- Framing -------------------------------------------------------------------------------------------------

---`stdout` split at each `terminator`; a last piece without one is kept.
---@param stdout string
---@param terminator string
---@return string[]
local function terminated(stdout, terminator)
  local out = vim.split(stdout, terminator, { plain = true })
  if out[#out] == "" then
    out[#out] = nil
  end
  return out
end

---Lines without their LF or CRLF ending (as core/hunks reads them); a last line without one is kept.
---@param stdout string
---@return string[]
function M.lines_of(stdout)
  return vim.tbl_map(function(line)
    return (line:gsub("\r$", ""))
  end, terminated(stdout, "\n"))
end

---Output that is text: its lines, as `lines_of` reads them.
---@param stdout string
---@return lookout.Result<string[]>
function M.parse_lines(stdout)
  return result.ok(M.lines_of(stdout))
end

---NUL-terminated fields (-z output).
---@param stdout string
---@return string[]
function M.nul_fields(stdout)
  return terminated(stdout, "\0")
end

---Parses every element of `list` with `parse`; the first that fails refuses the whole list as `op`'s.
---@generic T
---@param op string
---@param list any[]
---@param parse fun(v: any): lookout.Result<T>
---@return lookout.Result<T[]>
function M.parse_all(op, list, parse)
  local out = {}
  for i, v in ipairs(list) do
    local r = parse(v)
    if not r.ok then
      return M.unexpected(op, r.error.detail)
    end
    out[i] = r.value
  end
  return result.ok(out)
end

-- Single values ----------------------------------------------------------------------------------------------

---One object id on a line of its own.
---@param op string
---@param stdout string
---@return lookout.Result<lookout.Sha>
function M.sha_line(op, stdout)
  local r = path.sha(vim.trim(stdout))
  return r.ok and r or M.unexpected(op, r.error.detail)
end

---`rev-list --count`: one count on a line of its own.
---@param stdout string
---@return lookout.Result<integer>
function M.parse_count(stdout)
  local n = vim.trim(stdout)
  return n:find("^%d+$") and result.ok(tonumber(n)) or M.unexpected("rev_list_count", "not a count: " .. n)
end

---`merge-base --is-ancestor`: exit 0 is an ancestor, exit 1 is not; nil for any other exit (a failure).
---@param out lookout.ProcessOutput
---@return lookout.Result<boolean>?
function M.ancestry(out)
  return out.code <= 1 and result.ok(out.code == 0) or nil
end

---`rev-parse` of the revision `rev` (as `:Review` was given it): exit 0 answers its commit, exit 1 names
---`rev` as no commit; nil for any other exit (a failure).
---@param rev string
---@param out lookout.ProcessOutput
---@return lookout.Result<lookout.Sha>?
function M.resolved(rev, out)
  if out.code == 1 then
    return M.local_failed("resolve_rev", tostring(rev) .. " names no commit")
  end
  return out.code == 0 and M.sha_line("resolve_rev", out.stdout) or nil
end

-- Facts -------------------------------------------------------------------------------------------------

---`rev-parse --show-toplevel --git-common-dir`: two absolute paths.
---@param stdout string
---@return lookout.Result<{ toplevel: string, common_dir: string }>
function M.parse_paths(stdout)
  local lines = M.lines_of(stdout)
  if #lines ~= 2 or lines[1]:sub(1, 1) ~= "/" or lines[2]:sub(1, 1) ~= "/" then
    return M.unexpected("facts", "not a toplevel and a common directory: " .. vim.inspect(lines))
  end
  return result.ok({ toplevel = lines[1], common_dir = lines[2] })
end

---Where HEAD is, from `symbolic-ref --quiet HEAD` (exit 1: detached) and `rev-parse HEAD^{commit}`
---(exit 1: no commit).
---@param symbolic lookout.ProcessOutput
---@param resolved lookout.ProcessOutput
---@return lookout.Result<lookout.HeadState>
function M.head_state(symbolic, resolved)
  for _, out in ipairs({ symbolic, resolved }) do
    if out.code ~= 0 and out.code ~= 1 then
      return M.local_failed("facts", M.exit_detail(out))
    end
  end
  local branch = symbolic.code == 0 and (vim.trim(symbolic.stdout):gsub("^refs/heads/", "")) or nil
  if resolved.code == 1 then
    if not branch then
      return M.unexpected("facts", "HEAD names neither a branch nor a commit")
    end
    return result.ok({ kind = "unborn", name = branch })
  end
  local oid = M.sha_line("facts", resolved.stdout)
  if not oid.ok then
    return oid
  elseif branch then
    return result.ok({ kind = "branch", name = branch, oid = oid.value })
  end
  return result.ok({ kind = "detached", oid = oid.value })
end

---The runs facts reads beside the checkout's paths, each by name.
---@class lookout.git_parse.FactReads
---@field symbolic lookout.ProcessOutput      `symbolic-ref --quiet HEAD`
---@field resolved lookout.ProcessOutput      `rev-parse HEAD^{commit}`
---@field remotes lookout.ProcessOutput       the remote URLs (parse_remotes); exit 1 is none configured
---@field remote_heads lookout.ProcessOutput  the remotes' tracking HEADs (parse_remote_heads)

---HEAD (`head_state`), the remotes and their tracking HEADs. A failing exit of a remote read refuses
---before any output is read; then the first read that does not parse refuses, HEAD before the remotes
---before their HEADs.
---@param reads lookout.git_parse.FactReads
---@return lookout.Result<{ head: lookout.HeadState, remotes: lookout.GitRemote[], remote_heads: table<string, string> }>
function M.head_and_remotes(reads)
  if reads.remotes.code > 1 then
    return M.local_failed("facts", M.exit_detail(reads.remotes))
  elseif reads.remote_heads.code ~= 0 then
    return M.local_failed("facts", M.exit_detail(reads.remote_heads))
  end
  local head = M.head_state(reads.symbolic, reads.resolved)
  local urls, heads = M.parse_remotes(reads.remotes.stdout), M.parse_remote_heads(reads.remote_heads.stdout)
  for _, r in ipairs({ head, urls, heads }) do
    if not r.ok then
      return r
    end
  end
  return result.ok({ head = head.value, remotes = urls.value, remote_heads = heads.value })
end

---`config --null --get-regexp ^remote\..*\.url$`: "remote.<name>.url\n<url>" records, in config order.
---A remote with several URLs is answered with its first, the one git fetches from.
---@param stdout string
---@return lookout.Result<lookout.GitRemote[]>
function M.parse_remotes(stdout)
  local remotes, seen = {}, {}
  for _, record in ipairs(M.nul_fields(stdout)) do
    local name, url = record:match("^remote%.(.+)%.url\n(.*)$")
    if not name then
      return M.unexpected("facts", "not a remote URL: " .. record)
    elseif not seen[name] then
      seen[name] = true
      remotes[#remotes + 1] = { name = name, url = url }
    end
  end
  return result.ok(remotes)
end

---`for-each-ref --format=%(refname)%00%(symref) refs/remotes/*/HEAD`: remote name → the branch its
---tracking HEAD names. A HEAD that is not a symbolic ref names none.
---@param stdout string
---@return lookout.Result<table<string, string>>
function M.parse_remote_heads(stdout)
  local heads = {}
  for _, line in ipairs(M.lines_of(stdout)) do
    local remote, target = line:match("^refs/remotes/(.+)/HEAD%z(.*)$")
    if not remote then
      return M.unexpected("facts", "not a remote HEAD: " .. line)
    end
    heads[remote] = target:match("^refs/remotes/" .. vim.pesc(remote) .. "/(.+)$")
  end
  return result.ok(heads)
end

---`git --version`: the major.minor.patch of "git version X.Y.Z ..." (vendor suffixes after it), parsed. A
---number with a leading zero makes it no version and so unexpected output, refused here because the `parse` of
---Neovim 0.10 takes one; a failing exit is version's failure.
---@param out lookout.ProcessOutput
---@param parse fun(version: string, opts: { strict: boolean }): vim.Version?  vim.version.parse: pure, but INV-1 keeps vim.version out of the core
---@return lookout.Result<vim.Version>
function M.version(out, parse)
  if out.code ~= 0 then
    return M.local_failed("version", M.exit_detail(out))
  end
  local named = out.stdout:match("^git version (%d+%.%d+%.%d+)%f[^%d]")
  local leading_zero = named and ("." .. named):find("%.0%d")
  local version = named and not leading_zero and parse(named, { strict = true })
  return version and result.ok(version) or M.unexpected("version", "not git's version: " .. vim.inspect(out.stdout))
end

-- Refs and objects ------------------------------------------------------------------------------------------

---The probe `rev-parse --verify --quiet <sha>^{commit}`, asked once a read naming `sha` failed: exit 1 answers
---`sha` (lowercase) as the commit the repository lacks, exit 0 answers none missing, any other exit is
---op's failure.
---@param op string
---@param sha string
---@param out lookout.ProcessOutput
---@return lookout.Result<lookout.Sha?>
function M.missing_commit(op, sha, out)
  if out.code == 1 then
    return result.ok(sha:lower())
  end
  return out.code == 0 and result.ok(nil) or M.local_failed(op, M.exit_detail(out))
end

---`for-each-ref --format=%(objectname) %(refname)`.
---@param op string
---@param stdout string
---@return lookout.Result<lookout.RefEntry[]>
function M.parse_refs(op, stdout)
  return M.parse_all(op, M.lines_of(stdout), function(line)
    local oid, ref = line:match("^(%x+) (refs/%S+)$")
    local sha = path.sha(oid)
    return sha.ok and result.ok({ ref = ref, oid = sha.value }) or sha
  end)
end

---`diff --raw --no-abbrev -z --find-renames --find-copies`: per change a header field
---":<mode> <mode> <id> <id> <status>", then one path, or two (from, to) for a rename or a copy.
---The head side's id is the file's blob at head. A zero id names none (a deleted file, an unmerged
---path), and against the working tree (`worktree`) no id is answered: git hashes only a file whose
---stat matches the index, so its ids would name some unsaved files and not others.
---@param worktree boolean  head is the working tree
---@return fun(stdout: string): lookout.Result<lookout.FileChange[]>
function M.raw_changes(worktree)
  return function(stdout)
    local fields, changes, i = M.nul_fields(stdout), {}, 1
    while i <= #fields do
      local id, letter = fields[i]:match("^:%d+ %d+ %x+ (%x+) (%u)%d*$")
      local status = STATUS[letter]
      local moved = status == "R" or status == "C"
      local from, to = fields[i + 1], fields[i + (moved and 2 or 1)]
      if not status or to == nil then
        return M.unexpected("diff_files", "not a raw diff record: " .. vim.inspect(vim.list_slice(fields, i, i + 2)))
      end
      local blob = path.sha(id)
      if not blob.ok then
        return M.unexpected("diff_files", blob.error.detail)
      end
      local paths = M.parse_all("diff_files", moved and { to, from } or { to }, path.repo_path)
      if not paths.ok then
        return paths
      end
      changes[#changes + 1] = {
        path = paths.value[1],
        previous_path = paths.value[2],
        status = status,
        blob = not (worktree or blob.value:find("^0+$")) and blob.value or nil,
      }
      i = i + (moved and 3 or 2)
    end
    return result.ok(changes)
  end
end

---`log -z` in gitcmd's format: LOG_FIELDS NUL-terminated fields per commit, newest first.
---@param stdout string
---@return lookout.Result<lookout.LogCommit[]>
function M.parse_log(stdout)
  local fields = M.nul_fields(stdout)
  if #fields % LOG_FIELDS ~= 0 then
    return M.unexpected("log", ("%d fields, not %d per commit"):format(#fields, LOG_FIELDS))
  end
  local commits = {}
  for i = 1, #fields, LOG_FIELDS do
    local sha = path.sha(fields[i])
    local parents = M.parse_all("log", vim.split(fields[i + 1], " ", { trimempty = true }), path.sha)
    local at = fields[i + 2]:find("^%d+$") and tonumber(fields[i + 2])
    if not sha.ok then
      return M.unexpected("log", sha.error.detail)
    elseif not parents.ok then
      return parents
    elseif not at then
      return M.unexpected("log", "not a commit time: " .. fields[i + 2])
    end
    commits[#commits + 1] = {
      sha = sha.value,
      parents = parents.value,
      at = at,
      author = fields[i + 3],
      subject = fields[i + 4],
      body = fields[i + 5],
    }
  end
  return result.ok(commits)
end

---`worktree list --porcelain -z`: per worktree, "worktree <dir>", then attribute fields ("HEAD <oid>",
---"branch ...", "detached", "bare", "prunable <reason>", ...), then an empty field. An unborn HEAD is all
---zeros: no head. git calls a worktree prunable when its directory (or the .git file in it) is gone.
---@param stdout string
---@return lookout.Result<lookout.WorktreeEntry[]>
function M.parse_worktrees(stdout)
  local entries, current = {}, nil
  for _, field in ipairs(M.nul_fields(stdout)) do
    local dir = field:match("^worktree (.+)$")
    local oid = field:match("^HEAD (%x+)$")
    if dir then
      current = { dir = dir, prunable = false }
      entries[#entries + 1] = current
    elseif not current then
      return M.unexpected("worktree_list", "a field before the first worktree: " .. field)
    elseif field == "" then
      current = nil
    elseif oid and not oid:find("^0+$") then
      local sha = path.sha(oid)
      if not sha.ok then
        return M.unexpected("worktree_list", sha.error.detail)
      end
      current.head = sha.value
    elseif field == "prunable" or vim.startswith(field, "prunable ") then
      current.prunable = true
    end
  end
  return result.ok(entries)
end

---`status --porcelain -z --ignored`: clean when git prints nothing; `ignored` when all it prints are ignored
---files (`!! <path>`), which `git worktree remove` would delete without a word; else `changed`.
---@param stdout string
---@return lookout.Result<lookout.WorktreeState>
function M.parse_worktree_state(stdout)
  if stdout == "" then
    return result.ok("clean")
  end
  for _, entry in ipairs(vim.split(stdout, "\0", { plain = true, trimempty = true })) do
    if not vim.startswith(entry, "!! ") then
      return result.ok("changed")
    end
  end
  return result.ok("ignored")
end

---check-attr's marks as GitPort answers them: true for generated, false for not generated, and no
---entry for a path with no mark.
---@param stdout string
---@return lookout.Result<table<lookout.RepoPath, boolean>>
function M.parse_generated(stdout)
  local marks = generated.parse_check_attr(stdout)
  if not marks.ok then
    return marks
  end
  local out = {}
  for p, mark in pairs(marks.value) do
    out[p] = mark == "generated"
  end
  return result.ok(out)
end

return M
