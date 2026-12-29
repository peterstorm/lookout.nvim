---@meta
-- CT-10 contract types (AD-7, AD-27): the closed failure vocabulary every port answers with, and the
-- three function types that carry failures and staleness across module boundaries. Declarations only;
-- `core/result.lua` builds, describes and splits these values, `shell/notify.lua` shows them.
--
-- FR-071's 13 kinds, closed: a failure outside them is a defect, never a new kind. Each variant carries
-- exactly its own fields, so a consumer matching on `kind` meets no optional field of another kind.
--
--   QuietError (3)  switch the overlay off for that repository and notify nothing (FR-073)
--   LoudError (10)  one human line each: a background failure once per kind per session (FR-072,
--                   AD-13), a user action's failure every time
--
-- `result.split(e)` is the only place that tells the two apart; LC-2's IndexState and IndexEvent carry
-- the narrow type, so a quiet `fail` or a loud `switch_off` does not type.

-- Results ---------------------------------------------------------------------------------------------

---A success carrying its value.
---@class lookout.Ok<T>
---@field ok true
---@field value T

---A failure carrying one error of the closed set.
---@class lookout.Err
---@field ok false
---@field error lookout.Error

---What every port answers its callback with, exactly once (AD-2). `T` is the success payload:
---`lookout.Result<lookout.PrIndex>`, `lookout.Result<string[]>`, ...
---@alias lookout.Result<T> lookout.Ok<T> | lookout.Err

---A port's callback: called exactly once with the call's result (AD-2). Port methods take one as
---their last parameter: `fun(self, n: integer, cb: lookout.Callback<lookout.PrDetail>)`.
---@alias lookout.Callback<T> fun(r: lookout.Result<T>)

-- Quiet errors: the overlay switches off, nothing is notified (FR-073) ---------------------------------

---The buffer's or working directory's path is in no git repository.
---@class lookout.err.NotGitRepo
---@field kind "not_git_repo"
---@field cwd string  the directory that was asked

---The repository has no remote naming a GitHub or GitHub Enterprise repository (and no `repos` override).
---@class lookout.err.NoGithubRemote
---@field kind "no_github_remote"
---@field remotes string[]  the remote names that were seen (possibly none)

---No `gh` executable on PATH.
---@class lookout.err.GhMissing
---@field kind "gh_missing"

-- Loud errors: one line each -----------------------------------------------------------------------------

---`gh` is installed but not logged in to the host (FR-150: lookout never asks for credentials itself).
---@class lookout.err.GhUnauthenticated
---@field kind "gh_unauthenticated"
---@field host string  the GitHub host gh was asked about (github.com or a GHE host)

---GitHub's rate limit is spent; no gh call runs until `reset_at` (AD-13).
---@class lookout.err.RateLimited
---@field kind "rate_limited"
---@field reset_at integer  epoch seconds at which the limit resets; the line names this time

---Why git could not log in to the host of an `https://` remote.
---@class lookout.GitLogin
---@field host string                  the host it asked, a clean name
---@field state "missing" | "refused"  git had no login to give; the host refused the one it gave

---A network read of GitHub or of the git remote failed, its timeout included (NFR-022).
---@class lookout.err.FetchFailed
---@field kind "fetch_failed"
---@field from "github" | "remote"
---@field op string      what was being done: a GraphQL operationName, "auth_status", "fetch"… Named in the log; the line says it in words (core/op_words.lua)
---@field detail string  why: the timeout, an exit status, a cleaned excerpt of stderr
---@field git_login lookout.GitLogin?  set when git could not log in to the remote's host: the line then says how to fix it, in place of `detail`

---GitHub has no pull request with this number in the session's repository.
---@class lookout.err.PrNotFound
---@field kind "pr_not_found"
---@field number integer

---A needed git object is still missing after the one refetch FR-074 allows.
---@class lookout.err.ObjectMissing
---@field kind "object_missing"
---@field sha string     the missing commit or blob, full hex
---@field pr integer?    the PR whose object it is, when one is known
---@field cause string?  why the refetch failed; nil when it brought everything but this object, or nothing says where to fetch it from

---One thread's reason for GitHub refusing a review submission (all or nothing on GitHub).
---@class lookout.err.ThreadRejection
---@field draft_id string  the draft that would have become this thread
---@field reason string    GitHub's reason for it

---GitHub rejected the review submission; nothing was posted and every draft is kept (AD-5).
---@class lookout.err.SubmitRejected
---@field kind "submit_rejected"
---@field per_thread lookout.err.ThreadRejection[]  one entry per refused thread (possibly none)
---@field reason string?  GitHub's reason for the whole review, when it gave one

---A submission's outcome is not known yet (a timeout, a lost connection, a restart): its record stays
---live and the next submit reconciles before sending (AD-5, FR-057).
---@class lookout.err.SubmitUnknown
---@field kind "submit_unknown"
---@field pr integer
---@field cause string?  why the outcome is not known, when a send just ended so
---@field retry_after integer?  epoch seconds: the record's settle_until, when a retry must wait for it

---A private checkout (`<common>/lookout/worktrees/...`) could not be created or removed.
---@class lookout.err.WorktreeFailed
---@field kind "worktree_failed"
---@field detail string

---GitHub refused a reply, resolve or unresolve on a thread; the line carries GitHub's reason.
---@class lookout.err.ReplyRefused
---@field kind "reply_refused"
---@field action "reply" | "resolve" | "unresolve"
---@field reason string  GitHub's reason, verbatim before cleaning

---A local operation outside the kinds above failed: a write of lookout's own state, a move of its
---private references, a state-lock wait past 2 s, a local git command's unexpected exit or timeout, or
---a `core/gitcmd.lua` refusal (AD-7).
---@class lookout.err.LocalFailed
---@field kind "local_failed"
---@field op string      the operation: "store.save", "lock", "update_ref", "resolve_rev", "gitcmd.<op>", ...; its line
---                      says it in the words of core/op_words
---@field detail string  why, naming the file, ref or revision involved

-- The closed set ---------------------------------------------------------------------------------------

---Failures that switch the overlay off and notify nothing (FR-073).
---@alias lookout.QuietError
---| lookout.err.NotGitRepo
---| lookout.err.NoGithubRemote
---| lookout.err.GhMissing

---Failures that reach the user as one line (FR-071, FR-072).
---@alias lookout.LoudError
---| lookout.err.GhUnauthenticated
---| lookout.err.RateLimited
---| lookout.err.FetchFailed
---| lookout.err.PrNotFound
---| lookout.err.ObjectMissing
---| lookout.err.SubmitRejected
---| lookout.err.SubmitUnknown
---| lookout.err.WorktreeFailed
---| lookout.err.ReplyRefused
---| lookout.err.LocalFailed

---FR-071's closed set: 3 quiet + 10 loud = 13 kinds.
---@alias lookout.Error lookout.QuietError | lookout.LoudError

-- QuietKind and LoudKind re-list the `kind` literals of the QuietError and LoudError variants above:
-- LuaLS cannot derive a union of a union's field types, so nothing here stops the two from drifting.
-- The guard is tests/acceptance/safety_spec.lua's 13-kind testcase ("FR-071: SC-008 13 kinds, 3 quiet
-- and 10 loud: ..."), which reads this file and fails unless each Kind alias lists exactly its half's
-- variant kinds and `result.split` puts every kind in that half.
---@alias lookout.QuietKind "not_git_repo" | "no_github_remote" | "gh_missing"
---@alias lookout.LoudKind
---| "gh_unauthenticated"
---| "rate_limited"
---| "fetch_failed"
---| "pr_not_found"
---| "object_missing"
---| "submit_rejected"
---| "submit_unknown"
---| "worktree_failed"
---| "reply_refused"
---| "local_failed"
---The `kind` of an error: the key of the once-per-kind notice (AD-13), except that a local_failed's notice
---key also carries its op's family (`local_failed:<family>`, core/notice.lua's key), so a failed lock, a
---failed store and refused input are each shown once.
---@alias lookout.ErrorKind lookout.QuietKind | lookout.LoudKind

---`result.split(e)`'s answer: the error, narrowed to its half of the set.
---@alias lookout.SplitError
---| { kind: "quiet", error: lookout.QuietError }
---| { kind: "loud", error: lookout.LoudError }

-- Function types crossing module boundaries --------------------------------------------------------------

---Shows one line: always `shell/notify.line`, which single-lines and sanitizes it (AD-8). `level` is a
---`vim.log.levels` value.
---@alias lookout.NotifyFn fun(msg: string, level: integer)

---Reports a background failure: always `shell/notify.background`, which shows it once per kind per
---Neovim session (AD-13, FR-072). Quiet errors never reach it.
---@alias lookout.BackgroundFn fun(e: lookout.LoudError)

---True while the generation it was issued for is current (its buffer not left or re-edited, its tab
---not closed); work holding a false token is dropped before drawing (AD-2, NFR-006).
---@alias lookout.Token fun(): boolean
