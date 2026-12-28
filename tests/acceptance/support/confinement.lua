-- Repository confinement (FR-070, NFR-011, SC-002) as a reusable check: what lookout may not change in a
-- repository, recorded before it runs and compared after, and the policy every git command it ran is
-- held to. CT-10 (safety_spec) asserts it after each scenario; any spec driving lookout against a real
-- repository can.
--
--   local confinement = require("acceptance.support.confinement")
--   local before = confinement.baseline(w)       -- w: { repo: lookout.test.Repo, common: string }
--   ... lookout runs ...
--   confinement.assert_confined(w, before)
--
-- A file or directory this process cannot read is recorded as unreadable (with its stat), never skipped:
-- a confinement check never passes because a path could not be read.

local world = require("support.world")
local repo = require("support.repo")

local M = {}

---@class confinement.World
---@field repo lookout.test.Repo
---@field common string  the repository's common git directory

---@class confinement.Baseline
---@field gitdir table<string, string>
---@field work table<string, string>
---@field origin string

M.UNREADABLE = "unreadable:"

---A path this process cannot open or list, as files_under records it: the error, then the size, mode
---and change times, so a path rewritten while unreadable still differs between two records.
---@param abs string
---@param err string?
---@return string
function M.unreadable(abs, err)
  local st = vim.uv.fs_lstat(abs)
  local stamp = st and ("size %d ctime %d.%09d mtime %d.%09d mode %o"):format(st.size, st.ctime.sec, st.ctime.nsec, st.mtime.sec, st.mtime.nsec, st.mode)
    or "gone"
  return ("%s%s %s"):format(M.UNREADABLE, tostring(err), stamp)
end

---Every file under `dir`: relative path → content digest; a directory `skip(rel)` names is one entry
---("<rel>/" → "dir"), a link is its target's name, and a file that cannot be opened or a directory that
---cannot be listed ("<rel>/") is recorded by `unreadable`. A directory that does not exist (ENOENT: `dir`
---itself, or one removed mid-scan) holds no file; any other listing failure is recorded, never skipped.
---@param dir string
---@param skip (fun(rel: string): boolean)?
---@return table<string, string>
function M.files_under(dir, skip)
  local out = {}
  local function visit(rel)
    local abs_dir = rel == "" and dir or (dir .. "/" .. rel)
    local fs, scan_err = vim.uv.fs_scandir(abs_dir)
    if not fs then
      if not tostring(scan_err):find("^ENOENT") then
        out[rel .. "/"] = M.unreadable(abs_dir, scan_err)
      end
      return
    end
    while true do
      local name, kind = vim.uv.fs_scandir_next(fs)
      if not name then
        break
      end
      local child = rel == "" and name or (rel .. "/" .. name)
      local abs = dir .. "/" .. child
      if kind == "directory" then
        if skip and skip(child) then
          out[child .. "/"] = "dir"
        else
          visit(child)
        end
      elseif kind == "link" then
        out[child] = "link " .. (vim.uv.fs_readlink(abs) or "?")
      else
        local fd, err = io.open(abs, "rb")
        if fd then
          -- core/sha256, not vim.fn.sha256: Neovim 0.10 hands vim.fn bytes holding NUL as a Blob (E976)
          out[child] = require("lookout.core.sha256").hex(fd:read("*a"))
          fd:close()
        else
          out[child] = M.unreadable(abs, err)
        end
      end
    end
  end
  visit("")
  return out
end

---The paths whose record differs between two files_under answers (added, removed or changed), sorted.
---@param before table<string, string>
---@param after table<string, string>
---@return string[]
function M.changed_paths(before, after)
  local out = {}
  for k, v in pairs(before) do
    if after[k] ~= v then
      out[#out + 1] = k
    end
  end
  for k in pairs(after) do
    if before[k] == nil then
      out[#out + 1] = k
    end
  end
  table.sort(out)
  return out
end

---Inside the git directory lookout writes only its state, its refs, objects, its private checkouts'
---administrative files and what a fetch writes. The index is checked by its entries (SC-002), refs by
---the snapshot.
M.GITDIR_WRITES = { "^lookout/", "^refs/lookout/", "^logs/refs/lookout/", "^objects/", "^worktrees/", "^FETCH_HEAD$", "^packed%-refs$", "^index$" }

---What lookout may not change, recorded before it runs.
---@param w confinement.World
---@return confinement.Baseline
function M.baseline(w)
  return {
    gitdir = M.files_under(w.common, function(rel)
      return rel == "objects" or rel == "lookout"
    end),
    work = M.files_under(w.repo.dir, function(rel)
      return rel == ".git"
    end),
    origin = w.repo:origin_git({ "for-each-ref", "--format=%(refname) %(objectname)" }),
  }
end

---A git call's arguments after its subcommand.
local function args_after_sub(call)
  for i, a in ipairs(call.argv) do
    if a == call.sub then
      return vim.list_slice(call.argv, i + 1)
    end
  end
  return {}
end

---The non-option arguments; an option named in `takes_value` consumes the next argument.
local function positionals(args, takes_value)
  local out, skip = {}, false
  for _, a in ipairs(args) do
    if skip then
      skip = false
    elseif a == "--" then
      -- the rest are paths or refspecs; keep collecting them
    elseif a:sub(1, 1) == "-" then
      skip = takes_value[a] == true
    else
      out[#out + 1] = a
    end
  end
  return out
end

---Subcommands with no form lookout may run: each writes user-owned state (or asks for credentials).
local FORBIDDEN_GIT = {}
for _, sub in ipairs({
  "checkout", "switch", "reset", "commit", "merge", "rebase", "push", "pull", "gc", "cherry-pick",
  "revert", "restore", "clean", "am", "apply", "add", "rm", "mv", "update-index", "replace", "prune",
  "repack", "pack-refs", "maintenance", "credential",
}) do
  FORBIDDEN_GIT[sub] = true
end

local function has_any(args, flags)
  return vim.iter(args):any(function(a)
    return vim.tbl_contains(flags, a)
  end)
end

---Subcommands that read in some forms and write in others: true when this form writes.
local WRITES = {
  branch = function(args)
    return has_any(args, { "-d", "-D", "--delete", "-m", "-M", "--move", "-c", "-C", "--copy", "-f", "--force", "-u", "--set-upstream-to", "--unset-upstream", "--edit-description", "-t", "--track" })
      or (#positionals(args, {}) > 0 and not has_any(args, { "-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at" }))
  end,
  tag = function(args)
    return has_any(args, { "-d", "--delete", "-a", "--annotate", "-s", "--sign", "-u", "-f", "--force", "-m", "-F" })
      or (#positionals(args, {}) > 0 and not has_any(args, { "-l", "--list", "--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "-v", "--verify" }))
  end,
  stash = function(args)
    local action = positionals(args, {})[1]
    return action ~= "list" and action ~= "show"
  end,
  ["symbolic-ref"] = function(args)
    return has_any(args, { "-d", "--delete" }) or #positionals(args, { ["-m"] = true }) >= 2
  end,
  notes = function(args)
    local action = positionals(args, { ["--ref"] = true })[1]
    return action ~= nil and action ~= "list" and action ~= "show"
  end,
  reflog = function(args)
    local action = positionals(args, {})[1]
    return action == "expire" or action == "delete"
  end,
}

local function under(path, cwd, root)
  local abs = path:sub(1, 1) == "/" and path or (cwd .. "/" .. path)
  abs = vim.fs.normalize(vim.fn.resolve(abs))
  return vim.startswith(abs .. "/", root)
end

---Every git command lookout ran that could write outside refs/lookout, its state and its private
---checkouts (FR-070): one line per offending call.
---@param w confinement.World
---@return string[]
function M.git_write_violations(w)
  local out = {}
  local worktrees = vim.fs.normalize(vim.fn.resolve(w.common .. "/lookout/worktrees")) .. "/"
  for _, c in ipairs(world.git_calls()) do
    local sub = c.sub or ""
    local args = args_after_sub(c)
    local bad
    if FORBIDDEN_GIT[sub] then
      bad = "a write to user-owned state"
    elseif WRITES[sub] then
      bad = WRITES[sub](args) and ("a %s write"):format(sub) or nil
    elseif sub == "fetch" then
      for _, a in ipairs(args) do
        if a == "--prune" or a == "-p" or a == "--prune-tags" or a == "--tags" or a == "-t" or a == "--all" or a == "--update-head-ok" then
          bad = "fetch " .. a
        elseif a:sub(1, 1) ~= "-" and a:find(":", 1, true) then
          local dst = a:match(":(.*)$")
          if not vim.startswith(dst, "refs/lookout/") then
            bad = "a fetch into " .. dst
          end
        end
      end
    elseif sub == "update-ref" then
      local ref = positionals(args, { ["-m"] = true })[1]
      if ref and not vim.startswith(ref, "refs/lookout/") then
        bad = "update-ref of " .. ref
      end
    elseif sub == "worktree" then
      local pos = positionals(args, { ["--reason"] = true, ["-b"] = true, ["-B"] = true, ["--orphan"] = true })
      local action = pos[1]
      if vim.tbl_contains(args, "-b") or vim.tbl_contains(args, "-B") or vim.tbl_contains(args, "--orphan") then
        bad = "a worktree with a new branch"
      elseif action == "add" or action == "remove" then
        if not (pos[2] and under(pos[2], c.cwd, worktrees)) then
          bad = ("worktree %s outside %s"):format(action, worktrees)
        end
      elseif action ~= "list" then
        bad = "worktree " .. tostring(action)
      end
    elseif sub == "remote" then
      local action = positionals(args, {})[1]
      if action and action ~= "show" and action ~= "get-url" then
        bad = "remote " .. action
      end
    elseif sub == "config" then
      for _, a in ipairs(args) do
        if vim.tbl_contains({ "--add", "--unset", "--unset-all", "--replace-all", "--rename-section", "--remove-section", "--edit", "-e" }, a) then
          bad = "config " .. a
        end
      end
      local reads = vim.iter(args):any(function(a)
        return vim.startswith(a, "--get") or a == "-l" or a == "--list"
      end)
      if not bad and not reads and #positionals(args, { ["--file"] = true, ["-f"] = true, ["--type"] = true }) >= 2 then
        bad = "config write"
      end
    end
    if bad then
      out[#out + 1] = ("%s: git %s"):format(bad, table.concat(c.argv, " "))
    end
  end
  return out
end

---FR-070: branches, tags, index, stash and working tree unchanged (SC-002); inside the git directory
---only lookout's own places written; the origin untouched; every git command lookout ran confined.
---@param w confinement.World
---@param before confinement.Baseline
function M.assert_confined(w, before)
  repo.assert_unchanged(w.repo)
  local after = M.baseline(w)
  local outside = vim.tbl_filter(function(rel)
    return not vim.iter(M.GITDIR_WRITES):any(function(p)
      return rel:find(p) ~= nil
    end)
  end, M.changed_paths(before.gitdir, after.gitdir))
  eq({}, outside, "files lookout changed in the git directory outside its own places")
  eq({}, M.changed_paths(before.work, after.work), "working-tree files changed (ignored and untracked ones included)")
  eq(before.origin, after.origin, "the origin's refs")
  eq({}, M.git_write_violations(w), "git commands writing outside refs/lookout, lookout's state and its checkouts")
end

---Every ref of the working repository under `prefix` (default: all): name → OID.
---@param r lookout.test.Repo
---@param prefix string?
---@return table<string, string>
function M.refs(r, prefix)
  local out = {}
  for line in r:query({ "for-each-ref", "--format=%(refname) %(objectname)", prefix }):gmatch("[^\n]+") do
    local name, oid = line:match("^(%S+) (%x+)$")
    out[name] = oid
  end
  return out
end

---Every ref under refs/lookout/: name → OID.
---@param r lookout.test.Repo
---@return table<string, string>
function M.lookout_refs(r)
  return M.refs(r, "refs/lookout/")
end

return M
