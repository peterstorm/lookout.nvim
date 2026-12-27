-- Run a body with git answering as a script says, for the shell specs of lookout's git port. The git shim
-- first on PATH (tests/support/bin/git) runs whatever LOOKOUT_REAL_GIT names; pointing that at a stand-in
-- script makes every git command lookout runs (wherever, with whatever arguments) run the stand-in
-- instead. The environment is restored however the body ends, before its error is re-raised unchanged,
-- so the after-each checks (which run git themselves) see the real git again.
--
--   local fake_git = require("support.fake_git")
--   fake_git.with_git_answering("git version 2.45.1\n", function() ... end)      -- stdout, exit 0
--   fake_git.with_git_running("echo 'fatal: broken' >&2\nexit 3", function() ... end)
--   fake_git.with_env({ GIT_TEST_ASSUME_DIFFERENT_OWNER = "1" }, function() ... end)
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s24):
--   with_env(vars, fn)             git_spec's with_env(name, value, fn) is with_env({ [name] = value }, fn);
--                                  `false` unsets a variable for the body.
--   with_git_answering(stdout, fn) git_spec's and ports_spec's copies: the stand-in drains its stdin,
--                                  then writes `stdout` byte for byte and exits 0.
--   with_git_running(body, fn)     git_spec's copy: the stand-in is `#!/bin/sh` and `body`.
-- Each answers what `fn` answers. The stand-ins live in fresh directories under support.world's temp tree
-- (world.tmpdir, required on first use).

local patch = require("support.patch")

local M = {}

---A patch setting each of `vars` (false: unset) in the environment; undoing it restores every one.
---@param vars table<string, string|false>
---@return support.patch.Patch
function M.env(vars)
  return function()
    local saved = {}
    for name, value in pairs(vars) do
      saved[name] = { value = vim.env[name] }
      vim.env[name] = value or nil
    end
    return function()
      for name, old in pairs(saved) do
        vim.env[name] = old.value
      end
    end
  end
end

---Runs `fn` with `vars` set in the environment (false unsets one), restored however it ends.
---@param vars table<string, string|false>
---@param fn fun(): ...
---@return ...
function M.with_env(vars, fn)
  return patch.with_patched(M.env(vars), fn)
end

---@param file string
---@param content string
local function write_file(file, content)
  local f = assert(io.open(file, "wb"))
  f:write(content)
  f:close()
end

---A fresh executable stand-in git running the shell script `body`; answers its path.
---@param body string
---@return string
function M.stand_in(body)
  local dir = require("support.world").tmpdir("fake-git")
  local git = dir .. "/git"
  write_file(git, "#!/bin/sh\n" .. body .. "\n")
  assert(vim.uv.fs_chmod(git, tonumber("755", 8)))
  return git
end

---Runs `fn` with every git command running the shell script `body` in place of the real git.
---@param body string
---@param fn fun(): ...
---@return ...
function M.with_git_running(body, fn)
  return M.with_env({ LOOKOUT_REAL_GIT = M.stand_in(body) }, fn)
end

---Runs `fn` with every git command draining its stdin, then answering `stdout` and exiting 0.
---@param stdout string
---@param fn fun(): ...
---@return ...
function M.with_git_answering(stdout, fn)
  local dir = require("support.world").tmpdir("fake-git-stdout")
  write_file(dir .. "/stdout", stdout)
  return M.with_git_running(("cat >/dev/null\ncat '%s/stdout'"):format(dir), fn)
end

return M
