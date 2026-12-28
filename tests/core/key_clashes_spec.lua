-- core/key_clashes: which lhs are one key as Vim reads them, and which settings map one key in one place. The review
-- tab's own bindings are checked against an oracle in review_keys_clash_spec, config's scopes in config_spec.

local key_clashes = require("lookout.core.key_clashes")

---A binding named `setting`.
local function bind(setting, lhs, place)
  return { setting = setting, lhs = lhs, place = place }
end

describe("key_clashes.sequence", function()
  local function same(a, b)
    return key_clashes.sequence(a) == key_clashes.sequence(b)
  end

  it("reads names and Ctrl letters without case, <A-> as <M->, and modifiers in any order", function()
    for a, b in pairs({
      ["<Esc>"] = "<esc>", ["<C-X>"] = "<c-x>", ["<s-TAB>"] = "<S-Tab>", ["<C-S-k>"] = "<S-C-k>",
      ["<A-j>"] = "<M-j>", ["<Leader>x"] = "<leader>x", ["<cr>"] = "<CR>", ["<LEADER>rS"] = "<leader>rS",
    }) do
      truthy(same(a, b), a .. " is " .. b)
    end
  end)

  it("keeps apart what Vim keeps apart: case outside notation, and a letter under Alt or Shift", function()
    for a, b in pairs({ gx = "gX", ["<M-x>"] = "<M-X>", ["<leader>x"] = "<leader>X", ["<S-a>"] = "<S-A>", ["<C-S-k>"] = "<C-S-K>" }) do
      truthy(not same(a, b), a .. " is not " .. b)
    end
  end)

  it("property: a sequence is its own sequence", function()
    local PARTS = { "<C-X>", "<A-S-j>", "<leader>", "<Tab>", "g", "X", "]", "<lt>", "<s-c-F5>", "<" }
    property(function(rand)
      local lhs = {}
      for i = 1, rand(4) do
        lhs[i] = PARTS[rand(#PARTS)]
      end
      return table.concat(lhs)
    end, function(lhs)
      eq(key_clashes.sequence(lhs), key_clashes.sequence(key_clashes.sequence(lhs)))
    end)
  end)
end)

describe("key_clashes.problems", function()
  it("finds none in no bindings, distinct keys, or one key in different places", function()
    eq({}, key_clashes.problems({}))
    eq({}, key_clashes.problems({ bind("a", "x"), bind("b", "y") }))
    eq({}, key_clashes.problems({ bind("a", "x", "panel"), bind("b", "x", "object") }))
  end)

  it("names two settings on one key, the earlier first and its lhs as written", function()
    eq({ 'b and a both map "<cr>"' }, key_clashes.problems({ bind("b", "<cr>"), bind("a", "<CR>") }))
  end)

  it("names a pair once with every place where it meets", function()
    local places = {}
    local want = { panel = "panel", object = "panel and object", worktree = "panel, object and worktree" }
    for _, place in ipairs({ "panel", "object", "worktree" }) do
      vim.list_extend(places, { bind("a", "x", place), bind("b", "x", place) })
      eq({ ('a and b both map "x" in %s buffers'):format(want[place]) }, key_clashes.problems(places))
    end
  end)

  it("names every pair of three settings on one key", function()
    eq(
      { 'a and b both map "x"', 'a and c both map "x"', 'b and c both map "x"' },
      key_clashes.problems({ bind("a", "x"), bind("b", "x"), bind("c", "x") })
    )
  end)
end)
