-- The production-path triggers and bounded waits every editor-driving spec uses (AD-9, AD-15): a key
-- press goes through Neovim's input queue, a `:Review` through nvim_cmd, an autocommand through
-- nvim_exec_autocmds, and every wait is bounded by the declared budget (support.budget's WAIT_MS:
-- LOOKOUT_WAIT_MS, 1500 by default). Nothing here calls setup or knows a world; messages() alone reads
-- support.world (required on first use, so a spec that never asks for messages never loads the world).
--
--   local driver = require("support.driver")
--   driver.review("142"); driver.press("<CR>")
--   local win = driver.wait_for("the pane", function() return rw.pane() end, nil, rw.panel_lines)
--   driver.wait_eq("the drafts", { "LGTM" }, function() return cw.drafts(w) end)
--   driver.settle(300); driver.fire("FocusGained"); driver.messages()
--
-- One contract replaces the per-spec copies (round-2 review, SUP rows of s10-s13, s18-s20, s23-s26):
--   press(keys)            every `press(keys)`/`press(lhs)` copy (nvim_replace_termcodes(keys, true,
--                          false, true), mode "mx"). safety_spec's vim.keycode form differs only in
--                          translating <lt>, which no spec presses.
--   review(...)            every `review(...)` copy: nvim_cmd({ cmd = "Review", args = { ... } }).
--   settle(ms?)            every `settle(ms)` copy. The default is 200 ms (the wiring and review-tab
--                          copies); the copies defaulting to 300 (submit, integrations, history, target)
--                          pass 300, and those with no default already pass ms. The poll interval of a
--                          wait that never succeeds changes nothing observable, so the 5 ms copies map too.
--   wait_for(what, pred, ms?, detail?)
--                          every `wait_for` and `wait_until` copy. Answers the predicate's last value
--                          (the copies that answered nothing are callers that ignore it). Argument-order
--                          changes: safety_spec wait_for(pred, what, ms) -> wait_for(what, pred, ms);
--                          adapters_spec wait_until(ms, pred, what) -> wait_for(what, pred, ms);
--                          target_spec and overlay_wiring wait_*(what, pred, detail) ->
--                          wait_for(what, pred, nil, detail). `detail` is called only on a timeout; a
--                          string it answers is shown as is, anything else through vim.inspect
--                          (target_spec's copy printed its string after ":\n", now after "; now: ").
--                          The predicate is polled every 5 ms, the finest of the copies (the latency
--                          specs' choice; the 10 ms copies only polled less often).
--   wait_eq(what, want, get, ms?)
--                          every `wait_eq` copy: waits for get() to deep-equal want; a timeout fails with
--                          eq's message (what, then both values).
--   fire(event, buf?)      init_spec, background_notice and notify_text's `fire`: nvim_exec_autocmds with
--                          modeline = false (init_spec's copy let modelines run; its scratch buffers hold
--                          none, so nothing differs).
--   messages()             every `messages()` copy: the text of each captured vim.notify, as a string
--                          (tostring of each msg: the wiring copies' form, the same strings the others
--                          answered for every message lookout sends).

local budget = require("support.budget")

local M = {}

---The bounded wait of every wait here: LOOKOUT_WAIT_MS, 1500 by default (support.budget).
M.WAIT_MS = budget.WAIT_MS

---How often a wait polls its predicate, in ms.
M.POLL_MS = 5

---Presses `keys` as typed input: termcodes such as <CR> and <Esc> are translated, maps apply, and the
---keys are executed before this returns (mode "mx").
---@param keys string
function M.press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

---Runs `:Review` with `...` as its arguments, as a user typing it.
---@param ... string
function M.review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

---Runs the event loop for `ms` (default 200) without waiting for anything: lets work already queued
---land before a spec checks that nothing (more) happened.
---@param ms integer?
function M.settle(ms)
  vim.wait(ms or 200, function()
    return false
  end, 10)
end

---Fires autocommand `event` (for buffer `buf` when given) with modelines off.
---@param event string
---@param buf integer?
function M.fire(event, buf)
  vim.api.nvim_exec_autocmds(event, buf and { buffer = buf, modeline = false } or { modeline = false })
end

---Waits up to `ms` (default WAIT_MS) for `pred` to answer something other than nil or false, and answers
---that value. On a timeout raises "timed out waiting for <what> after <ms> ms", followed by
---"; now: <detail()>" when `detail` is given, at the caller's level.
---@generic T
---@param what string
---@param pred fun(): T?
---@param ms integer?
---@param detail (fun(): any)?
---@return T
function M.wait_for(what, pred, ms, detail)
  ms = ms or M.WAIT_MS
  local got
  local done = vim.wait(ms, function()
    got = pred()
    return got ~= nil and got ~= false
  end, M.POLL_MS)
  if not done then
    local now = ""
    if detail then
      local d = detail()
      now = "; now: " .. (type(d) == "string" and d or vim.inspect(d))
    end
    error(("timed out waiting for %s after %d ms%s"):format(what, ms, now), 2)
  end
  return got
end

---Waits up to `ms` (default WAIT_MS) for get() to deep-equal `want`; on a timeout fails as eq does
---("<what>: expected <want>\n     got <got>", at the caller's level).
---@param what string
---@param want any
---@param get fun(): any
---@param ms integer?
function M.wait_eq(what, want, get, ms)
  vim.wait(ms or M.WAIT_MS, function()
    return vim.deep_equal(want, get())
  end, M.POLL_MS)
  local got = get()
  if not vim.deep_equal(want, got) then
    error(("%s: expected %s\n     got %s"):format(what, vim.inspect(want), vim.inspect(got)), 2)
  end
end

---The text of every vim.notify captured so far (support.world's stand-in), oldest first.
---@return string[]
function M.messages()
  return vim.tbl_map(function(n)
    return tostring(n.msg)
  end, require("support.world").notifications())
end

return M
