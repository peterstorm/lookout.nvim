-- tests/support/system.lua: the harness's processes, their output read whole on every Neovim.
local system = require("support.system")

describe("support.system", function()
  it("answers every byte many concurrent processes wrote just before they exited", function()
    local runs = {}
    for i = 1, 40 do
      runs[i] = system.run({ "sh", "-c", "head -c 200000 /dev/zero | tr '\\0' o; head -c 30000 /dev/zero | tr '\\0' e >&2" })
    end
    for i = 1, 40 do
      local r = runs[i]:wait()
      eq({ 0, 200000, 30000 }, { r.code, #r.stdout, #r.stderr }, "run " .. i)
    end
  end)

  it("writes stdin whole and closes it; without stdin the process reads an empty one", function()
    eq("abc\ndef", system.run({ "cat" }, { stdin = "abc\ndef" }):wait().stdout)
    eq({ 0, "" }, (function()
      local r = system.run({ "cat" }):wait(5000)
      return { r.code, r.stdout }
    end)())
  end)

  it("runs in cwd, over the editor's environment or, with clear_env, only the one given", function()
    local dir = vim.fs.normalize(assert(vim.uv.fs_realpath(vim.fn.tempname():match("^(.*)/"))))
    eq(dir .. "\n", system.run({ "pwd" }, { cwd = dir }):wait().stdout)
    local over = system.run({ "sh", "-c", 'printf "%s|%s" "$SUPPORT_SYSTEM_X" "$HOME"' }, { env = { SUPPORT_SYSTEM_X = "x" } }):wait()
    eq("x|" .. vim.env.HOME, over.stdout)
    local only = system.run({ "/bin/sh", "-c", 'printf "%s|%s" "$SUPPORT_SYSTEM_X" "$HOME"' }, { env = { SUPPORT_SYSTEM_X = "y" }, clear_env = true }):wait()
    eq("y|", only.stdout)
  end)

  it("stops a process past its timeout with SIGTERM, and kills one past wait's bound: both end with code 124", function()
    local t0 = vim.uv.hrtime()
    -- the sleep holds no pipe: the answer waits for EOF, which a child still holding stdout would delay
    local termed = system.run({ "sh", "-c", "trap 'echo term; exit 3' TERM; sleep 5 >/dev/null 2>&1 & wait" }, { timeout = 100 }):wait()
    eq({ 124, "term\n" }, { termed.code, termed.stdout }, "the process saw SIGTERM")
    local killed = system.run({ "sleep", "5" }):wait(100)
    eq({ 124, 9 }, { killed.code, killed.signal })
    truthy((vim.uv.hrtime() - t0) / 1e6 < 3000, "neither waited out its sleep")
  end)

  it("answers a process's own exit code and raises when the command cannot start", function()
    eq(7, system.run({ "sh", "-c", "exit 7" }):wait().code)
    local ok, e = pcall(system.run, { "support-system-no-such-command" })
    eq(false, ok)
    truthy(tostring(e):find("support-system-no-such-command could not start", 1, true), tostring(e))
  end)
  it("raises naming the stream when a pipe read fails, instead of answering the partial output", function()
    local patch = require("support.patch")
    -- every uv pipe shares one method table: its read_start, wrapped, turns the first data a pipe
    -- delivers into a read error, as libuv reports ECONNRESET
    local probe = assert(vim.uv.new_pipe(false))
    local methods = debug.getmetatable(probe).__index
    probe:close()
    local real = methods.read_start
    local injected = false
    local ok, e = pcall(patch.with_patched, patch.field(methods, "read_start", function(pipe, cb)
      return real(pipe, function(err, data)
        if data and not injected then
          injected = true
          return cb("ECONNRESET: connection reset by peer", nil)
        end
        return cb(err, data)
      end)
    end), function()
      return system.run({ "sh", "-c", "printf partial" }):wait(5000)
    end)
    eq(true, injected, "the read error was delivered")
    eq(false, ok, "wait raised")
    truthy(tostring(e):find("support.system: sh: stdout read failed: ECONNRESET", 1, true), tostring(e))
    eq("partial", system.run({ "sh", "-c", "printf partial" }):wait().stdout, "read_start is restored")
  end)

  it("answers a process that exits without reading the stdin it was given", function()
    local r = system.run({ "sh", "-c", "exit 0" }, { stdin = string.rep("x", 1024 * 1024) }):wait(5000)
    eq(0, r.code)
  end)

  it("takes a stdin write refused because the process is gone for no failure, and raises on any other", function()
    local patch = require("support.patch")
    local probe = assert(vim.uv.new_pipe(false))
    local methods = debug.getmetatable(probe).__index
    probe:close()
    local real = methods.write
    ---What `wait` answers or raises when the write of stdin is reported to have failed with `e`.
    local function refused(e)
      return pcall(patch.with_patched, patch.field(methods, "write", function(pipe, data, cb)
        return real(pipe, data, function()
          cb(e)
        end)
      end), function()
        return system.run({ "sh", "-c", "printf whole; exit 3" }):wait(5000)
      end)
    end
    for _, gone in ipairs({ "EPIPE", "ENOTCONN" }) do -- Linux's name for it, and one macOS gives too
      local ok, r = refused(gone)
      eq(true, ok, gone .. ": " .. tostring(r))
      eq({ 3, "whole" }, { r.code, r.stdout }, gone)
    end
    local ok, e = refused("EIO")
    eq(false, ok, "wait raised")
    truthy(tostring(e):find("support.system: sh: stdin write failed: EIO", 1, true), tostring(e))
  end)
end)
