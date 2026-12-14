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
end)
