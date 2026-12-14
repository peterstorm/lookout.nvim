-- core/review_keys clashes (FR-075): every pair of settings that map one key in a buffer kind is named,
-- each pair once with all the buffer kinds where it meets, however many settings share that key.
-- `conflicts` names the pairs config.parse leaves to it; `resolve` refuses naming every pair.

local function rk()
  return require("lookout.core.review_keys")
end

---The error `fn` raises; fails the testcase when it returns.
local function raises(fn)
  local ok, e = pcall(fn)
  truthy(not ok, "expected an error")
  return tostring(e)
end

-- AD-17's table and the independent clash oracle over it (tests/support/clash_oracle.lua).
local oracle = require("support.clash_oracle")

describe("review_keys clashes: three or more settings on one key", function()
  it("names the default holder against each user key, and two user keys of one scope not at all", function()
    eq({
      'keys.help and keys.comment (default) both map "c" in panel buffers',
      'keys.comment (default) and keys.suggest both map "c" in panel and object buffers',
    }, rk().conflicts(rk().SPECS, { help = "c", suggest = "c" }))
  end)

  it("names a keys.worktree lhs against every keys lhs that binds it in worktree buffers", function()
    eq({
      'keys.prev_hunk (default) and keys.next_file both map "[c" in panel, object and worktree buffers',
      'keys.prev_hunk (default) and keys.worktree.suggest both map "[c" in worktree buffers',
      'keys.next_file and keys.worktree.suggest both map "[c" in worktree buffers',
    }, rk().conflicts(rk().SPECS, { next_file = "[c", worktree = { suggest = "[c" } }))
  end)

  it("names every pair of four settings on one key, in any notation", function()
    eq({
      'keys.refresh and keys.open (default) both map "<cr>" in panel buffers',
      'keys.open (default) and keys.close both map "<CR>" in panel buffers',
      'keys.open (default) and keys.comment both map "<CR>" in panel buffers',
    }, rk().conflicts(rk().SPECS, { refresh = "<cr>", close = "<CR>", comment = "<CR>" }))
  end)

  it("resolve refuses naming every pair, the ones config.parse refuses itself too", function()
    local e = raises(function()
      rk().resolve(rk().SPECS, { help = "c", suggest = "c" })
    end)
    eq(
      'review_keys: keys that config.parse and conflicts refuse: keys.help and keys.comment (default) both map "c" in panel buffers; '
        .. 'keys.help and keys.suggest both map "c" in panel buffers; '
        .. 'keys.comment (default) and keys.suggest both map "c" in panel and object buffers',
      e
    )
  end)
end)

---Raw remap tables from few keys, so three or more settings on one key is common: 0 to 5 actions and,
---half the time, 0 to 3 worktree keys.
local gen_keys = oracle.gen_keys({ pool = oracle.CROWDED_POOL, false_one_in = 6, max_actions = 5, max_worktree = 3 })

---The lines as a set, failing on a line named twice.
local function line_set(lines)
  local out = {}
  for _, line in ipairs(lines) do
    eq(nil, out[line], "named twice: " .. line)
    out[line] = true
  end
  return out
end

describe("review_keys clash properties", function()
  it("property: conflicts names exactly the oracle's pairs config.parse leaves to it, each once with every kind where it meets", function()
    local seen = { crowded = 0, clashing = 0, clean = 0 }
    property(gen_keys, function(keys)
      local want = {}
      for line, reportable in pairs(oracle.pair_lines(keys)) do
        if reportable then
          want[line] = true
        end
      end
      eq(want, line_set(rk().conflicts(rk().SPECS, keys)))
      local tally = oracle.crowded(keys) and next(want) and "crowded" or next(want) and "clashing" or "clean"
      seen[tally] = seen[tally] + 1
    end)
    truthy(seen.crowded > 0 and seen.clashing > 0 and seen.clean > 0, "the property saw crowded, clashing and clean tables: " .. vim.inspect(seen))
  end)

  it("property: resolve refuses naming exactly the oracle's pairs, and resolves when there are none", function()
    local prefix = "review_keys: keys that config.parse and conflicts refuse: "
    property(gen_keys, function(keys)
      local want = vim.tbl_map(function()
        return true
      end, oracle.pair_lines(keys))
      local ok, e = pcall(rk().resolve, rk().SPECS, keys)
      if next(want) == nil then
        truthy(ok, tostring(e))
      else
        truthy(not ok and vim.startswith(e, prefix), tostring(e))
        eq(want, line_set(vim.split(e:sub(#prefix + 1), "; ", { plain = true })))
      end
    end)
  end)
end)
