-- What lookout was doing, in words, for each operation an error can name. Pure data.
--
-- An error's `op` is lookout's own name for the work ("store.save"), which says nothing to a user. These words
-- complete "<words> failed: <why>": core/result.lua writes that line. tests/architecture/op_words_spec.lua reads the
-- source and fails for an operation without words, and for words no operation uses.

local M = {}

---@type table<string, string>
M.WORDS = {
  -- GitHub and gh (shell/gh.lua): each GraphQL operationName, else the name the call goes by
  LookoutViewer = "reading your GitHub login",
  LookoutOpenPrs = "reading the open PRs from GitHub",
  LookoutPrDetail = "reading the PR from GitHub",
  LookoutReviewThreads = "reading the PR's review threads from GitHub",
  LookoutMyReviews = "reading your reviews of the PR from GitHub",
  LookoutCommitPrs = "reading the commit's PRs from GitHub",
  LookoutAddPullRequestReview = "sending the review to GitHub",
  LookoutAddPullRequestReviewThreadReply = "sending the reply to GitHub",
  LookoutResolveReviewThread = "resolving the thread on GitHub",
  LookoutUnresolveReviewThread = "unresolving the thread on GitHub",
  auth_status = "reading gh's login",
  fork_parent = "asking GitHub whether this repository is a fork",
  rate_limit = "reading GitHub's rate limit",
  version = "reading the version number", -- gh's and git's: the health check says whose

  -- git (shell/git.lua, core/gitcmd.lua)
  facts = "reading the repository from git",
  fetch = "fetching from the git remote",
  read_ref = "reading a git ref",
  update_ref = "updating a git ref",
  delete_ref = "deleting a git ref",
  list_refs = "listing the git refs",
  resolve_rev = "looking up the revision",
  rev_parse = "looking up the revision",
  merge_base = "finding the merge base",
  is_ancestor = "comparing two commits",
  rev_list_count = "counting the commits",
  log = "reading the git log",
  diff = "reading the diff",
  diff_files = "listing the changed files",
  show = "reading the file from git",
  blame_line = "running git blame on the line",
  check_attr = "reading the git attributes",
  hash_object = "hashing the file's text",
  hash_object_stdin = "hashing the file's text",
  on_a_ref = "looking for a ref that holds the commit",
  off_refs = "looking for a ref that holds the commit",
  worktree_add = "git worktree add",
  worktree_remove = "git worktree remove",
  worktree_list = "listing the git worktrees",
  worktree_state = "reading the private checkout's state",
  status_porcelain = "reading the private checkout's state",
  gitcmd = "building the git command",

  -- lookout's own files (shell/store.lua, shell/files.lua)
  lock = "locking lookout's files",
  ["store.read"] = "reading lookout's files",
  ["store.load"] = "loading the review",
  ["store.save"] = "saving the review",
  ["store.saved_revs"] = "keeping track of edits in other sessions",
  ["store.claim"] = "recording that the review is being sent",
  ["store.settle"] = "recording whether the review was sent",
  ["commit_prs.get"] = "reading the stored PRs of the commit",
  ["commit_prs.put"] = "storing the PRs of the commit",
  ["files.read"] = "reading the file",

  -- what the user gave
  config = "reading the setup() options",
  ["repo.override"] = "choosing the GitHub repository",
  object_need = "listing the commits to read",
  ["path.sha"] = "reading the commit id",
  ["path.repo_path"] = "reading the file path",
  ["path.ref_name"] = "reading the ref name",
  ["path.pr_number"] = "reading the PR number",
  ["path.rev_arg"] = "reading the revision",
  ["path.remote_name"] = "reading the remote name",
  ["path.line_range"] = "reading the line range",

  -- a repository's Session, its objects and its private checkouts
  for_dir = "setting lookout up for this repository",
  refresh = "refreshing the open PRs",
  default_branch = "finding the default branch",
  hunks = "reading the changes of this branch",
  ["objects.fetch"] = "fetching the commits",
  ["objects.fetch_pr"] = "fetching the PR's commits",
  ["objects.sync_heads"] = "fetching the open PRs' commits",
  ["objects.read"] = "reading the commits",
  ["objects.prune"] = "deleting the refs of closed PRs",
  ["objects.drop_reviewed"] = "forgetting what you reviewed of the PR",
  ["reviewed.read"] = "reading what you last reviewed of the PR",
  ["reviewed.record"] = "recording what you reviewed of the PR",
  ["checkouts.create"] = "making the private checkout",
  ["checkouts.release"] = "letting go of the private checkout",
  ["checkouts.cleanup_closed"] = "removing the private checkouts of closed PRs",
  health = "checking the setup",

  -- a review, a catch-up and blame
  ["targets.resolve"] = "opening the review",
  ["review.default"] = "opening the review",
  ["review.commit"] = "opening the commit",
  ["review.since"] = "starting the catch-up",
  ["review.open_tab"] = "opening the review tab",
  ["review.show_file"] = "showing the file",
  ["review.drift"] = "finding where the line is now",
  ["fugitive.open_object"] = "opening the file with fugitive",
  submit = "preparing the review",
  ["catch_up.start"] = "starting the catch-up",
  catch_up = "building the catch-up",
  blame = "reading the line's history",
}

---The words for `op`; nil for one lookout does not know. An argument core/gitcmd refuses (`gitcmd.<op>`) stopped the
---same work as a failure of the git command itself.
---@param op string
---@return string?
function M.of(op)
  return M.WORDS[(op:gsub("^gitcmd%.", ""))]
end

return M
