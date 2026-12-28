-- The benchmark world (tests/support/bench.lua) as GitHub: the adapters from bench's model to what the
-- stand-in gh and the remote look like to lookout. One place for the stand-in's contract on these, so
-- the latency and session specs cannot drift apart on the index shape or the remote.
--
--   * as_github: origin reads as https://github.com/<slug>.git while fetches go to the bench's bare
--     origin (url.<origin>.insteadOf).
--   * as_github_ssh: origin reads as git@github.com:<slug>.git and a stand-in ssh beside the repository
--     runs the real `git upload-pack` on the bare origin (CT-2's way: the overlay parses the ssh remote).
--   * index_node: bench's node in the index shape: each file's changeType from its deletions (none:
--     ADDED, else MODIFIED), not the viewer's, plus the fields a spec's index asks for.

local M = {}

---@param r lookout.test.Repo
---@param slug string  owner/name
function M.as_github(r, slug)
  local url = ("https://github.com/%s.git"):format(slug)
  r:query({ "config", "remote.origin.url", url })
  r:query({ "config", ("url.%s.insteadOf"):format(r.origin), url })
end

---Makes `remote`, a GitHub SSH URL, the repository's origin, answered by its own bare origin.
---@param r lookout.test.Repo
---@param remote string
function M.serve_ssh(r, remote)
  local ssh = r.root .. "/github-ssh"
  require("support.files").script(ssh, table.concat({
    "#!/bin/sh",
    "# Stand-in ssh for " .. remote .. ": serves the bare origin beside this script.",
    ("exec %s upload-pack \"$(dirname \"$0\")/origin.git\""):format(vim.fn.shellescape(vim.env.LOOKOUT_REAL_GIT)),
    "",
  }, "\n"))
  r:query({ "config", "core.sshCommand", ssh })
  r:query({ "config", "ssh.variant", "simple" })
  r:query({ "remote", "set-url", "origin", remote })
end

---@param r lookout.test.Repo
---@param slug string  owner/name
function M.as_github_ssh(r, slug)
  M.serve_ssh(r, ("git@github.com:%s.git"):format(slug))
end

---The open-PR fields CT-5's index and detail reads carry (state, no review request).
M.OPEN = { state = "OPEN", viewerDidAuthor = false, reviewRequests = { nodes = {} } }

---bench.gh_responses' `node` hook: bench's node with each file's changeType, not the viewer's, and
---`fields` over it.
---@param fields table?
---@return fun(pr: any, node: table): table
function M.index_node(fields)
  return function(_, node)
    local files = vim.deepcopy(node.files)
    for _, f in ipairs(files.nodes) do
      f.changeType = f.deletions == 0 and "ADDED" or "MODIFIED"
    end
    return vim.tbl_extend("force", node, { viewerDidAuthor = false }, fields or {}, { files = files })
  end
end

return M
