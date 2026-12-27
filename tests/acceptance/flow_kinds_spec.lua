-- CT-2 acceptance: the kind of every flow, read from the shipped source (AS-027, FR-031, FR-032; SC-008).
--
-- The runtime (lua/lookout/async.lua) owns the rules: async.view ends a flow at its first stale answer,
-- async.effect runs to its end, both raise without a handler, and async.answering answers the caller on a
-- defect. These scans hold what no runtime check can see: which constructor a module starts its flows
-- with, a hand check left behind after an await, and where an effect flow's handler comes from.
--
-- What is read, from tokens (tests/architecture/source.lua), so comments and strings never count:
--   async.<member>  through the name `async`, any name bound to require("lookout.async"), or that require
--                   itself; and a call of a local name given one (local await = async.await). async.run
--                   counts wherever it is named, called or not.
--   a token call    live(), current() or token(), alone or as a field (t.live(), t.h.current(),
--                   deps.token()). A token passed on uncalled (async.view(t.live, ...)) is not one.
--   after an await  in the same function body as the async.await or async.all, past its closing bracket, and
--                   where control can come from it: not in another arm of its `if`, nor beyond a block that
--                   returns. A nested function is scanned as a body of its own, even when the flow calls it
--                   synchronously.
--   a handler       async.effect's second argument: a name given a value once, the second value of an
--                   async.answering call. A name assigned anything else, wherever in its scope, is refused.
--                   A helper's parameter is followed to every call of the helper. A missing handler is the
--                   runtime's to raise, not judged here.
--
-- Outside this rule, because no await precedes them in their function: Comments' tab_of, Review's
-- key-dispatch guards, and Placements' take(), which checks as it starts, between callers and before each
-- warning.
--
-- Not seen:
--   a check after a call to a helper that awaits, one at the top of a loop whose await is below it, and one
--   in a nested function the flow calls after its await. Each could only be redundant: the runtime has
--   already ended the flow.
--   a token called through another name, and an await or a helper passed on uncalled (pcall(async.await, ...)).
--
-- Each rule carries fixtures, sources it must accept or refuse, asserted first in every testcase that uses it.

local source = require("architecture.source")
local scan = require("support.source_scan")

local RUNTIME = "lua/lookout/async.lua"
local STATE = "lua/lookout/orchestrator/review_state.lua"

local VIEW_MODULES = {
  "lua/lookout/orchestrator/review.lua",
  "lua/lookout/orchestrator/comments.lua",
  "lua/lookout/orchestrator/history.lua",
  "lua/lookout/orchestrator/overlay.lua",
  "lua/lookout/orchestrator/placements.lua",
}

local EFFECT_MODULES = {
  "lua/lookout/orchestrator/session.lua",
  "lua/lookout/orchestrator/object_store.lua",
  "lua/lookout/orchestrator/hunk_cache.lua",
  "lua/lookout/orchestrator/checkouts.lua",
  "lua/lookout/orchestrator/targets.lua",
  "lua/lookout/orchestrator/reviewed.lua",
  "lua/lookout/shell/git.lua",
  "lua/lookout/shell/gh.lua",
}

local TOKEN_NAMES = { live = true, current = true, token = true }
local HAND_CHECKING_HELPERS = { await_current = true, answer_unless_stale = true }

---The members of async these scans read.
---@alias flow_kinds.Member "run" | "view" | "effect" | "await" | "all" | "answering"

---@type table<string, flow_kinds.Member>
local MEMBERS = { run = "run", view = "view", effect = "effect", await = "await", all = "all", answering = "answering" }

local OPENS = { ["("] = true, ["["] = true, ["{"] = true }
local CLOSES = { [")"] = true, ["]"] = true, ["}"] = true }

-- Tokens ----------------------------------------------------------------------------------------------------

---@param tok arch.Token?
---@param type string
---@param value string?
---@return boolean
local function is(tok, type, value)
  return tok ~= nil and tok.type == type and (value == nil or tok.value == value)
end

---True when tokens[k] is a name read as a variable or keyword: not a field after `.` or a method after `:`.
---@param tokens arch.Token[]
---@param k integer
---@return boolean
local function free(tokens, k)
  return is(tokens[k], "name") and not (is(tokens[k - 1], "op", ".") or is(tokens[k - 1], "op", ":"))
end

---The index of the bracket closing the one at `open`.
---@param tokens arch.Token[]
---@param open integer
---@return integer
local function closing(tokens, open)
  local depth = 0
  for k = open, #tokens do
    local op = tokens[k].type == "op" and tokens[k].value
    if OPENS[op] then
      depth = depth + 1
    elseif CLOSES[op] then
      depth = depth - 1
      if depth == 0 then
        return k
      end
    end
  end
  return #tokens
end

-- Blocks ----------------------------------------------------------------------------------------------------

---A stretch of tokens. An `if` spans its conditions and arms; each arm is a block inside it.
---@class flow_kinds.Block
---@field kind "chunk" | "function" | "if" | "arm" | "do" | "repeat"
---@field first integer
---@field last integer
---@field parent flow_kinds.Block?
---@field body flow_kinds.Block  the function (or chunk) it runs in
---@field returns boolean        it ends in a `return`, so control never leaves it downward

---Each token's innermost block.
---@param tokens arch.Token[]
---@return flow_kinds.Block[]
local function blocks_of(tokens)
  ---@param kind "chunk" | "function" | "if" | "arm" | "do" | "repeat"
  ---@param first integer
  ---@param parent flow_kinds.Block?
  ---@return flow_kinds.Block
  local function block(kind, first, parent)
    local b = { kind = kind, first = first, last = #tokens, parent = parent, returns = false }
    b.body = (kind == "chunk" or kind == "function") and b or parent.body
    return b
  end
  local at, top = {}, block("chunk", 1, nil)
  for k in ipairs(tokens) do
    local word = free(tokens, k) and tokens[k].value or nil
    if top.kind == "arm" and (word == "elseif" or word == "else" or word == "end") then
      top.last = k - 1
      top = top.parent
    end
    if word == "function" or word == "if" or word == "do" or word == "repeat" then
      top = block(word, k, top)
    end
    at[k] = top
    if word == "then" or word == "else" then
      top = block("arm", k + 1, top)
    elseif word == "end" or word == "until" then
      top.last = k
      top = top.parent
    elseif word == "return" then
      top.returns = true
    end
  end
  return at
end

---Whether control can go from token `from` down to token `to` of the same function body.
---@param at flow_kinds.Block[]
---@param from integer
---@param to integer
---@return boolean
local function flows_to(at, from, to)
  if to <= from or at[from].body ~= at[to].body then
    return false
  end
  local block, left = at[from], nil ---@type flow_kinds.Block, flow_kinds.Block?
  while to > block.last do
    if block.returns then
      return false
    end
    block, left = block.parent, block
  end
  return not (left and left.kind == "arm") -- in the same `if`: another arm, or its condition
end

-- Bindings --------------------------------------------------------------------------------------------------

---@class flow_kinds.Span
---@field first integer
---@field last integer

---A name declared (`local`, `for`, a parameter) or assigned.
---@class flow_kinds.Binding
---@field name string
---@field at integer                 its token
---@field place integer              its place among the names bound together
---@field value integer?             the first token of what they are given; nil for a parameter or a bare `local a`
---@field scope flow_kinds.Span?     where the name it declares is visible; nil for an assignment
---@field helper flow_kinds.Block?   the function it is a parameter of

---The first tokens of the variables of the assignment beginning at tokens[k], and its `=`; nil when none
---begins there.
---@param tokens arch.Token[]
---@param k integer
---@return integer[]? variables
---@return integer? equals
local function assignment(tokens, k)
  local variables = {}
  while free(tokens, k) do
    variables[#variables + 1] = k
    while true do -- past the fields, indexes and calls of `t.a[1]:f().b`
      local nxt = tokens[k + 1]
      if (is(nxt, "op", ".") or is(nxt, "op", ":")) and is(tokens[k + 2], "name") then
        k = k + 2
      elseif is(nxt, "op", "[") or is(nxt, "op", "(") then
        k = closing(tokens, k + 1)
      else
        break
      end
    end
    if is(tokens[k + 1], "op", "=") and not is(tokens[k + 2], "op", "=") then
      return variables, k + 1
    elseif not is(tokens[k + 1], "op", ",") then
      return nil
    end
    k = k + 2
  end
end

---Every binding, in source order.
---@param tokens arch.Token[]
---@param at flow_kinds.Block[]
---@return flow_kinds.Binding[]
local function bindings_of(tokens, at)
  local bindings = {} ---@type flow_kinds.Binding[]
  ---@param k integer
  ---@param place integer
  ---@param value integer?
  ---@param scope flow_kinds.Span?
  ---@param helper flow_kinds.Block?
  local function bind(k, place, value, scope, helper)
    bindings[#bindings + 1] = { name = tokens[k].value, at = k, place = place, value = value, scope = scope, helper = helper }
  end

  ---The names `a, b` from tokens[k], and the token after them.
  ---@param k integer
  ---@return integer[] names
  ---@return integer after
  local function names_from(k)
    local names = { k }
    while is(tokens[k + 1], "op", ",") do
      k = k + 2
      names[#names + 1] = k
    end
    return names, k + 1
  end

  local open = {} ---@type integer[]  the brackets open at a token
  local bound_to = 0 -- the last token of a list of names already bound
  for k, tok in ipairs(tokens) do
    local word = free(tokens, k) and tok.value or nil
    if tok.type == "op" and OPENS[tok.value] then
      open[#open + 1] = k
    elseif tok.type == "op" and CLOSES[tok.value] then
      open[#open] = nil
    elseif word == "function" then
      local params = k + 1
      while not is(tokens[params], "op", "(") do
        params = params + 1
      end
      if params == k + 2 then -- `function f(`: a method or field binds no name
        local declared = is(tokens[k - 1], "name", "local")
        bind(k + 1, 1, k, declared and { first = k + 1, last = at[k].parent.last } or nil)
      end
      for p = params + 1, closing(tokens, params) - 1, 2 do
        if is(tokens[p], "name") then
          bind(p, (p - params + 1) / 2, nil, { first = p, last = at[k].last }, at[k])
        end
      end
      bound_to = params
    elseif word == "local" and not is(tokens[k + 1], "name", "function") then
      local names, after = names_from(k + 1)
      for place, name in ipairs(names) do
        bind(name, place, is(tokens[after], "op", "=") and after + 1 or nil, { first = name, last = at[k].last })
      end
      bound_to = after - 1
    elseif word == "for" then
      local names, after = names_from(k + 1)
      local body = after
      while not (free(tokens, body) and tokens[body].value == "do" and at[body].parent == at[k]) do
        body = body + 1
      end
      for place, name in ipairs(names) do
        bind(name, place, after + 1, { first = body, last = at[body].last })
      end
      bound_to = after - 1
    elseif word and k > bound_to and (open[#open] or 0) < at[k].body.first then -- not a field or an argument
      local variables, equals = assignment(tokens, k)
      if variables then
        for place, variable in ipairs(variables) do
          local nxt = tokens[variable + 1]
          if is(nxt, "op", ",") or is(nxt, "op", "=") then -- a name, not `t.a`
            bind(variable, place, equals + 1)
          end
        end
        bound_to = equals
      end
    end
  end
  return bindings
end

---The declaration tokens[k] names; nil for a global.
---@param tokens arch.Token[]
---@param bindings flow_kinds.Binding[]
---@param k integer
---@return flow_kinds.Binding?
local function declaration(tokens, bindings, k)
  local nearest = nil ---@type flow_kinds.Binding?
  for _, b in ipairs(bindings) do
    if b.scope and b.name == tokens[k].value and b.scope.first <= k and k <= b.scope.last then
      nearest = b
    end
  end
  return nearest
end

---The first token of the expression `b` is given; nil when it is given none of its own.
---@param tokens arch.Token[]
---@param at flow_kinds.Block[]
---@param b flow_kinds.Binding
---@return integer?
local function expression_of(tokens, at, b)
  local k, place = b.value, 1
  while k and place < b.place do
    local block = at[b.at]
    while k <= block.last and not (is(tokens[k], "op", ",") and at[k] == block) do
      local tok = tokens[k]
      k = (tok.type == "op" and OPENS[tok.value] and closing(tokens, k) or k) + 1
    end
    k, place = k < block.last and k + 1 or nil, place + 1
  end
  return k
end

-- Modules ---------------------------------------------------------------------------------------------------

---@class flow_kinds.Call
---@field first integer       the first token of what is called: `async` in async.view(...)
---@field at integer          the called name's token
---@field open integer        its opening bracket
---@field bracket "(" | "{"   `{`: f{ a, b }, whose one argument is the table

---@class flow_kinds.Use
---@field at integer               the member's token
---@field call flow_kinds.Call?    nil when it is only named

---@class flow_kinds.Module
---@field rel string
---@field tokens arch.Token[]
---@field at flow_kinds.Block[]
---@field bindings flow_kinds.Binding[]
---@field uses table<flow_kinds.Member, flow_kinds.Use[]>  a use through a local name is listed after the others

---The call of what tokens[first..at] names, or nil.
---@param tokens arch.Token[]
---@param first integer
---@param at integer      the called name's token
---@param last integer?   the last token of what is called, `at` by default
---@return flow_kinds.Call?
local function call_of(tokens, first, at, last)
  local open = (last or at) + 1
  if is(tokens[open], "op", "(") then
    return { first = first, at = at, open = open, bracket = "(" }
  elseif is(tokens[open], "op", "{") then
    return { first = first, at = at, open = open, bracket = "{" }
  end
end

---The index of the last token of `require("lookout.async")` beginning at tokens[k], or nil.
---@param tokens arch.Token[]
---@param k integer
---@return integer?
local function runtime_require(tokens, k)
  if not (free(tokens, k) and tokens[k].value == "require") then
    return nil
  elseif is(tokens[k + 1], "string", "lookout.async") then
    return k + 1
  elseif is(tokens[k + 1], "op", "(") and is(tokens[k + 2], "string", "lookout.async") then
    return k + 3
  end
end

---@param rel string
---@param src string
---@return flow_kinds.Module
local function parse(rel, src)
  local tokens = source.tokenize(src)
  local at = blocks_of(tokens)
  local bindings = bindings_of(tokens, at)

  local runtime_names = { async = true } ---@type table<string, true>
  ---The last token of the runtime named at tokens[k], or nil.
  ---@param k integer
  ---@return integer?
  local function runtime_at(k)
    return runtime_require(tokens, k) or (free(tokens, k) and runtime_names[tokens[k].value] and k or nil)
  end
  local given_at = {} ---@type table<integer, flow_kinds.Binding[]>  by the first token of the expression given
  for _, b in ipairs(bindings) do
    local value = expression_of(tokens, at, b)
    if value then
      given_at[value] = given_at[value] or {}
      table.insert(given_at[value], b)
      local last = runtime_at(value)
      if last and not (is(tokens[last + 1], "op", ".") or is(tokens[last + 1], "op", "[")) then
        runtime_names[b.name] = true
      end
    end
  end

  local uses = {} ---@type table<flow_kinds.Member, flow_kinds.Use[]>
  for _, member in pairs(MEMBERS) do
    uses[member] = {}
  end
  local locals = {} ---@type table<flow_kinds.Binding, flow_kinds.Member>  the declared names given a member
  local local_names = {} ---@type table<string, true>
  for k in ipairs(tokens) do
    local root = runtime_at(k)
    local dotted = root and is(tokens[root + 1], "op", ".") and is(tokens[root + 2], "name")
    local indexed = root and is(tokens[root + 1], "op", "[") and is(tokens[root + 2], "string") and is(tokens[root + 3], "op", "]")
    local member = (dotted or indexed) and MEMBERS[tokens[root + 2].value] or nil
    if root and member then
      local call = call_of(tokens, k, root + 2, indexed and root + 3 or nil)
      table.insert(uses[member], { at = root + 2, call = call })
      for _, b in ipairs(not call and given_at[k] or {}) do
        local declared = declaration(tokens, bindings, b.at)
        if declared then
          locals[declared] = member
          local_names[b.name] = true
        end
      end
    end
  end
  for k in ipairs(tokens) do
    local declared = free(tokens, k) and local_names[tokens[k].value] and declaration(tokens, bindings, k)
    local member = declared and locals[declared]
    local call = member and call_of(tokens, k, k)
    if member and call then
      table.insert(uses[member], { at = k, call = call })
    end
  end
  return { rel = rel, tokens = tokens, at = at, bindings = bindings, uses = uses }
end

---"<file>:<line>: <what>"
---@param m flow_kinds.Module
---@param k integer
---@param what string
---@return string
local function found(m, k, what)
  return ("%s:%d: %s"):format(m.rel, m.tokens[k].line, what)
end

---The calls of async's `member`; a use that only names it is left out.
---@param m flow_kinds.Module
---@param member flow_kinds.Member
---@return flow_kinds.Call[]
local function calls(m, member)
  local called = {} ---@type flow_kinds.Call[]
  for _, use in ipairs(m.uses[member]) do
    called[#called + 1] = use.call
  end
  return called
end

---The tokens of each argument of `call`.
---@param m flow_kinds.Module
---@param call flow_kinds.Call
---@return flow_kinds.Span[]
local function arguments(m, call)
  local open, close = call.open, closing(m.tokens, call.open)
  if call.bracket == "{" then
    return { { first = open, last = close } }
  end
  local args, first, k = {}, open + 1, open + 1
  while k < close do
    local tok = m.tokens[k]
    if tok.type == "op" and OPENS[tok.value] then
      k = closing(m.tokens, k)
    elseif is(tok, "op", ",") and m.at[k] == m.at[open] then -- not a comma inside a function passed here
      args[#args + 1] = { first = first, last = k - 1 }
      first = k + 1
    end
    k = k + 1
  end
  if first < close then
    args[#args + 1] = { first = first, last = close - 1 }
  end
  return args
end

-- Handlers --------------------------------------------------------------------------------------------------

---The name a function is declared with (`function f(`, `function t:f(`, `f = function(`), nil for one
---passed on or returned.
---@param m flow_kinds.Module
---@param body flow_kinds.Block
---@return string?
local function declared_name(m, body)
  local tokens, k = m.tokens, body.first
  if is(tokens[k + 1], "op", "(") then
    return is(tokens[k - 1], "op", "=") and is(tokens[k - 2], "name") and tokens[k - 2].value or nil
  end
  while not is(tokens[k + 1], "op", "(") do
    k = k + 1
  end
  return tokens[k].value
end

---The one binding that gives `declared` its value; nil when there is none, or a second one anywhere in its
---scope (nested blocks and functions too).
---@param m flow_kinds.Module
---@param declared flow_kinds.Binding
---@return flow_kinds.Binding?
local function only_giving(m, declared)
  local giving = (declared.value or declared.helper) and declared or nil
  for _, b in ipairs(m.bindings) do
    if not b.scope and b.name == declared.name and declaration(m.tokens, m.bindings, b.at) == declared then
      if giving then
        return nil
      end
      giving = b
    end
  end
  return giving
end

---Whether the argument `arg` is one name holding the second value of an async.answering call.
---@param m flow_kinds.Module
---@param arg flow_kinds.Span?
---@param followed table<flow_kinds.Block, true>  the helpers whose parameter led here
---@return boolean
local function from_answering(m, arg, followed)
  if not (arg and arg.first == arg.last and is(m.tokens[arg.first], "name")) then
    return false
  end
  local declared = declaration(m.tokens, m.bindings, arg.first)
  local giving = declared and only_giving(m, declared)
  if not giving then
    return false
  end

  local body = giving.helper
  if not body then
    return giving.place == 2 and vim.iter(calls(m, "answering")):any(function(call)
      -- a comma after the call would give the second name another value
      return call.first == giving.value and not is(m.tokens[closing(m.tokens, call.open) + 1], "op", ",")
    end)
  end

  local helper = declared_name(m, body)
  if not helper or followed[body] then
    return false
  end
  followed = vim.tbl_extend("force", followed, { [body] = true })
  local called = false
  for k = 1, #m.tokens do
    local call = is(m.tokens[k], "name", helper) and call_of(m.tokens, k, k)
    local declared_here = k > body.first and k < giving.at
    if call and not declared_here then
      called = true
      if not from_answering(m, arguments(m, call)[giving.place], followed) then
        return false
      end
    end
  end
  return called
end

-- Rules -----------------------------------------------------------------------------------------------------

---Every use of async.run, v1's start: it does not require a handler and binds no token.
---@param m flow_kinds.Module
---@return string[]
local function unkinded_starts(m)
  return vim.tbl_map(function(use)
    return found(m, use.at, "async.run")
  end, m.uses.run)
end

---Every token called after an await, and every use of v1's two helpers: await_current awaits, then checks its
---token; answer_unless_stale drops a stale flow's answer.
---@param m flow_kinds.Module
---@return string[]
local function hand_checks(m)
  local tokens = m.tokens
  local awaits = vim.tbl_map(function(call)
    return closing(tokens, call.open)
  end, vim.list_extend(calls(m, "await"), calls(m, "all")))
  local problems = {}
  for k, tok in ipairs(tokens) do
    if is(tok, "name") and HAND_CHECKING_HELPERS[tok.value] then
      problems[#problems + 1] = found(m, k, tok.value)
    end
    local before = tokens[k - 1]
    local called = is(tok, "name") and TOKEN_NAMES[tok.value] and is(tokens[k + 1], "op", "(")
      and not (is(before, "op", ":") or is(before, "name", "function"))
    local after = 0 -- the nearest await that leads here
    for _, await_end in ipairs(called and awaits or {}) do
      if flows_to(m.at, await_end, k) then
        after = math.max(after, await_end)
      end
    end
    if after > 0 then
      problems[#problems + 1] = found(m, k, ("%s() after the await ending on line %d"):format(tok.value, tokens[after].line))
    end
  end
  return problems
end

---Every async.effect call given a handler that is not the one async.answering returns.
---@param m flow_kinds.Module
---@return string[]
local function unanswering_handlers(m)
  local problems = {}
  for _, call in ipairs(calls(m, "effect")) do
    local handler = arguments(m, call)[2]
    if handler and not from_answering(m, handler, {}) then
      problems[#problems + 1] = found(m, call.at, "async.effect's handler is not the second value of async.answering")
    end
  end
  return problems
end

---Every async.view call whose first argument is not a token: one whose last name is live, current or token,
---passed uncalled (`token` or `deps.token`, not `token()`).
---@param m flow_kinds.Module
---@return string[]
local function tokenless_views(m)
  local problems = {}
  for _, call in ipairs(calls(m, "view")) do
    local token = arguments(m, call)[1]
    local last = token and m.tokens[token.last]
    if not (last and last.type == "name" and TOKEN_NAMES[last.value]) then
      problems[#problems + 1] = found(m, call.at, "async.view is not given the tab's token")
    end
  end
  return problems
end

---Every use of async.run, and every coroutine made by hand.
---@param m flow_kinds.Module
---@return string[]
local function unhandled_starts(m)
  local problems = unkinded_starts(m)
  for _, access in ipairs(source.chains(m.tokens)) do
    if access.chain == "coroutine.create" or access.chain == "coroutine.wrap" then
      problems[#problems + 1] = ("%s:%d: %s"):format(m.rel, access.line, access.chain)
    end
  end
  return problems
end

---`problems`, and one more when the module never calls async's `member`.
---@param problems string[]
---@param m flow_kinds.Module
---@param member flow_kinds.Member
---@return string[]
local function and_uncalled(problems, m, member)
  local uncalled = #calls(m, member) == 0 and { ("%s: no async.%s call"):format(m.rel, member) } or {}
  return vim.list_extend(uncalled, problems)
end

-- Fixtures --------------------------------------------------------------------------------------------------

---@class flow_kinds.Fixture
---@field name string
---@field src string
---@field found string[]  "<line>: <what>" for each problem; empty when the rule accepts it

---@class flow_kinds.Rule
---@field problems fun(m: flow_kinds.Module): string[]
---@field fixtures flow_kinds.Fixture[]

---@type flow_kinds.Rule
local KINDED_STARTS = {
  problems = unkinded_starts,
  fixtures = {
    { name = "the two kinds", found = {}, src = [[
async.view(token, fn, async.surface) -- async.run(fn)
async.effect(fn, on_error)
log("async.run(fn)")
]] },
    { name = "async.run, called, named and under other names", src = [[
async.run(fn)
local start = async.run
local flows = require("lookout.async")
flows.run(fn)
require("lookout.async").run(fn)
async["run"](fn)
]], found = { "1: async.run", "2: async.run", "4: async.run", "5: async.run", "6: async.run" } },
  },
}

---@type flow_kinds.Rule
local HANDLED_STARTS = {
  problems = unhandled_starts,
  fixtures = {
    { name = "no coroutine made", found = {}, src = [[
local co = coroutine.running()
async.view(token, fn, async.surface) -- coroutine.wrap(fn)
]] },
    { name = "coroutines made by hand", src = [[
coroutine.resume(coroutine.create(fn))
coroutine.wrap(fn)()
local wrap = coroutine.wrap
async.run(fn)
]], found = { "4: async.run", "1: coroutine.create", "2: coroutine.wrap", "3: coroutine.wrap" } },
  },
}

---@type flow_kinds.Rule
local NO_HAND_CHECKS = {
  problems = hand_checks,
  fixtures = {
    { name = "a check before the await, a token passed on, a nested function", found = {}, src = [[
local function flow(t)
  if not t.live() then return end
  local r = async.await(start)
  async.view(t.live, fn, async.surface)
  on_key(function() return t.live() end)
end
]] },
    { name = "a check in the other arm, and beyond a block that returns", found = {}, src = [[
local function flow(t)
  if cached then
    async.await(start)
  elseif t.live() then
    use(token())
  end
end
local function other()
  if again then
    return async.await(start)
  end
  return token()
end
]] },
    { name = "a check after an await", src = [[
local function flow(t)
  local r = async.await(function(cb)
    read(cb)
  end)
  if not t.h.current() then return end
  for _, each in ipairs(r) do
    if token() then use(each) end
  end
end
]], found = { "5: current() after the await ending on line 4", "7: token() after the await ending on line 4" } },
    { name = "a check after an await inside an arm or a condition", src = [[
if cached then
  async.all(starts)
end
live()
if async.await(start).ok then
  live()
end
]], found = { "4: live() after the await ending on line 2", "6: live() after the await ending on line 5" } },
    { name = "an await under a local name", src = [[
local await, all = async.await, require("lookout.async").all
local function one()
  await(start)
  return token()
end
local function every()
  all(starts)
  return token()
end
local function other(await)
  await(start)
  return token()
end
]], found = { "4: token() after the await ending on line 3", "8: token() after the await ending on line 7" } },
    { name = "v1's helpers", src = [[
local r = await_current(token, start)
answer_unless_stale(flow, cb)
]], found = { "1: await_current", "2: answer_unless_stale" } },
  },
}

local UNANSWERING = "async.effect's handler is not the second value of async.answering"

---@type flow_kinds.Rule
local ANSWERING_HANDLERS = {
  problems = unanswering_handlers,
  fixtures = {
    { name = "the second value, bound at once or later", found = {}, src = [[
local answer, on_error = async.answering(cb, "op", log)
async.effect(function() answer(read(a, b)) end, on_error)
local reply, handler
reply, handler = async.answering(cb, "op")
start(function()
  async.effect(fn, handler)
end)
]] },
    { name = "a helper's parameter, given the second value at every call", found = {}, src = [[
local function flow(fn, on_error)
  async.effect(fn, on_error)
end
local answer, handler = async.answering(cb, "op")
flow(function() answer(one()) end, handler)
flow(function() answer(two()) end, handler)
]] },
    { name = "another variable of the same name assigned", found = {}, src = [[
local answer, on_error = async.answering(cb, "op")
do
  local on_error
  on_error = async.surface
end
local opts = { on_error = async.surface }
opts.on_error = nil
for _, on_error in ipairs(handlers) do on_error = nil end
if on_error == nil then return end
async.effect(fn, on_error)
]] },
    { name = "a missing handler, the runtime's to raise", found = {}, src = "async.effect(fn)\nasync.effect{ fn, async.surface }" },
    { name = "async.surface, direct and through a name", src = [[
async.effect(fn, async.surface)
local on_error = async.surface
async.effect(fn, on_error)
]], found = { "1: " .. UNANSWERING, "3: " .. UNANSWERING } },
    { name = "async.surface through a helper's parameter, at one of its calls", src = [[
local function flow(fn, on_error)
  async.effect(fn, on_error)
end
local answer, handler = async.answering(cb, "op")
flow(fn, handler)
flow(fn, async.surface)
]], found = { "2: " .. UNANSWERING } },
    { name = "the first value, and a second value that is not the call's", src = [[
local answer, on_error = async.answering(cb, "op")
async.effect(fn, answer)
local reply, handler = async.answering(cb, "op"), async.surface
async.effect(fn, handler)
]], found = { "2: " .. UNANSWERING, "4: " .. UNANSWERING } },
    { name = "assigned again", src = [[
local answer, on_error = async.answering(cb, "op")
on_error = async.surface
async.effect(fn, on_error)
]], found = { "3: " .. UNANSWERING } },
    { name = "assigned again in a nested block, beside a field", src = [[
local answer, on_error = async.answering(cb, "op")
if quiet then
  while busy() do
    opts[1], on_error, opts.b = 1, async.surface, 2
  end
end
async.effect(fn, on_error)
]], found = { "7: " .. UNANSWERING } },
    { name = "assigned again in a nested function, or by a function statement", src = [[
local answer, on_error = async.answering(cb, "op")
call(function() on_error = async.surface end)
async.effect(fn, on_error)
local reply, handler = async.answering(cb, "op")
function handler() end
async.effect(fn, handler)
]], found = { "3: " .. UNANSWERING, "6: " .. UNANSWERING } },
    { name = "a helper's parameter assigned again", src = [[
local function flow(fn, on_error)
  if quiet then on_error = async.surface end
  async.effect(fn, on_error)
end
local answer, handler = async.answering(cb, "op")
flow(fn, handler)
]], found = { "3: " .. UNANSWERING } },
  },
}

local TOKENLESS = "async.view is not given the tab's token"

---@type flow_kinds.Rule
local VIEWS_ON_TOKEN = {
  problems = tokenless_views,
  fixtures = {
    { name = "a token, passed uncalled", found = {}, src = [[
async.view(token, fn, async.surface)
async.view(deps.token, fn, async.surface)
async.view(t.h.current, fn, async.surface)
]] },
    { name = "a token called, a function, a string, a table", src = [[
async.view(token(), fn, async.surface)
async.view(function() return true end, fn, async.surface)
async.view("token", fn, async.surface)
async.view{ token, fn, async.surface }
]], found = { "1: " .. TOKENLESS, "2: " .. TOKENLESS, "3: " .. TOKENLESS, "4: " .. TOKENLESS } },
  },
}

---Raises unless each rule judges its fixtures as stated: a scanner that finds nothing would pass any module.
---@param ... flow_kinds.Rule
local function proven(...)
  for _, rule in ipairs({ ... }) do
    for _, fixture in ipairs(rule.fixtures) do
      local expected = vim.tbl_map(function(problem)
        return "fixture:" .. problem
      end, fixture.found)
      eq(expected, rule.problems(parse("fixture", fixture.src)), "fixture: " .. fixture.name)
    end
  end
end

-- Testcases -------------------------------------------------------------------------------------------------

---The module, once it is there and starts a flow: a scan of nothing would pass.
---@param rel string
---@return flow_kinds.Module
local function flow_module(rel)
  truthy(vim.uv.fs_stat(scan.ROOT .. "/" .. rel), rel .. " does not exist")
  local m = parse(rel, scan.read(rel))
  truthy(#calls(m, "run") + #calls(m, "view") + #calls(m, "effect") > 0, rel .. " starts no flow")
  return m
end

---The same for a module that also awaits.
---@param rel string
---@return flow_kinds.Module
local function awaiting_module(rel)
  local m = flow_module(rel)
  truthy(#calls(m, "await") + #calls(m, "all") > 0, rel .. " awaits nothing")
  return m
end

---@param problems string[]
---@param rule string
local function none(problems, rule)
  truthy(#problems == 0, rule .. "; found:\n  " .. table.concat(problems, "\n  "))
end

describe("flow kinds", function()
  for _, rel in ipairs(VIEW_MODULES) do
    local module = vim.fs.basename(rel)

    it(("AS-027: %s starts every flow through async.view(token, fn, handler)"):format(module), function()
      proven(KINDED_STARTS)
      local m = flow_module(rel)
      none(and_uncalled(KINDED_STARTS.problems(m), m, "view"), "every flow starts through async.view, none through async.run")
    end)

    it(("FR-031: %s checks no lookout.Token after an await"):format(module), function()
      proven(NO_HAND_CHECKS)
      local m = awaiting_module(rel)
      none(NO_HAND_CHECKS.problems(m), "async.view ends a stale flow at its await, so no flow checks its token after one")
    end)
  end

  for _, rel in ipairs(EFFECT_MODULES) do
    it(("FR-032: %s runs its flows as async.effect with the handler async.answering returns"):format(vim.fs.basename(rel)), function()
      proven(KINDED_STARTS, ANSWERING_HANDLERS)
      local m = flow_module(rel)
      local problems = vim.list_extend(KINDED_STARTS.problems(m), ANSWERING_HANDLERS.problems(m))
      none(and_uncalled(problems, m, "effect"), "every flow is an async.effect whose handler answers the caller on a defect")
    end)
  end

  it("FR-032: review_state.lua's save queue is an async.effect flow", function()
    proven(KINDED_STARTS)
    local m = flow_module(STATE)
    none(and_uncalled(KINDED_STARTS.problems(m), m, "effect"), "a save runs to its end whatever happens to the tab")
  end)

  it("FR-031: review_state.lua's fan-out runs as async.view on the tab's token, with no token call after a store answer", function()
    proven(NO_HAND_CHECKS, VIEWS_ON_TOKEN)
    local m = awaiting_module(STATE)
    local problems = vim.list_extend(NO_HAND_CHECKS.problems(m), VIEWS_ON_TOKEN.problems(m))
    none(and_uncalled(problems, m, "view"), "the runtime drops the fan-out of a closed tab")
  end)

  it("AS-027: no file but lua/lookout/async.lua calls async.run or coroutine.create, so no flow starts without a handler", function()
    proven(HANDLED_STARTS)
    ---@param rel string
    ---@return string[]
    local function starts(rel)
      return HANDLED_STARTS.problems(parse(rel, scan.read(rel)))
    end
    local shipped = scan.shipped_lua()
    truthy(vim.list_contains(shipped, RUNTIME), RUNTIME .. " is not among the shipped files")
    truthy(#starts(RUNTIME) > 0, RUNTIME .. " creates no coroutine, so this scan would find none elsewhere")
    local problems = {}
    for _, rel in ipairs(shipped) do
      if rel ~= RUNTIME then
        vim.list_extend(problems, starts(rel))
      end
    end
    none(problems, "only the runtime starts a coroutine")
  end)
end)
