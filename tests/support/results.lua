-- lookout.Result values for specs: building the ones a fake port answers, and reading the ones lookout
-- answers with a failure that names what was expected.
--
--   local results = require("support.results")
--   local ok, err, sha = results.ok, results.err, results.sha
--   cb(ok({ sha(1), sha(2) })); cb(err({ kind = "fetch_failed", from = "git", op = "fetch", detail = "" }))
--   local value = results.value_of(parse(text), "parse")
--   local e = results.error_of(parse(""), "parse", "local_failed")
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s15, s21, s22):
--   ok(v) / err(e)          every orchestrator spec's, health_spec's, async_spec's and object_refetch's
--                           ok/err constructors, unchanged.
--   sha(n)                  every `sha(n)` formatter ("%040x"). The core specs' random `sha(rand)`
--                           generators (object_need, gitcmd) are generators, not this.
--   value_of(r, what?)      repo_spec, path_spec, object_need_spec, gh_parse_spec, gitcmd_spec,
--                           git_write_confinement, ports_spec, gh_spec, acceptance/session_spec's
--                           value_of and git_spec's ok(r, what). The copies' defaults for `what`
--                           ("choose", "parse", "need") become "result": pass the old word to keep the
--                           old failure text. A non-table answer fails too (as the guarded copies did)
--                           instead of raising an index error.
--   error_of(r, what?, kind?)
--                           repo_spec, path_spec, object_need_spec, gh_parse_spec and gh_spec's
--                           error_of; background_notice's error_of(r, kind, what) is
--                           error_of(r, what, kind) (argument order). index_machine_spec's
--                           error_of(kind, rand) builds errors and is not this.
-- Failures are raised at the caller's level, so the runner reports the spec line.

local M = {}

---@generic T
---@param v T
---@return { ok: true, value: T }
function M.ok(v)
  return { ok = true, value = v }
end

---@generic E
---@param e E
---@return { ok: false, error: E }
function M.err(e)
  return { ok = false, error = e }
end

---A 40-hex SHA made from `n`: sha(1) = "000...001".
---@param n integer
---@return string
function M.sha(n)
  return ("%040x"):format(n)
end

---`r`'s value; fails "<what>: expected ok, got <r>" unless `r` is an ok Result.
---@param r any
---@param what string?
---@return any
function M.value_of(r, what)
  if not (type(r) == "table" and r.ok == true) then
    error(("%s: expected ok, got %s"):format(what or "result", vim.inspect(r)), 2)
  end
  return r.value
end

---`r`'s error; fails "<what>: expected an error, got <r>" unless `r` is a failed Result, and, with
---`kind`, "<what>: expected a <kind> error, got <r>" unless its error has that kind.
---@param r any
---@param what string?
---@param kind string?
---@return any
function M.error_of(r, what, kind)
  what = what or "result"
  if not (type(r) == "table" and r.ok == false) then
    error(("%s: expected an error, got %s"):format(what, vim.inspect(r)), 2)
  end
  if kind ~= nil and not (type(r.error) == "table" and r.error.kind == kind) then
    error(("%s: expected a %s error, got %s"):format(what, kind, vim.inspect(r)), 2)
  end
  return r.error
end

---`line` without the failure of the refetch an object_missing quotes, which is git's to word; a line quoting
---none answers as one that says so.
---@param line string
---@return string
function M.uncaused(line)
  local bare, n = line:gsub("(could not be fetched): git exited 128: .*not our ref %x+", "%1")
  return n == 1 and bare or "no failed refetch quoted: " .. line
end

---The err `r` with an object_missing, without its cause: git's words for an object origin does not serve.
---@param r lookout.Result
---@return lookout.Err
function M.missing_uncaused(r)
  local e = M.error_of(r, "the read", "object_missing")
  assert(e.cause and e.cause:find("not our ref", 1, true), "no failed refetch quoted: " .. vim.inspect(e))
  local bare = vim.deepcopy(e)
  bare.cause = nil
  return M.err(bare)
end

return M
