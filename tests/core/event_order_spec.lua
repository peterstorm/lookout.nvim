-- core/event_order: handler order per shared autocmd (AD-1). Pure: it declares the order and returns
-- handlers in it; init.lua calls them.

---A handler that fails the test if anything calls it: `sequence` orders handlers, never runs them.
local function handler(name)
  return setmetatable({ name = name }, {
    __call = function()
      error("event_order called handler " .. name)
    end,
  })
end

local function names(handlers)
  return vim.tbl_map(function(h)
    return h.name
  end, handlers)
end

describe("event_order", function()
  it("declares the triggers in a fixed order", function()
    local event_order = require("lookout.core.event_order")
    eq({ "buf_changed", "focus_gained" }, event_order.triggers())
  end)

  it("buf_changed is the debounced TextChanged and TextChangedI", function()
    local event_order = require("lookout.core.event_order")
    eq({ "TextChanged", "TextChangedI" }, event_order.autocmds("buf_changed"))
  end)

  it("focus_gained is FocusGained", function()
    local event_order = require("lookout.core.event_order")
    eq({ "FocusGained" }, event_order.autocmds("focus_gained"))
  end)

  it("buf_changed runs overlay, then review", function()
    local event_order = require("lookout.core.event_order")
    local got = event_order.sequence("buf_changed", { review = { handler("review") }, overlay = { handler("overlay") } })
    eq({ "overlay", "review" }, names(got))
  end)

  it("focus_gained runs session refresh, then review reload", function()
    local event_order = require("lookout.core.event_order")
    local got = event_order.sequence(
      "focus_gained",
      { review_reload = { handler("reload") }, session_refresh = { handler("refresh") } }
    )
    eq({ "refresh", "reload" }, names(got))
  end)

  it("keeps several handlers of one slot in registration order", function()
    local event_order = require("lookout.core.event_order")
    local got = event_order.sequence("buf_changed", {
      review = { handler("r1"), handler("r2") },
      overlay = { handler("o1"), handler("o2"), handler("o3") },
    })
    eq({ "o1", "o2", "o3", "r1", "r2" }, names(got))
  end)

  it("skips an empty slot and a missing slot", function()
    local event_order = require("lookout.core.event_order")
    eq({ "review" }, names(event_order.sequence("buf_changed", { overlay = {}, review = { handler("review") } })))
    eq({ "refresh" }, names(event_order.sequence("focus_gained", { session_refresh = { handler("refresh") } })))
    eq({}, event_order.sequence("focus_gained", {}))
  end)

  it("refuses a slot the trigger does not declare", function()
    local event_order = require("lookout.core.event_order")
    local ok, e = pcall(event_order.sequence, "buf_changed", { review_reload = { handler("reload") } })
    eq(false, ok)
    truthy(tostring(e):find('no slot "review_reload" on trigger "buf_changed"', 1, true), tostring(e))
  end)

  it("refuses an unknown trigger", function()
    local event_order = require("lookout.core.event_order")
    for _, call in ipairs({
      function()
        return event_order.sequence("BufEnter", {})
      end,
      function()
        return event_order.autocmds("BufEnter")
      end,
    }) do
      local ok, e = pcall(call)
      eq(false, ok)
      truthy(tostring(e):find('unknown trigger "BufEnter"', 1, true), tostring(e))
    end
  end)

  it("hands out copies: changing an answer changes no later answer", function()
    local event_order = require("lookout.core.event_order")
    table.insert(event_order.triggers(), "BufEnter")
    table.insert(event_order.autocmds("buf_changed"), "BufEnter")
    local fill = { overlay = { handler("overlay") } }
    table.insert(event_order.sequence("buf_changed", fill), handler("extra"))
    eq({ "buf_changed", "focus_gained" }, event_order.triggers())
    eq({ "TextChanged", "TextChangedI" }, event_order.autocmds("buf_changed"))
    eq({ "overlay" }, names(event_order.sequence("buf_changed", fill)))
    eq(1, #fill.overlay)
  end)

  it("sequence is the fill concatenated in slot order, for any fill", function()
    local event_order = require("lookout.core.event_order")
    local declared = {
      buf_changed = { "overlay", "review" },
      focus_gained = { "session_refresh", "review_reload" },
    }
    property(function(rand)
      local trigger = rand(2) == 1 and "buf_changed" or "focus_gained"
      local fill = {}
      for _, slot in ipairs(declared[trigger]) do
        local n = rand(0, 3) -- 0: empty list; nil slot sometimes too
        if n > 0 or rand(2) == 1 then
          fill[slot] = {}
          for i = 1, n do
            fill[slot][i] = handler(slot .. i)
          end
        end
      end
      return { trigger = trigger, fill = fill }
    end, function(case)
      local want = {}
      for _, slot in ipairs(declared[case.trigger]) do
        for _, h in ipairs(case.fill[slot] or {}) do
          want[#want + 1] = h.name
        end
      end
      eq(want, names(event_order.sequence(case.trigger, case.fill)))
    end)
  end)
end)
