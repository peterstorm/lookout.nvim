-- shell/git_dirs: which git directories a directory belongs to, read from disk without running git: `.git` found
-- upward, the `gitdir:` pointer of a linked worktree or a submodule, and the `commondir` file that names what the
-- repository's worktrees share. setup/sessions keys its Sessions by the answer (ADR-0032). What cannot be read is
-- never guessed: it is a `fallback` that says why.

local M = {}

---`p` as an absolute path: relative paths are taken from `base`.
---@param p string
---@param base string
---@return string
local function absolute(p, base)
  return vim.fs.normalize(p:sub(1, 1) == "/" and p or (base .. "/" .. p))
end

---The git directory a `.git` file names (`gitdir: <path>`), or nil when it names none.
---@param line string
---@return string?
local function pointed_gitdir(line)
  local p = line:match("^gitdir:%s*(.-)%s*$")
  return p ~= "" and p or nil
end

---The errno io.open answers for a file that does not exist.
local ENOENT = 2

---What a file's first line is: absent (no such file), unreadable (with why: an empty file, or the system's
---error), or the line.
---@alias lookout.git_dirs.FirstLine
---| { kind: "absent" }
---| { kind: "unreadable", why: string }
---| { kind: "line", line: string }

---Where `dir`'s worktree is: outside any (no `.git` above it), its git directory and the
---common directory it shares with the repository's other worktrees (real paths; the same one in the main
---worktree), or a fallback when a `.git` pointer or a `commondir` file cannot be read or names no directory:
---then `dir` is the git directory found before the failure (nil: none, the `.git` could not
---be followed), and `cause` says why. `top` is the directory holding the `.git`, the worktree's top.
---@alias lookout.GitDirs
---| { kind: "outside" }
---| { kind: "found", top: string, dir: string, common: string }
---| { kind: "fallback", top: string, dir: string?, cause: string }

---@param path string
---@return lookout.git_dirs.FirstLine
local function first_line(path)
  local fd, why, code = io.open(path, "rb")
  if not fd then
    return code == ENOENT and { kind = "absent" } or { kind = "unreadable", why = tostring(why) }
  end
  local line, failed = fd:read("*l") -- `failed`: the system's error, nil at the end of the file
  fd:close()
  if line then
    return { kind = "line", line = line }
  end
  return { kind = "unreadable", why = failed and ("%s: %s"):format(path, failed) or path .. " is empty" }
end

---The real path of the directory `path` names, or what is wrong with it, to follow its name in a sentence.
---@param path string
---@return string? real
---@return string? wrong  set iff real is nil
local function directory(path)
  local real, why, name = vim.uv.fs_realpath(path)
  if not real then
    return nil, name == "ENOENT" and "which does not exist" or ("which cannot be resolved (%s)"):format(why)
  elseif vim.fn.isdirectory(real) == 0 then
    return nil, "which is no directory"
  end
  return real
end

---The git directories of the worktree `dir` is in (see lookout.GitDirs).
---@param dir string a real path
---@return lookout.GitDirs
function M.of(dir)
  local dotgit = vim.fs.find(".git", { path = dir, upward = true, limit = 1 })[1]
  if not dotgit then
    return { kind = "outside" }
  end
  local top = vim.fs.dirname(dotgit)
  local gitdir = dotgit
  if vim.fn.isdirectory(dotgit) == 0 then
    local read = first_line(dotgit)
    local pointed = read.kind == "line" and pointed_gitdir(read.line) or nil
    if not pointed then
      local why ---@type string
      if read.kind == "unreadable" then
        why = read.why
      elseif read.kind == "line" then
        why = ("%s names no git directory: %q"):format(dotgit, read.line)
      else
        why = dotgit .. " is gone"
      end
      return { kind = "fallback", top = top, cause = why }
    end
    gitdir = absolute(pointed, top)
  end
  local real_gitdir, wrong = directory(gitdir)
  if not real_gitdir then
    return { kind = "fallback", top = top, cause = ("%s names git directory %s, %s"):format(dotgit, gitdir, wrong) }
  end
  local commondir = gitdir .. "/commondir"
  local read = first_line(commondir)
  if read.kind == "absent" then
    return { kind = "found", top = top, dir = real_gitdir, common = real_gitdir }
  elseif read.kind == "unreadable" then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = read.why }
  end
  local named = vim.trim(read.line)
  if named == "" then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = commondir .. " names no directory: its first line is blank" }
  end
  local common = absolute(named, gitdir)
  local real_common, common_wrong = directory(common)
  if not real_common then
    return { kind = "fallback", top = top, dir = real_gitdir, cause = ("%s names %s, %s"):format(commondir, common, common_wrong) }
  end
  return { kind = "found", top = top, dir = real_gitdir, common = real_common }
end

return M
