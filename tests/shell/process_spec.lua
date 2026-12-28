-- shell/process: the only runner of processes (AD-8, AD-2, AD-12, NFR-001, NFR-022), judged over fake
-- `git` and `gh` executables written to a temp directory put first on PATH. The fake's first argument
-- picks its behavior, so every case runs a real process on the real event loop.

local MODULE = "lookout.shell.process"
local CAP = 64 * 1024 * 1024 -- the output cap AD-8 names
local SETTLE_MS = 150 -- after the first answer: long enough for a second one to arrive
local SLOW_S = 0.3 -- the fake's sleep in the non-blocking case
-- NFR-001: run returns to the editor within this (scaled for a loaded host, capped below the sleep:
-- support/budget.lua)
local budget = require("support.budget")
local RETURN_MS = budget.nfr001(SLOW_S * 1000).return_ms
-- KILL_GRACE_MS in shell/process: how long a run gets after SIGTERM before SIGKILL
local KILL_GRACE_MS = 200

local FAKE = [[#!/usr/bin/env bash
mode=$1
shift
case "$mode" in
  self) printf '%s' "$0" ;;
  args) printf '%s\n' "$@" ;;
  env) for k in GIT_TERMINAL_PROMPT GIT_OPTIONAL_LOCKS GH_PROMPT_DISABLED GH_PAGER NO_COLOR LANGUAGE; do printf '%s=%s\n' "$k" "${!k-unset}"; done ;;
  stdin) cat ;;
  pwd) pwd -P ;;
  exit) printf 'out'; printf 'err' >&2; exit "$1" ;;
  sleep) exec sleep "$1" ;;
  orphan) trap '' TERM PIPE; (while echo tick 2>/dev/null; do sleep 0.02; done; touch "$1") & while :; do sleep 0.05; done ;;
  stubborn) trap '' TERM; while :; do sleep 0.05; done ;;
  bytes) exec head -c "$1" /dev/zero ;;
  split) head -c "$1" /dev/zero; exec head -c "$2" /dev/zero >&2 ;;
  flood) exec cat /dev/zero ;;
  *) echo "fake: unknown mode $mode" >&2; exit 64 ;;
esac
]]

---A fresh directory; returns its resolved absolute path.
---@return string
local function tmpdir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  return assert(vim.uv.fs_realpath(dir))
end

---A directory holding the fake as both `git` and `gh`.
---@return string
local function fake_bin()
  local dir = tmpdir()
  for _, name in ipairs({ "git", "gh" }) do
    local path = dir .. "/" .. name
    local fd = assert(io.open(path, "wb"))
    fd:write(FAKE)
    fd:close()
    assert(vim.uv.fs_chmod(path, 493)) -- 0755
  end
  return dir
end

local BIN = fake_bin()
local EMPTY = tmpdir()
local CWD = tmpdir()
local SYSTEM_PATH = vim.env.PATH
local ENV_KEYS = { "PATH", "GIT_TERMINAL_PROMPT", "GIT_OPTIONAL_LOCKS", "GH_PROMPT_DISABLED", "GH_PAGER", "NO_COLOR", "LANGUAGE" }

---Runs `fn` with a freshly loaded module (nothing resolved yet: a Neovim restart as far as it can
---tell) and the fakes first on PATH; the environment is restored afterwards, whatever `fn` did.
---@param fn fun(process: table)
local function with_process(fn)
  local saved = {}
  for _, k in ipairs(ENV_KEYS) do
    saved[k] = vim.env[k]
  end
  vim.env.PATH = BIN .. ":" .. SYSTEM_PATH
  package.loaded[MODULE] = nil
  local ok, e = xpcall(fn, debug.traceback, require(MODULE))
  for _, k in ipairs(ENV_KEYS) do
    vim.env[k] = saved[k]
  end
  if not ok then
    error(e, 0)
  end
end

---@param exe "git"|"gh"
---@param argv string[]
---@param over table?
local function spec(exe, argv, over)
  return vim.tbl_extend("force", { exe = exe, argv = argv, cwd = CWD, timeout_ms = 5000, op = "test." .. argv[1] }, over or {})
end

---Starts a run and records every answer, when it came and whether it came inside a fast event.
local function start(process, s)
  local o = { answers = {} }
  local t0 = vim.uv.hrtime()
  process.run(s, function(r, ran)
    o.answers[#o.answers + 1] = { result = r, ran = ran, fast = vim.in_fast_event(), ms = (vim.uv.hrtime() - t0) / 1e6 }
  end)
  o.returned_ms = (vim.uv.hrtime() - t0) / 1e6
  o.answered_on_return = #o.answers
  return o
end

---The run's only answer: waits for the first, then long enough for a second.
local function only_answer(o, ms)
  await(function()
    return #o.answers > 0
  end, ms, "the run's answer")
  vim.wait(SETTLE_MS)
  eq(1, #o.answers, "answers (the callback runs once)")
  eq(0, o.answered_on_return, "answers before run returned")
  eq(false, o.answers[1].fast, "the callback ran inside a fast event")
  return o.answers[1]
end

---The answer, inspected only when an assertion fails (an output can be 64 MiB).
local function fail_unless(ok, r)
  if not ok then
    error("answered " .. vim.inspect(r):sub(1, 2000), 3)
  end
end

local function run_ok(process, s, ms)
  local a = only_answer(start(process, s), ms)
  fail_unless(a.result.ok == true, a.result)
  return a.result.value, a
end

local function run_err(process, s, ms)
  local a = only_answer(start(process, s), ms)
  fail_unless(a.result.ok == false, a.result)
  return a.result.error, a
end

---Replaces the module-private `system` (the spawner `run` calls, `spawn` over vim.uv.spawn in production) in this
---module instance only: the seam a test reaches to make a pipe fail, which no fake executable can.
---Raises when `run` has no such seam.
---@param process table
---@param fake fun(system: function): function  given the real spawner, answers the one to use
local function with_system(process, fake)
  for i = 1, math.huge do
    local name, value = debug.getupvalue(process.run, i)
    if name == nil then
      error("process.run has no `system` seam", 2)
    elseif name == "system" then
      debug.setupvalue(process.run, i, fake(value))
      return
    end
  end
end

---The ring log's newest entry.
local function last_entry(process)
  local entries = process.entries()
  return truthy(entries[#entries], "the run was not logged")
end

---Runs `fn` with `t[key]` replaced by `value`; the field is restored afterwards, whatever `fn` did.
---@param t table
---@param key string
---@param value any
---@param fn fun()
local function with_field(t, key, value, fn)
  local saved = t[key]
  t[key] = value
  local ok, e = xpcall(fn, debug.traceback)
  t[key] = saved
  if not ok then
    error(e, 0)
  end
end

describe("process.run", function()
  it("passes argv verbatim, with no shell between", function()
    with_process(function(process)
      local argv = { "args", "$(echo pwned)", "a b", "; rm -rf x", "*", "'q'", '"dq"', "`id`", "-c", "x|y" }
      local out = run_ok(process, spec("git", argv))
      eq(table.concat(vim.list_slice(argv, 2), "\n") .. "\n", out.stdout)
      eq({ code = 0, timed_out = false, stderr = "" }, { code = out.code, timed_out = out.timed_out, stderr = out.stderr })
    end)
  end)

  it("runs each executable by its absolute path, resolved once", function()
    with_process(function(process)
      eq(BIN .. "/gh", run_ok(process, spec("gh", { "self" })).stdout)
      eq(BIN .. "/git", run_ok(process, spec("git", { "self" })).stdout)
      local other = fake_bin()
      vim.env.PATH = other .. ":" .. SYSTEM_PATH
      eq(BIN .. "/gh", run_ok(process, spec("gh", { "self" })).stdout, "gh after PATH changed")
      eq(BIN .. "/git", run_ok(process, spec("git", { "self" })).stdout, "git after PATH changed")
    end)
  end)

  it("answers gh_missing when gh is not on PATH, and resolves it once it is", function()
    with_process(function(process)
      vim.env.PATH = EMPTY
      eq({ kind = "gh_missing" }, run_err(process, spec("gh", { "self" })))
      local e = last_entry(process)
      eq({ op = "test.self", outcome = "failed", error_kind = "gh_missing", timeout_ms = 5000 }, {
        op = e.op,
        outcome = e.outcome,
        error_kind = e.error_kind,
        timeout_ms = e.timeout_ms,
      })
      vim.env.PATH = BIN .. ":" .. SYSTEM_PATH
      eq(BIN .. "/gh", run_ok(process, spec("gh", { "self" })).stdout)
    end)
  end)

  it("answers local_failed naming git when git is not on PATH", function()
    with_process(function(process)
      vim.env.PATH = EMPTY
      local e = run_err(process, spec("git", { "self" }, { op = "facts" }))
      eq({ kind = "local_failed", op = "facts" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("git", 1, true) and e.detail:find("PATH", 1, true), "detail: " .. e.detail)
      eq("local_failed", last_entry(process).error_kind)
    end)
  end)

  it("answers local_failed when the process cannot start", function()
    with_process(function(process)
      local e = run_err(process, spec("git", { "self" }, { cwd = CWD .. "/no/such/dir", op = "show" }))
      eq({ kind = "local_failed", op = "show" }, { kind = e.kind, op = e.op })
      truthy(e.detail ~= "", "the detail says why")
      eq({ "failed", "local_failed" }, { last_entry(process).outcome, last_entry(process).error_kind })
    end)
  end)

  it("tells an err whose process ran, and may have acted, from one whose process never started", function()
    with_process(function(process)
      local function ran(s, ms)
        return only_answer(start(process, s), ms).ran
      end
      eq(true, ran(spec("git", { "exit", "3" })), "an exit")
      eq(true, ran(spec("git", { "flood" }, { timeout_ms = 20000 }), 20000), "output past the cap")
      eq(false, ran(spec("git", { "self" }, { cwd = CWD .. "/no/such/dir" })), "a failed start")
      with_system(process, function(system)
        return function(cmd, opts, on_exit)
          local obj = system(cmd, opts, on_exit)
          vim.schedule(function()
            opts.stdout("EIO: i/o error", nil)
          end)
          return obj
        end
      end)
      eq(true, ran(spec("gh", { "sleep", "5" }), 2000), "an unreadable pipe")
    end)
    with_process(function(process)
      vim.env.PATH = EMPTY
      eq(false, only_answer(start(process, spec("gh", { "self" }))).ran, "gh not on PATH")
    end)
  end)

  it("sets the non-interactive environment over the editor's", function()
    with_process(function(process)
      vim.env.GIT_TERMINAL_PROMPT = "1"
      vim.env.GIT_OPTIONAL_LOCKS = "1"
      vim.env.GH_PROMPT_DISABLED = nil
      vim.env.GH_PAGER = "less"
      vim.env.NO_COLOR = nil
      vim.env.LANGUAGE = "de:fr"
      local want = "GIT_TERMINAL_PROMPT=0\nGIT_OPTIONAL_LOCKS=0\nGH_PROMPT_DISABLED=1\nGH_PAGER=cat\nNO_COLOR=1\nLANGUAGE=C\n"
      eq(want, run_ok(process, spec("gh", { "env" })).stdout, "gh")
      eq(want, run_ok(process, spec("git", { "env" })).stdout, "git")
    end)
  end)

  it("writes stdin whole and closes it", function()
    with_process(function(process)
      local body = '{"query":"q","variables":{"body":"line one\\nline two"}}\nsecond line\0nul and "quotes"\n'
      eq(body, run_ok(process, spec("gh", { "stdin" }, { stdin = body })).stdout)
    end)
  end)

  it("gives a run without stdin an empty one, never the editor's", function()
    with_process(function(process)
      local out, a = run_ok(process, spec("gh", { "stdin" }, { timeout_ms = 2000 }))
      eq({ stdout = "", timed_out = false }, { stdout = out.stdout, timed_out = out.timed_out })
      truthy(a.ms < budget.answer_bound(0, 1000, 2000), ("a run reading stdin took %.1f ms"):format(a.ms))
    end)
  end)

  it("runs in the spec's cwd", function()
    with_process(function(process)
      eq(CWD .. "\n", run_ok(process, spec("git", { "pwd" })).stdout)
    end)
  end)

  it("answers a non-zero exit as ok with its code, logged failed with no error kind", function()
    with_process(function(process)
      local out = run_ok(process, spec("git", { "exit", "3" }, { op = "is_ancestor" }))
      eq({ stdout = "out", stderr = "err", code = 3, timed_out = false }, out)
      local e = last_entry(process)
      eq({ outcome = "failed", error_kind = nil }, { outcome = e.outcome, error_kind = e.error_kind })
      run_ok(process, spec("git", { "exit", "0" }))
      eq("ok", last_entry(process).outcome)
    end)
  end)

  it("logs an exit the spec names as an answer ok, and any other failed; what it answers is the same", function()
    with_process(function(process)
      for _, c in ipairs({ { "1", "ok" }, { "0", "ok" }, { "128", "failed" } }) do
        local out = run_ok(process, spec("git", { "exit", c[1] }, { op = "is_ancestor", answers = { 0, 1 } }))
        eq(tonumber(c[1]), out.code)
        eq(c[2], last_entry(process).outcome, "exit " .. c[1])
      end
    end)
  end)

  it("kills a run past its timeout and answers once with timed_out", function()
    with_process(function(process)
      local out, a = run_ok(process, spec("gh", { "sleep", "5" }, { timeout_ms = 100, op = "open_prs" }), 1500)
      eq({ timed_out = true, code = 143 }, { timed_out = out.timed_out, code = out.code }, "SIGTERM ended it")
      truthy(a.ms >= 100 and a.ms < budget.answer_bound(100, 300, 5000), ("answered after %.1f ms (timeout 100)"):format(a.ms))
      local e = last_entry(process)
      eq({ op = "open_prs", outcome = "timed_out", timeout_ms = 100 }, { op = e.op, outcome = e.outcome, timeout_ms = e.timeout_ms })
      eq(nil, e.error_kind, "the adapter, not process, names a timeout's kind")
      truthy(e.ms >= 100, "logged ms " .. e.ms)
    end)
  end)

  it("escalates to SIGKILL when a timed-out run ignores SIGTERM", function()
    with_process(function(process)
      local out, a = run_ok(process, spec("git", { "stubborn" }, { timeout_ms = 100 }), 2000)
      eq({ timed_out = true, code = 137 }, { timed_out = out.timed_out, code = out.code })
      truthy(a.ms < budget.answer_bound(100 + KILL_GRACE_MS, 400, 2000), ("answered after %.1f ms (timeout 100)"):format(a.ms))
    end)
  end)

  it("closes the pipes of a run answered after the kill grace, though a process it left behind holds them open", function()
    local closed = tmpdir() .. "/closed" -- made by the process left behind, once it can write no more
    with_process(function(process)
      local out = run_ok(process, spec("git", { "orphan", closed }, { timeout_ms = 100 }), 2000)
      eq({ timed_out = true, code = 137 }, { timed_out = out.timed_out, code = out.code })
      await(function()
        return vim.uv.fs_stat(closed) ~= nil
      end, 3000, "the process left behind to find its output closed")
    end)
  end)

  it("answers output of exactly 64 MiB whole", function()
    with_process(function(process)
      local out = run_ok(process, spec("git", { "bytes", tostring(CAP) }, { timeout_ms = 20000 }), 20000)
      eq({ bytes = CAP, code = 0 }, { bytes = #out.stdout, code = out.code })
    end)
  end)

  it("answers every byte a process wrote just before it exited, across many concurrent runs", function()
    -- Neovim 0.10's vim.system closed the pipes as soon as the exit was reported, so output still in
    -- them was lost and a run answered ok with a short stdout (a few in 200 of these, under load).
    with_process(function(process)
      local RUNS, OUT, ERR = 200, 300000, 70000
      local answers = {}
      for i = 1, RUNS do
        process.run(spec("git", { "split", tostring(OUT), tostring(ERR) }, { timeout_ms = 30000 }), function(r)
          answers[i] = r
        end)
      end
      await(function()
        return vim.tbl_count(answers) == RUNS
      end, 60000, "every run's answer")
      local short = {}
      for i = 1, RUNS do
        local r = answers[i]
        if not (r.ok and #r.value.stdout == OUT and #r.value.stderr == ERR and r.value.code == 0) then
          short[#short + 1] = r.ok and ("run %d: %d/%d bytes, code %d"):format(i, #r.value.stdout + #r.value.stderr, OUT + ERR, r.value.code) or ("run %d: %s"):format(i, vim.inspect(r.error))
        end
      end
      eq({}, short)
    end)
  end)

  it("kills a run whose output passes 64 MiB and answers local_failed naming the cap", function()
    with_process(function(process)
      local e = run_err(process, spec("git", { "flood" }, { timeout_ms = 20000, op = "show" }), 20000)
      eq({ kind = "local_failed", op = "show" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("64 MiB", 1, true), "detail: " .. e.detail)
      eq({ "failed", "local_failed" }, { last_entry(process).outcome, last_entry(process).error_kind })
    end)
  end)

  it("counts stdout and stderr together against the cap", function()
    with_process(function(process)
      local half = tostring(CAP / 2)
      local out = run_ok(process, spec("git", { "split", half, half }, { timeout_ms = 20000 }), 20000)
      eq({ stdout = CAP / 2, stderr = CAP / 2, code = 0 }, { stdout = #out.stdout, stderr = #out.stderr, code = out.code })
      local e = run_err(process, spec("git", { "split", half, tostring(CAP / 2 + 1) }, { timeout_ms = 20000, op = "show" }), 20000)
      eq({ kind = "local_failed", op = "show" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("64 MiB", 1, true), "detail: " .. e.detail)
    end)
  end)

  it("stops a run whose output pipe cannot be read and answers local_failed saying so", function()
    with_process(function(process)
      with_system(process, function(system)
        return function(cmd, opts, on_exit)
          local obj = system(cmd, opts, on_exit)
          local t = assert(vim.uv.new_timer())
          t:start(30, 0, function() -- a pipe read error arrives in a luv callback, like this one
            t:close()
            opts.stdout("EIO: i/o error", nil)
          end)
          return obj
        end
      end)
      local e, a = run_err(process, spec("git", { "sleep", "5" }, { op = "blame" }), 2000)
      eq({ kind = "local_failed", op = "blame" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("reading git's output failed", 1, true) and e.detail:find("EIO", 1, true), "detail: " .. e.detail)
      truthy(a.ms < budget.answer_bound(30, 970, 5000), ("answered after %.1f ms: the run was not stopped"):format(a.ms))
      eq({ "failed", "local_failed" }, { last_entry(process).outcome, last_entry(process).error_kind })
    end)
  end)

  ---Runs `stubborn` (it ignores SIGTERM) armed with a 50 ms timeout, and calls `inject(opts)` 120 ms
  ---after the spawn: after the timeout's SIGTERM, inside the 200 ms grace before SIGKILL. libuv runs
  ---due timers in due order, so the injection always lands after the timeout and before the kill.
  local function inject_in_grace(process, inject, op)
    with_system(process, function(system)
      return function(cmd, opts, on_exit)
        local obj = system(cmd, opts, on_exit)
        local t = assert(vim.uv.new_timer())
        t:start(120, 0, function()
          t:close()
          inject(opts)
        end)
        return obj
      end
    end)
    return run_err(process, spec("git", { "stubborn" }, { timeout_ms = 50, op = op }), 2000)
  end

  it("lets the cap win over a timeout: output past 64 MiB during the kill grace answers local_failed", function()
    with_process(function(process)
      local e = inject_in_grace(process, function(opts)
        opts.stdout(nil, string.rep("x", CAP + 1))
      end, "diff")
      eq({ kind = "local_failed", op = "diff" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("64 MiB", 1, true), "detail: " .. e.detail)
      eq({ "failed", "local_failed" }, { last_entry(process).outcome, last_entry(process).error_kind })
    end)
  end)

  it("lets an unreadable pipe win over a timeout: a read error during the kill grace answers local_failed", function()
    with_process(function(process)
      local e = inject_in_grace(process, function(opts)
        opts.stderr("EIO: i/o error", nil)
      end, "blame")
      eq({ kind = "local_failed", op = "blame" }, { kind = e.kind, op = e.op })
      truthy(e.detail:find("reading git's output failed", 1, true), "detail: " .. e.detail)
      eq({ "failed", "local_failed" }, { last_entry(process).outcome, last_entry(process).error_kind })
    end)
  end)

  it("returns before the process exits and answers outside a fast event", function()
    with_process(function(process)
      local o = start(process, spec("gh", { "sleep", tostring(SLOW_S) }))
      truthy(o.returned_ms <= RETURN_MS, ("run took %.1f ms to return"):format(o.returned_ms))
      local a = only_answer(o, 2000)
      truthy(a.ms >= 250, ("answered after %.1f ms: it never waited on the process"):format(a.ms))
      eq(0, a.result.value.code)
    end)
  end)

  it("logs every run with its op, argv summary, ms and armed timeout, never its stdin", function()
    with_process(function(process)
      vim.env.PATH = BIN .. ":" .. SYSTEM_PATH
      local before = os.time()
      run_ok(process, spec("gh", { "stdin", "api", "graphql", "--input", "-" }, { stdin = "SECRET-BODY", timeout_ms = 3000, op = "open_prs" }))
      run_ok(process, spec("git", { "args", "line\nbreak\27[31m", string.rep("x", 1000) }, { timeout_ms = 700, op = "diff" }))
      local entries = process.entries()
      eq(2, #entries)
      local gh, git = entries[1], entries[2]
      eq({ op = "open_prs", timeout_ms = 3000, outcome = "ok" }, { op = gh.op, timeout_ms = gh.timeout_ms, outcome = gh.outcome })
      eq("gh stdin api graphql --input -", gh.argv_summary)
      truthy(gh.at >= before and gh.at <= os.time(), "at " .. gh.at)
      truthy(type(gh.ms) == "number" and gh.ms >= 0, "ms")
      eq({ op = "diff", timeout_ms = 700 }, { op = git.op, timeout_ms = git.timeout_ms })
      truthy(vim.startswith(git.argv_summary, "git args line break[31m "), "summary: " .. git.argv_summary)
      truthy(#git.argv_summary <= 200, "summary bounded: " .. #git.argv_summary .. " bytes")
      truthy(not git.argv_summary:find("[%c]"), "summary holds no control character")
      truthy(not vim.inspect(entries):find("SECRET", 1, true), "stdin reached the log")
    end)
  end)

  it("logs a run before answering it", function()
    with_process(function(process)
      local logged_at_answer
      process.run(spec("git", { "exit", "0" }), function()
        logged_at_answer = #process.entries()
      end)
      await(function()
        return logged_at_answer ~= nil
      end, nil, "the run's answer")
      eq(1, logged_at_answer, "entries when the callback ran")
    end)
  end)

  it("answers a run whose log entry is refused, then raises the refusal (AD-12)", function()
    with_process(function(process)
      local log = require("lookout.core.log")
      local append, schedule = log.append, vim.schedule
      local o ---@type table?
      local raised = {}
      local function refusing(l, entry)
        return append(l, vim.tbl_extend("force", entry, { argv_summary = false })) -- a field log refuses
      end
      local function catching(fn) -- what each scheduled callback raised, and how many answers preceded it
        schedule(function()
          local ok, e = pcall(fn)
          if not ok then
            raised[#raised + 1] = { error = tostring(e), answers = o and #o.answers }
          end
        end)
      end
      with_field(log, "append", refusing, function()
        with_field(vim, "schedule", catching, function()
          o = start(process, spec("git", { "exit", "0" }, { op = "refused" }))
          local a = only_answer(o, 2000)
          fail_unless(a.result.ok == true and a.result.value.code == 0, a.result)
        end)
      end)
      eq(1, #raised, "the refusal was raised once: " .. vim.inspect(raised))
      truthy(raised[1].error:find("argv_summary is malformed", 1, true), "raised: " .. raised[1].error)
      eq(1, raised[1].answers, "answers when the refusal was raised")
      eq(0, #process.entries(), "a refused entry was kept")
    end)
  end)

  it("refuses a spec outside its contract, running nothing", function()
    with_process(function(process)
      local bad = {
        spec("git", { "self" }, { exe = "sh" }),
        spec("git", { "self" }, { exe = 5 }),
        spec("git", { "self", 1 }),
        spec("git", { "self" }, { argv = { first = "self" } }),
        spec("git", { "self" }, { argv = "self" }),
        spec("git", { "self" }, { timeout_ms = 0 }),
        spec("git", { "self" }, { timeout_ms = -100 }),
        spec("git", { "self" }, { timeout_ms = 1.5 }),
        spec("git", { "self" }, { timeout_ms = "100" }),
        spec("git", { "self" }, { op = "" }),
        spec("git", { "self" }, { op = 5 }),
        spec("git", { "self" }, { cwd = 3 }),
        spec("git", { "self" }, { cwd = "" }),
        spec("git", { "self" }, { stdin = 3 }),
        spec("git", { "self" }, { answers = 1 }),
        spec("git", { "self" }, { answers = {} }),
        spec("git", { "self" }, { answers = { "1" } }),
      }
      for i, s in ipairs(bad) do
        local called = false
        local ok = pcall(process.run, s, function()
          called = true
        end)
        eq(false, ok, "spec " .. i .. " was accepted: " .. vim.inspect(s))
        vim.wait(50)
        eq(false, called, "spec " .. i .. " answered")
      end
      eq(0, #process.entries(), "a refused spec is not a run")
    end)
  end)

  it("blames run's caller, not run, for a malformed spec", function()
    with_process(function(process)
      local here = debug.getinfo(1, "S").short_src
      local line
      local ok, e = pcall(function()
        line = debug.getinfo(1, "l").currentline + 1
        process.run(spec("git", { "self" }, { timeout_ms = 0 }), function() end)
      end)
      eq(false, ok, "the spec was accepted")
      local want = ("%s:%d: process.run: timeout_ms is malformed"):format(here, line)
      truthy(vim.startswith(e, want), ("error %q does not start with %q"):format(e, want))
    end)
  end)
end)
