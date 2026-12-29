-- wiring/shared: the id and global-key helpers the wiring modules share. random_id's shape is the one
-- wiring/review's revision ids and wiring/comments' draft and note ids take; global_keys maps and later
-- unmaps exactly the keys whose desc carries its prefix.

local shared = require("lookout.wiring.shared")

---The normal-mode global maps whose desc starts with `prefix`, by lhs.
local function maps_with(prefix)
  local out = {}
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    if type(m.desc) == "string" and vim.startswith(m.desc, prefix) then
      out[m.lhs] = m.desc
    end
  end
  return out
end

describe("wiring/shared.random_id", function()
  it("is 96 random bits as 24 lowercase hex characters, fresh at each call", function()
    local seen = {}
    for _ = 1, 50 do
      local id = shared.random_id()
      truthy(id:match("^[0-9a-f]+$") and #id == 24, id)
      eq(nil, seen[id], "a repeated id")
      seen[id] = true
    end
  end)
end)

describe("wiring/shared.global_keys", function()
  it("maps a key with the prefixed desc, and maps none for a key set to false", function()
    local keys = shared.global_keys("lookout: shared-spec-a ")
    keys.map("<F21>", function() end, "first")
    keys.map(false, function() end, "never")
    eq({ ["<F21>"] = "lookout: shared-spec-a first" }, maps_with("lookout: shared-spec-a "))
    keys.unmap_earlier()
  end)

  it("unmap_earlier deletes every key of its prefix and leaves other prefixes' and the user's alone", function()
    local a, b = shared.global_keys("lookout: shared-spec-a "), shared.global_keys("lookout: shared-spec-b ")
    a.map("<F21>", function() end, "one")
    a.map("<F22>", function() end, "two")
    b.map("<F23>", function() end, "three")
    vim.keymap.set("n", "<F24>", function() end, { desc = "the user's" })
    a.unmap_earlier()
    eq({}, maps_with("lookout: shared-spec-a "))
    eq({ ["<F23>"] = "lookout: shared-spec-b three" }, maps_with("lookout: shared-spec-b "))
    eq("the user's", vim.fn.maparg("<F24>", "n", false, true).desc)
    b.unmap_earlier()
    vim.keymap.del("n", "<F24>")
  end)
end)

describe("wiring/shared.line_log", function()
  it("is a plain function handing each line to the LogPort", function()
    local lines = {}
    local log = shared.line_log(setmetatable({}, {
      __call = function(_, line)
        lines[#lines + 1] = line
      end,
    }))
    eq("function", type(log))
    log("one")
    log("two")
    eq({ "one", "two" }, lines)
  end)
end)
