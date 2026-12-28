-- tests/support/flock.lua: the kernel lock a spec holds as another Neovim would.
local flock = require("support.flock")
local files = require("support.files")

describe("support.flock", function()
  it("holds the lock until it is let go, by a descriptor of its own, making the file and its directory", function()
    local path = files.tmpdir() .. "/reviews/a.lock"
    local held = { flock.hold(path) }
    eq(1, #held, "the release alone")
    eq(nil, (flock.try(path)))
    held[1]()
    local release = assert(flock.try(path))
    held[1]() -- again: it lets go of nothing it does not hold
    eq(nil, (flock.try(path)))
    release()
    eq("", files.read(path))
  end)
end)
