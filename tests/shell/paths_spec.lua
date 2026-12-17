-- shell/paths: isabsolutepath(), vim.fs.abspath and vim.fs.relpath (all 0.11+) answered the same on every
-- supported Neovim (NFR-024). The examples hold on every version; where the running Neovim has the
-- built-ins, a property holds shell/paths equal to them over generated paths, so a 0.11+ run pins the
-- mirror to the real thing and a 0.10 run proves the mirror works without it.

local world = require("support.world")

local function paths()
  return require("lookout.shell.paths")
end

local HOME = assert(vim.uv.os_homedir()):gsub("/$", "")
local TILDE = "~"

---Runs `body` with the working directory at `dir`, then restores it, failed or not.
---@param dir string
---@param body fun()
local function in_dir(dir, body)
  local before = assert(vim.uv.cwd())
  vim.api.nvim_set_current_dir(dir)
  local ok, e = xpcall(body, debug.traceback)
  vim.api.nvim_set_current_dir(before)
  if not ok then
    error(e, 0)
  end
end

---A path of segments drawn from names, `.`, `..` and empty ones (doubled slashes), absolute, relative or
---starting with `~`.
---@param rand fun(m?: integer, n?: integer): number
---@return string
local function gen_path(rand)
  local SEGMENTS = { "a", "b", ".git", ".gitx", "src", ".", "..", "", "x y", "é" }
  local parts = {}
  for i = 1, rand(0, 5) do
    parts[i] = SEGMENTS[rand(#SEGMENTS)]
  end
  local body = table.concat(parts, "/")
  local lead = ({ "/", "", TILDE .. "/", TILDE, "./" })[rand(5)]
  return lead .. body .. (rand(4) == 1 and "/" or "")
end

describe("shell/paths", function()
  it("is_absolute: a path starting with / or ~ is absolute, any other is not", function()
    local p = paths()
    for _, abs in ipairs({ "/", "/a/b", TILDE, TILDE .. "/x", TILDE .. "user/x" }) do
      eq(true, p.is_absolute(abs), abs)
    end
    for _, rel in ipairs({ "", "a", "a/b", "./a", "../a", " /a" }) do
      eq(false, p.is_absolute(rel), rel)
    end
  end)

  it("absolute: ~ expands to the home directory, a relative path joins the working directory, the result is normalized", function()
    local p = paths()
    local dir = assert(vim.uv.fs_realpath(world.tmpdir("paths-cwd")))
    in_dir(dir, function()
      eq(dir, p.absolute("."))
      eq(dir, p.absolute(""))
      eq(dir .. "/x/y", p.absolute("x//y"))
      eq(dir .. "/b", p.absolute("a/../b"))
      eq(vim.fs.normalize(dir .. "/.."), p.absolute(".."))
    end)
    eq("/a", p.absolute("/a/"))
    eq("/", p.absolute("/"))
    eq(HOME, p.absolute(TILDE))
    eq(HOME .. "/b", p.absolute(TILDE .. "/a/../b"))
  end)

  it("within: a path is within itself and the directories above it, never within a sibling sharing its prefix", function()
    local p = paths()
    eq(true, p.within("/r/.git", "/r/.git"))
    eq(true, p.within("/r/.git", "/r/.git/objects/pack"))
    eq(true, p.within("/r/.git/", "/r/.git/x"))
    eq(true, p.within("/", "/r"))
    eq(false, p.within("/r/.git", "/r/.gitx"))
    eq(false, p.within("/r/.git", "/r"))
    eq(false, p.within("/r/.git", "/s/.git"))
    local dir = assert(vim.uv.fs_realpath(world.tmpdir("paths-within")))
    in_dir(dir, function()
      eq(true, p.within(".git", ".git/hooks"), "both relative: resolved against the working directory")
      eq(true, p.within(dir, "sub"))
      eq(false, p.within("sub", dir))
    end)
  end)

  it("equals isabsolutepath(), vim.fs.abspath and vim.fs.relpath wherever the running Neovim has them", function()
    local p = paths()
    local has = vim.fn.exists("*isabsolutepath") == 1 and vim.fs.abspath ~= nil and vim.fs.relpath ~= nil
    if not has then
      pending("this Neovim (before 0.11) has no built-ins to compare against; the examples above hold the contract")
    end
    local dir = assert(vim.uv.fs_realpath(world.tmpdir("paths-property")))
    in_dir(dir, function()
      property(300, function(rand)
        return { base = gen_path(rand), target = gen_path(rand) }
      end, function(c)
        eq(vim.fn.isabsolutepath(c.target) == 1, p.is_absolute(c.target), "is_absolute")
        eq(vim.fs.normalize(vim.fs.abspath(c.target)), p.absolute(c.target), "absolute")
        eq(vim.fs.relpath(c.base, c.target) ~= nil, p.within(c.base, c.target), "within")
      end)
    end)
  end)
end)
