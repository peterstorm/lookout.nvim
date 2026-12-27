-- The bootstrap of a peer Neovim script: what tests/run.lua gives a spec, for a second Neovim started
-- with `nvim --headless -l <script>` and no runner. A peer script runs it first, by path (nothing is on
-- package.path yet):
--
--   dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/peer_boot.lua")
--
-- It puts lookout's lua/ and tests/ on package.path and the repository on the runtimepath, turns
-- filetype detection on, and defines the two runner globals the worlds use when required: fixture(name)
-- (tests/run.lua's) and after_each_check (support.world registers its per-testcase cleanup and refuses
-- to load without one; a peer runs no testcase, the parent's runner owns that cleanup for the world both
-- share, so here the registration is accepted and never run). Answers the repository root.

local ROOT = vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h:h:h"))

package.path = table.concat({ ROOT .. "/lua/?.lua", ROOT .. "/lua/?/init.lua", ROOT .. "/tests/?.lua", package.path }, ";")
vim.opt.rtp:prepend(ROOT)
vim.cmd("filetype on")

---tests/run.lua's fixture(): a JSON fixture under tests/fixtures, decoded.
---@param name string
---@return any
function _G.fixture(name)
  local fd = assert(io.open(ROOT .. "/tests/fixtures/" .. name, "rb"), "no fixture " .. name)
  local text = fd:read("*a")
  fd:close()
  return vim.json.decode(text)
end

function _G.after_each_check()
  return function() end
end

return ROOT
