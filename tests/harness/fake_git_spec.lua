-- tests/support/fake_git.lua: git answering as a stand-in script says, through the shim's LOOKOUT_REAL_GIT.
local fake_git = require("support.fake_git")
local world = require("support.world")

local VAR = "LOOKOUT_TEST_FAKE_GIT_VAR"

---Runs git through the shim first on PATH, as lookout does: { code, stdout, stderr }.
local function git(args, stdin)
  local r = vim.system(vim.list_extend({ "git" }, args), { stdin = stdin, text = true }):wait(world.WAIT_MS)
  return { code = r.code, stdout = r.stdout, stderr = r.stderr }
end

describe("support.fake_git.with_env", function()
  it("sets each variable for the body, unsets one given false, and restores all after", function()
    vim.env[VAR] = "before"
    vim.env[VAR .. "_UNSET"] = nil
    vim.env[VAR .. "_GONE"] = "present"
    local seen = fake_git.with_env({ [VAR] = "during", [VAR .. "_UNSET"] = "new", [VAR .. "_GONE"] = false }, function()
      return { vim.env[VAR], vim.env[VAR .. "_UNSET"], vim.env[VAR .. "_GONE"] }
    end)
    eq({ "during", "new" }, seen)
    eq("before", vim.env[VAR])
    eq(nil, vim.env[VAR .. "_UNSET"])
    eq("present", vim.env[VAR .. "_GONE"])
    vim.env[VAR], vim.env[VAR .. "_GONE"] = nil, nil
  end)

  it("restores the environment when the body fails, then re-raises its error unchanged", function()
    vim.env[VAR] = "before"
    local boom = { "the body's error" }
    local ok, e = pcall(fake_git.with_env, { [VAR] = "during" }, function()
      error(boom)
    end)
    truthy(not ok and e == boom, vim.inspect(e))
    eq("before", vim.env[VAR])
    vim.env[VAR] = nil
  end)
end)

describe("support.fake_git stand-in git", function()
  it("with_git_answering: every git command drains its stdin and answers stdout byte for byte, exit 0", function()
    local real = vim.env.LOOKOUT_REAL_GIT
    fake_git.with_git_answering("line one\nline two", function()
      eq({ code = 0, stdout = "line one\nline two", stderr = "" }, git({ "rev-parse", "HEAD" }, "some input\n"))
      eq({ code = 0, stdout = "line one\nline two", stderr = "" }, git({ "-C", "/", "status" }))
    end)
    eq(real, vim.env.LOOKOUT_REAL_GIT, "the real git is back")
    eq(0, git({ "--version" }).code)
    truthy(git({ "--version" }).stdout:find("^git version"), "the real git answers again")
  end)

  it("with_git_running: every git command runs the script, its exit and stderr included", function()
    fake_git.with_git_running("echo 'fatal: broken' >&2\nexit 3", function()
      eq({ code = 3, stdout = "", stderr = "fatal: broken\n" }, git({ "fetch" }))
    end)
  end)

  it("restores the real git when the body fails, then re-raises its error", function()
    local real = vim.env.LOOKOUT_REAL_GIT
    local ok, e = pcall(fake_git.with_git_answering, "x", function()
      error("inside", 0)
    end)
    truthy(not ok)
    eq("inside", e)
    eq(real, vim.env.LOOKOUT_REAL_GIT)
  end)

  it("answers what the body answers, and each stand-in is a fresh script", function()
    local a = fake_git.with_git_answering("a", function()
      return vim.env.LOOKOUT_REAL_GIT
    end)
    local b = fake_git.with_git_answering("b", function()
      return vim.env.LOOKOUT_REAL_GIT
    end)
    truthy(a ~= b, "two stand-ins")
    eq(1, vim.fn.executable(a))
  end)
end)
