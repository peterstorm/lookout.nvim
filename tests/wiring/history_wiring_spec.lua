-- wiring/history (AD-1): what the history wiring adds over orchestrator/history, through the real `setup`
-- in the CT-5 review world (tests/acceptance/support/review_world.lua: main, PR #142 open in the origin;
-- its stand-in answers every commit with no PR). CT-9 decides blame, catch-up and done themselves; these
-- cases decide the wiring's own choices: the blame key as a global map (config.keys.blame_pr, remapped,
-- disabled, unmapped by a second setup), the blame answer in the peek float and its `o` opening the
-- PR's review, a failed blame said at ERROR, a blame dropped when its buffer is left before it answers,
-- the same key in vim-fugitive's blame buffers (a stand-in buffer of filetype fugitiveblame: the line's
-- commit or PR, an uncommitted line, a commit the repository lacks, a blame of another repository or of
-- one fugitive cannot name, a blame buffer left before the repository is chosen, the key remapped and
-- disabled),
-- `:Review done` and `D` acting on the current tab's catch-up and saying what they did in one line
-- (moved, moved meanwhile by another writer, failed), and a first catch-up with no merge to start from.
-- Last, the review world's own reads these cases and tests/acceptance lean on: focus_panel and
-- focus_file waiting for a panel line drawn late, and float_with reading a float's title.
--
-- Triggers are Neovim's own dispatchers (nvim_cmd, nvim_feedkeys "mx", nvim_exec_autocmds); the loop
-- runs through vim.wait. vim.notify is support.world's stand-in. Each case ends by closing every review
-- tab it left open while lookout is still loaded.

local world = require("support.world")
local rw = require("acceptance.support.review_world")

local WAIT = world.WAIT_MS
local DESC = "lookout: history "

-- Triggers ------------------------------------------------------------------------------------------------

local function review(...)
  vim.api.nvim_cmd({ cmd = "Review", args = { ... } }, {})
end

local function press(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

local function wait_for(what, pred, ms, detail)
  local got
  local ok = vim.wait(ms or WAIT, function()
    got = pred()
    return got ~= nil and got ~= false
  end, 10)
  if not ok then
    error(("timed out waiting for %s%s"):format(what, detail and ("; now: " .. vim.inspect(detail())) or ""), 2)
  end
  return got
end

local function settle(ms)
  vim.wait(ms or 200, function()
    return false
  end, 10)
end

local function messages()
  return vim.tbl_map(function(n)
    return tostring(n.msg)
  end, world.notifications())
end

local function has(s, needle)
  return s:find(needle, 1, true) ~= nil
end

-- The world ----------------------------------------------------------------------------------------------------

---@param setup table?   setup options over the world's
---@return review_world.World
local function start(setup)
  local w = rw.new()
  w:serve()
  w:enter()
  require("lookout").setup(w:setup_opts(setup))
  return w
end

---The global normal-mode map of `lhs` this module made, or nil.
local function history_map(lhs)
  local m = vim.fn.maparg(lhs, "n", false, true)
  if type(m) == "table" and m.buffer == 0 and type(m.desc) == "string" and vim.startswith(m.desc, DESC) then
    return m
  end
  return nil
end

---A float's title and lines as one text.
local function float_text(f)
  local title = vim.api.nvim_win_get_config(f.win).title
  if type(title) == "table" then
    title = table.concat(vim.tbl_map(function(chunk)
      return chunk[1]
    end, title))
  end
  return (title or "") .. "\n" .. table.concat(f.lines, "\n")
end

---The lookout float whose title or lines hold `needle`, or nil.
local function float_with(needle)
  for _, f in ipairs(rw.floats()) do
    if f.safe and has(float_text(f), needle) then
      return f
    end
  end
  return nil
end

local function last_look(w, branch)
  return vim.trim(w.repo:query({ "rev-parse", "--verify", "-q", "refs/lookout/last-look/" .. branch }, { allow_failure = true }))
end

---`:Review since <initial>` (main's first commit), then its catch-up panel.
local function catch_up(w)
  review("since", w.initial)
  wait_for("the catch-up panel", function()
    return rw.panel() ~= nil and rw.find(rw.panel_lines(), "^main · ") ~= nil
  end, WAIT * 2)
  return vim.api.nvim_get_current_tabpage()
end

local function close_reviews()
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    if vim.t[tab].lookout_panel ~= nil then
      vim.api.nvim_set_current_tabpage(tab)
      pcall(review, "close")
    end
  end
  settle(100)
end

local function case(name, fn)
  it(name, function()
    local ok, err = xpcall(fn, debug.traceback)
    close_reviews()
    if not ok then
      error(err, 0)
    end
  end)
end

-- The blame key -------------------------------------------------------------------------------------------------

describe("history wiring: the blame key", function()
  case("AS-053: <leader>rb is a global normal-mode map; keys.blame_pr remaps it, false leaves it unmapped, and another setup unmaps the earlier one", function()
    local w = start()
    truthy(history_map("<leader>rb"), "<leader>rb mapped")
    require("lookout").setup(w:setup_opts({ keys = { blame_pr = "<leader>gb" } }))
    eq(nil, history_map("<leader>rb"), "the earlier setup's map is gone")
    truthy(history_map("<leader>gb"), "the remapped key")
    require("lookout").setup(w:setup_opts({ keys = { blame_pr = false } }))
    eq(nil, history_map("<leader>gb"), "unmapped again")
    eq(nil, history_map("<leader>rb"), "and the default is not mapped")
  end)

  case("AS-054: <leader>rb on a line of a commit no PR merged shows that commit in the peek float", function()
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb")
    local f = wait_for("the blame float", function()
      return float_with(rw.short(w.repo:rev("main")))
    end, WAIT * 2, rw.floats)
    truthy(has(float_text(f), "base"), "the commit's subject:\n" .. float_text(f))
    eq({}, messages())
  end)

  case("AS-054: <leader>rb on an unsaved edit says no commit holds the line yet", function()
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_buf_set_lines(0, 2, 3, false, { "local u3 = 'mine'" })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb")
    wait_for("the uncommitted answer", function()
      return float_with("No commit holds this line yet")
    end, WAIT * 2, rw.floats)
    vim.bo.modified = false
  end)

  case("AS-055: a blame whose buffer is left before it answers is dropped: no float opens", function()
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb")
    vim.cmd.enew() -- BufLeave before the blame's first git call answered
    settle(WAIT)
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
    eq({}, messages())
  end)

  case("AS-053: <leader>rb on a line of a commit merged through #142 shows #142 in the peek float, and o opens a review of #142", function()
    local merged_142 = {
      number = rw.PR,
      title = "Refactor auth",
      url = rw.URL .. "/pull/" .. rw.PR,
      state = "MERGED",
      merged = true,
      mergedAt = "2025-12-11T02:00:00Z",
      baseRefName = "main",
      author = { login = "alice" },
    }
    local w = rw.new()
    w:serve({
      responses = {
        [rw.OPS.commit_prs] = {
          {
            stdout = { data = { repository = { object = { __typename = "Commit", associatedPullRequests = { nodes = { merged_142 } } } } } },
            repeats = true,
          },
        },
      },
    })
    w:enter()
    require("lookout").setup(w:setup_opts())
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb")
    local f = wait_for("the blame float", function()
      return float_with("#142")
    end, WAIT * 2, rw.floats)
    truthy(has(float_text(f), "Refactor auth"), "the PR's title:\n" .. float_text(f))
    eq(f.win, vim.api.nvim_get_current_win(), "the float holds the cursor")
    press("o")
    wait_for("the review of #142", function()
      return rw.panel() ~= nil and rw.panel_lines()[1] == "#142 Refactor auth"
    end, WAIT * 2)
    eq(nil, float_with("#142"), "o closed the float")
    eq({}, messages())
  end)

  case("AS-053: <leader>rb whose git fails says why in one line at ERROR and opens nothing", function()
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    press("<leader>rb") -- the repository is chosen and the Session's History built while git works
    wait_for("the first blame float", function()
      return float_with(rw.short(w.repo:rev("main")))
    end, WAIT * 2, rw.floats)
    press("q")
    settle(100)
    local real = vim.env.LOOKOUT_REAL_GIT
    vim.env.LOOKOUT_REAL_GIT = vim.fn.exepath("false") -- every git call from here exits 1, printing nothing
    local ok, err = pcall(function()
      press("<leader>rb")
      wait_for("a message", function()
        return #messages() > 0
      end, WAIT * 2)
    end)
    vim.env.LOOKOUT_REAL_GIT = real
    assert(ok, err)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(vim.startswith(messages()[1], "lookout: "), messages()[1])
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
  end)

  case("AS-053: <leader>rb outside any repository says why in one line and opens nothing", function()
    vim.fn.chdir(world.tmpdir("history-wiring-plain"))
    require("lookout").setup({})
    press("<leader>rb")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(messages()[1]:lower():find("git", 1, true), messages()[1])
    eq({}, rw.floats())
  end)

  case("AS-053: <leader>rb on a buffer shell/buffers cannot snapshot says why in one line at ERROR and opens nothing", function()
    local w = start()
    vim.cmd.edit(vim.fn.fnameescape(w:path("src/user.lua")))
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local bufnr = vim.api.nvim_get_current_buf()
    -- shell/buffers answers no snapshot of a wiped or unloaded buffer; the stand-in answers none of this
    -- one, so the blame key meets that answer on the buffer still current.
    local buffers = require("lookout.shell.buffers")
    local snapshot = buffers.snapshot
    buffers.snapshot = function(root, b)
      if b == bufnr then
        return nil
      end
      return snapshot(root, b)
    end
    local ok, err = pcall(function()
      press("<leader>rb")
      wait_for("a message", function()
        return #messages() > 0
      end, WAIT * 2)
      settle(200)
    end)
    buffers.snapshot = snapshot
    assert(ok, err)
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(vim.startswith(messages()[1], "lookout: "), messages()[1])
    truthy(has(messages()[1], ("buffer %d"):format(bufnr)), "names the buffer: " .. messages()[1])
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
  end)
end)

-- The blame key in fugitive's blame buffers ------------------------------------------------------------------

---A buffer standing in for fugitive's `:Git blame` buffer (filetype fugitiveblame) holding `lines`, made
---current: setting its filetype runs the FileType autocmd that maps the key in fugitive's own.
local function blame_buffer(lines)
  vim.cmd.enew()
  vim.bo.buftype = "nofile"
  vim.api.nvim_buf_set_lines(0, 0, -1, false, lines)
  vim.bo.filetype = "fugitiveblame"
  return vim.api.nvim_get_current_buf()
end

---A fugitiveblame line as fugitive writes it: the abbreviated commit, then the author, date and line.
local function blame_line(abbrev)
  return abbrev .. " (Alice 2025-12-11 12:00:00 +0000 3) local u3 = 3"
end

---Runs `fn` with fugitive's FugitiveGitDir standing in, answering `git_dir`: the repository fugitive
---blamed in. Without it fugitive cannot say, as when fugitive is not loaded.
---@param git_dir string
---@param fn fun()
local function fugitive_blamed_in(git_dir, fn)
  vim.cmd(("function! FugitiveGitDir(...)\n  return %s\nendfunction"):format(vim.fn.string(git_dir)))
  local ok, err = pcall(fn)
  vim.cmd("delfunction FugitiveGitDir")
  assert(ok, err)
end

---The buffer-local normal-mode map of `lhs` in the current buffer whose desc starts "lookout", or nil.
local function blame_buffer_map(lhs)
  local m = vim.fn.maparg(lhs, "n", false, true)
  if type(m) == "table" and m.buffer == 1 and type(m.desc) == "string" and vim.startswith(m.desc, "lookout") then
    return m
  end
  return nil
end

describe("history wiring: the blame key in fugitive's blame buffers", function()
  case("AS-075: <leader>rb is mapped in a fugitive blame buffer and shows the line's commit in the peek float", function()
    local w = start()
    fugitive_blamed_in(w.git_dir, function()
      blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
      truthy(blame_buffer_map("<leader>rb"), "lookout's key in the blame buffer")
      press("<leader>rb")
      local f = wait_for("the blame float", function()
        return float_with(rw.short(w.repo:rev("main")))
      end, WAIT * 2, rw.floats)
      truthy(has(float_text(f), "base"), "the commit's subject:\n" .. float_text(f))
    end)
    eq({}, messages())
  end)

  case("AS-075: <leader>rb on a fugitive blame line of a commit merged through #142 shows #142 in the peek float", function()
    local w = rw.new()
    w:serve({
      responses = {
        [rw.OPS.commit_prs] = {
          {
            stdout = {
              data = {
                repository = {
                  object = {
                    __typename = "Commit",
                    associatedPullRequests = {
                      nodes = {
                        {
                          number = rw.PR,
                          title = "Refactor auth",
                          url = rw.URL .. "/pull/" .. rw.PR,
                          state = "MERGED",
                          merged = true,
                          mergedAt = "2025-12-11T02:00:00Z",
                          baseRefName = "main",
                          author = { login = "alice" },
                        },
                      },
                    },
                  },
                },
              },
            },
            repeats = true,
          },
        },
      },
    })
    w:enter()
    require("lookout").setup(w:setup_opts())
    fugitive_blamed_in(w.git_dir, function()
      blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
      press("<leader>rb")
      local f = wait_for("the blame float", function()
        return float_with("#142")
      end, WAIT * 2, rw.floats)
      truthy(has(float_text(f), "Refactor auth"), "the PR's title:\n" .. float_text(f))
    end)
    eq({}, messages())
  end)

  case("AS-075: <leader>rb on a fugitive blame line no commit holds yet says so", function()
    start()
    blame_buffer({ blame_line(("0"):rep(8)) })
    press("<leader>rb")
    wait_for("the uncommitted answer", function()
      return float_with("No commit holds this line yet")
    end, WAIT * 2, rw.floats)
    eq({}, messages())
  end)

  case("AS-075: <leader>rb on a fugitive blame line naming a commit the repository lacks says why in one line at ERROR", function()
    local w = start()
    fugitive_blamed_in(w.git_dir, function()
      blame_buffer({ blame_line("deadbeef") })
      press("<leader>rb")
      wait_for("a message", function()
        return #messages() > 0
      end, WAIT * 2)
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(vim.startswith(messages()[1], "lookout: "), messages()[1])
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
  end)

  case("AS-075: <leader>rb in a blame fugitive made in another repository than the current directory's says so at ERROR, naming both", function()
    local w = start()
    local other = world.tmpdir("history-wiring-other") .. "/.git"
    fugitive_blamed_in(other, function()
      blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
      press("<leader>rb")
      wait_for("a message", function()
        return #messages() > 0
      end, WAIT * 2)
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(has(messages()[1], other) and has(messages()[1], vim.uv.fs_realpath(w.git_dir)), messages()[1])
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
  end)

  case("AS-075: <leader>rb in a blame whose repository fugitive cannot name says so at ERROR and resolves the commit nowhere", function()
    local w = start()
    local short = rw.short(w.repo:rev("main"))
    blame_buffer({ blame_line(short) }) -- no FugitiveGitDir: fugitive cannot say which repository it blamed
    world.git_log()
    press("<leader>rb")
    wait_for("a message", function()
      return #messages() > 0
    end, WAIT * 2)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(vim.startswith(messages()[1], "lookout: ") and has(messages()[1], "fugitive"), messages()[1])
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
    eq({}, vim.tbl_filter(function(c)
      return vim.iter(c.argv):any(function(arg)
        return has(arg, short)
      end)
    end, world.git_calls()), "no git call names the blamed commit")
  end)

  case("AS-075: a fugitive blame whose buffer is left before the current directory's repository is chosen is dropped: no float, no message", function()
    local w = rw.new()
    w:serve()
    w:enter()
    world.git_log()
    world.slow_git({ ["rev-parse"] = 400 }) -- holds the repository choice pending while the buffer is left
    local ok, err = pcall(function()
      require("lookout").setup(w:setup_opts())
      fugitive_blamed_in(w.git_dir, function()
        blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
        press("<leader>rb")
        vim.cmd.enew()
      end)
      eq({}, world.git_calls("rev-parse"), "precondition: no repository was chosen when the buffer was left")
    end)
    world.slow_git(nil)
    assert(ok, err)
    settle(WAIT * 2)
    eq({}, vim.tbl_filter(function(f)
      return f.safe
    end, rw.floats()), "no lookout float")
    eq({}, messages())
  end)

  case("AS-075: keys.blame_pr remaps the key in fugitive blame buffers, and false maps none", function()
    local w = start({ keys = { blame_pr = "<leader>gb" } })
    blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
    truthy(blame_buffer_map("<leader>gb"), "the remapped key")
    eq(nil, blame_buffer_map("<leader>rb"), "not the default")
    require("lookout").setup(w:setup_opts({ keys = { blame_pr = false } }))
    eq(nil, blame_buffer_map("<leader>gb"), "an open blame buffer's key is unmapped by the next setup")
    blame_buffer({ blame_line(rw.short(w.repo:rev("main"))) })
    eq(nil, blame_buffer_map("<leader>gb"), "a new blame buffer gets none")
    eq(nil, blame_buffer_map("<leader>rb"), "nor the default")
  end)
end)

-- Done ------------------------------------------------------------------------------------------------------

describe("history wiring: :Review done and D", function()
  case("AS-062: :Review done in the catch-up tab moves the last-look point to the reviewed head and says so in one line", function()
    local w = start()
    local tip = w.repo:rev("main")
    catch_up(w)
    review("done")
    wait_for("the last-look point", function()
      return last_look(w, "main") == tip
    end, nil, function()
      return last_look(w, "main")
    end)
    local msg = wait_for("the done line", function()
      return messages()[1]
    end)
    truthy(has(msg, "main") and has(msg, rw.short(tip)), msg)
    eq(vim.log.levels.INFO, world.notifications()[1].level)
    eq(1, #messages(), vim.inspect(messages()))
  end)

  case("AS-062: D in the catch-up panel moves the last-look point to the reviewed head", function()
    local w = start()
    local tip = w.repo:rev("main")
    catch_up(w)
    rw.focus(assert(rw.panel()), 1)
    press("D")
    wait_for("the last-look point", function()
      return last_look(w, "main") == tip
    end)
  end)

  case("AS-062: :Review done in a tab that holds no catch-up says so in one line and moves no ref", function()
    local w = start()
    catch_up(w)
    vim.api.nvim_cmd({ cmd = "tabfirst" }, {})
    review("done")
    wait_for("a message", function()
      return #messages() > 0
    end)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(has(messages()[1], ":Review done"), messages()[1])
    eq(vim.log.levels.WARN, world.notifications()[1].level)
    eq("", last_look(w, "main"), "no last-look point")
  end)

  case("AS-062: :Review done when another writer moved the last-look point meanwhile says so at WARN and leaves it there", function()
    local w = start()
    catch_up(w)
    world.git_log()
    world.slow_git({ ["update-ref"] = 1000 }) -- the window between done's read of the point and its move
    local ok, err = pcall(function()
      review("done")
      wait_for("done's read of the point", function()
        return vim.iter(world.git_calls("for-each-ref")):any(function(c)
          return vim.tbl_contains(c.argv, "refs/lookout/last-look/main")
        end)
      end)
      w.repo:git({ "update-ref", "refs/lookout/last-look/main", w.initial }) -- the other writer (real git)
      wait_for("a message", function()
        return #messages() > 0
      end, WAIT * 2)
    end)
    world.slow_git(nil)
    assert(ok, err)
    settle(200)
    eq(1, #messages(), vim.inspect(messages()))
    local msg = messages()[1]
    truthy(has(msg, "moved meanwhile") and has(msg, "main") and has(msg, rw.short(w.initial)), msg)
    eq(vim.log.levels.WARN, world.notifications()[1].level)
    eq(w.initial, last_look(w, "main"), "the other writer's point stays")
  end)

  case("AS-062: :Review done whose move fails says why in one line at ERROR and moves no ref", function()
    local w = start()
    catch_up(w)
    local dir = w.git_dir .. "/refs/lookout/last-look"
    vim.fn.mkdir(dir, "p")
    local lock = assert(io.open(dir .. "/main.lock", "wb")) -- a stale lock: git cannot take the ref
    lock:close()
    review("done")
    wait_for("a message", function()
      return #messages() > 0
    end, WAIT * 2)
    settle(200)
    os.remove(dir .. "/main.lock")
    eq(1, #messages(), vim.inspect(messages()))
    eq(vim.log.levels.ERROR, world.notifications()[1].level)
    truthy(vim.startswith(messages()[1], "lookout: "), messages()[1])
    eq("", last_look(w, "main"), "no last-look point")
  end)

  case("AS-062: D is not mapped in a PR review's panel", function()
    start()
    review("142")
    wait_for("the review panel of #142", function()
      return rw.panel() ~= nil and rw.panel_lines()[1] == "#142 Refactor auth"
    end, WAIT * 2)
    local _, panel_buf = rw.panel()
    eq(nil, rw.lookout_map(assert(panel_buf), "D"))
  end)
end)

-- The first catch-up -------------------------------------------------------------------------------------------

describe("history wiring: the first catch-up", function()
  case("AS-061: :Review on the default branch with no last-look point and no merge to start from says to use :Review since, and opens no tab", function()
    start()
    local before = rw.layout()
    review()
    wait_for("a message", function()
      return #messages() > 0
    end, WAIT * 2)
    settle(300)
    eq(1, #messages(), vim.inspect(messages()))
    truthy(has(messages()[1], ":Review since"), messages()[1])
    eq(before, rw.layout(), "no tab")
    eq(0, #world.selects(), "nothing to choose from")
  end)
end)

-- The review world's reads (tests/acceptance/support/review_world.lua) ----------------------------------------
-- The acceptance cases above and in tests/acceptance read lookout's views through the review world. Its
-- focus helpers poll for the line they focus, as wait_for does: a panel line a later read draws (the
-- threads of FR-037's gx) is found once it is drawn, never raised over on the first look. Its float_with
-- reads a float's title too: the blame card puts "#<n> <title>" there (AS-075).

describe("review world: lines a view draws late, and float titles", function()
  ---A tab whose leftmost window holds a lookout buffer standing in for the review panel, showing
  ---`first`, then appending `late` after `ms` while the caller waits.
  ---@return integer win, integer buf
  local function late_panel(first, late, ms)
    vim.cmd.tabnew()
    local buf = vim.api.nvim_get_current_buf()
    vim.bo[buf].buftype = "nofile"
    vim.b[buf].lookout_safe = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, first)
    vim.defer_fn(function()
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_set_lines(buf, -1, -1, false, late)
      end
    end, ms)
    return vim.api.nvim_get_current_win(), buf
  end

  ---Runs `fn`, then closes the stand-in's tab and wipes its buffer, raising what `fn` raised.
  local function with_late_panel(first, late, ms, fn)
    local win, buf = late_panel(first, late, ms)
    local ok, err = xpcall(fn, debug.traceback, win)
    pcall(vim.cmd.tabclose)
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    if not ok then
      error(err, 0)
    end
  end

  ---What `fn` raised, or nil.
  local function raised(fn)
    local ok, err = pcall(fn)
    return not ok and tostring(err) or nil
  end

  it("focus_panel finds a panel line drawn after its first look and puts the cursor on it", function()
    with_late_panel({ "#142 Refactor auth", "Threads 1" }, { "  ▸ src/auth.lua:40 alice" }, 100, function(win)
      eq(3, rw.focus_panel("^  ▸ src/auth%.lua:40"))
      eq(win, vim.api.nvim_get_current_win())
      eq({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
    end)
  end)

  it("focus_file finds a file line drawn after its first look and puts the cursor on it", function()
    with_late_panel({ "#142 Refactor auth", "Files 1" }, { "  • M src/auth.lua" }, 100, function(win)
      eq(3, rw.focus_file("src/auth.lua"))
      eq({ 3, 0 }, vim.api.nvim_win_get_cursor(win))
    end)
  end)

  it("focus_panel and focus_file still raise, naming what they looked for, when no such line is drawn within the wait", function()
    with_late_panel({ "#142 Refactor auth" }, { "Files 0" }, 50, function()
      local panel_err = raised(function()
        rw.focus_panel("^nothing here")
      end)
      truthy(panel_err and has(panel_err, 'no panel line matches "^nothing here"') and has(panel_err, "Files 0"), tostring(panel_err))
      local file_err = raised(function()
        rw.focus_file("src/none.lua")
      end)
      truthy(file_err and has(file_err, "the panel lists no src/none.lua") and has(file_err, "Files 0"), tostring(file_err))
    end)
  end)

  it("AS-075: float_with finds a needle in a float's title and answers the title as the float's first line", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "merged into main by carol" })
    local win = vim.api.nvim_open_win(buf, false, {
      relative = "editor", row = 1, col = 1, width = 40, height = 1, border = "single", title = "#120 Add auth module",
    })
    local ok, err = pcall(function()
      local f = rw.float_with("#120")
      truthy(f, "the float titled #120")
      eq(win, f.win)
      eq({ "#120 Add auth module", "merged into main by carol" }, f.lines)
      eq(nil, rw.float_with("#121"), "no float names #121")
    end)
    vim.api.nvim_win_close(win, true)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert(ok, err)
  end)

  it("float_with finds a needle in an untitled float's lines and answers those lines alone", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "#120 Add auth module", "merged into main by carol" })
    local win = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 1, col = 1, width = 40, height = 2 })
    local ok, err = pcall(function()
      local f = rw.float_with("by carol")
      truthy(f, "the untitled float holding by carol")
      eq(win, f.win)
      eq({ "#120 Add auth module", "merged into main by carol" }, f.lines)
      eq(nil, rw.float_with("by dave"), "no float holds by dave")
    end)
    vim.api.nvim_win_close(win, true)
    vim.api.nvim_buf_delete(buf, { force = true })
    assert(ok, err)
  end)
end)
