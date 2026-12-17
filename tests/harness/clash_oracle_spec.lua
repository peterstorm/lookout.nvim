-- tests/support/clash_oracle.lua on hand-computed tables: the oracle the review_keys specs compare the
-- module with is itself checked here, so a bug both share cannot pass as agreement.
local oracle = require("support.clash_oracle")

---The bindings of one setting, as kind -> lhs.
local function bound(keys, setting)
  local out = {}
  for _, b in ipairs(oracle.bindings(keys)) do
    if b.setting == setting then
      out[b.kind] = b.lhs
    end
  end
  return out
end

describe("support.clash_oracle", function()
  it("reads the spellings Vim takes as one key as that key, and leaves every other lhs as written", function()
    eq("<Space>", oracle.same_key("<space>"))
    eq("<CR>", oracle.same_key("<cr>"))
    eq("<leader>rc", oracle.same_key("<Leader>rc"))
    eq("<C-x>", oracle.same_key("<c-X>"))
    for _, lhs in ipairs({ "<Space>", "<CR>", "<leader>rc", "<C-x>", "c", "]c", "<leader>rS" }) do
      eq(lhs, oracle.same_key(lhs))
    end
  end)

  it("binds AD-17's defaults clash-free: 14 tab-wide actions in three kinds and 11 panel actions", function()
    eq(14, #oracle.TAB_WIDE)
    eq(11, #oracle.PANEL_ONLY)
    eq(14 * 3 + 11, #oracle.bindings({}))
    eq({}, oracle.clashes({}))
    eq({}, oracle.pair_lines({}))
    eq(false, oracle.crowded({}))
  end)

  it("rules a worktree buffer by keys.worktree for an action with a worktree default, and drops a false key", function()
    eq({ panel = "c", object = "c" }, bound({}, "keys.comment"))
    eq({ worktree = "<leader>rc" }, bound({}, "keys.worktree.comment"))
    eq({ panel = "]c", object = "]c", worktree = "]c" }, bound({}, "keys.next_hunk"))
    eq({}, bound({ comment = false }, "keys.comment"))
    eq({ worktree = "<leader>rc" }, bound({ comment = false }, "keys.worktree.comment"))
  end)

  it("leaves two user keys of one scope on one key to config.parse: not reportable", function()
    eq({ ['keys.comment and keys.suggest both map "x" in panel and object buffers'] = false }, oracle.pair_lines({ comment = "x", suggest = "x" }))
  end)

  it("names a default '(default)', puts the earlier action first and quotes its lhs as written", function()
    eq({ ['keys.submit and keys.comment (default) both map "c" in panel buffers'] = true }, oracle.pair_lines({ submit = "c" }))
    eq(
      { ['keys.worktree.comment (default) and keys.worktree.suggest both map "<leader>rc" in worktree buffers'] = true },
      oracle.pair_lines({ worktree = { suggest = "<Leader>rc" } })
    )
  end)

  it("reports two user keys of different scopes on one key, and lists the kinds in buffer-kind order", function()
    eq({ ['keys.next_hunk and keys.worktree.comment both map "x" in worktree buffers'] = true }, oracle.pair_lines({ next_hunk = "x", worktree = { comment = "x" } }))
    eq(
      { ['keys.next_hunk and keys.thread_peek (default) both map "K" in panel, object and worktree buffers'] = true },
      oracle.pair_lines({ next_hunk = "K" })
    )
  end)

  it("counts a clash per kind and calls three bindings on one key in one kind crowded", function()
    eq(3, #oracle.clashes({ next_hunk = "K" }))
    eq(false, oracle.crowded({ submit = "c" }))
    eq(true, oracle.crowded({ submit = "c", refresh = "c" }))
    eq(true, oracle.crowded({ submit = "<cr>", refresh = "<CR>" }), "spellings of one key count as one key")
  end)
end)
