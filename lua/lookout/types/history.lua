---@meta
-- CT-9 Merged code and history: blame to PR, catch-up since the last look, and the History orchestrator's
-- ports (plan: "History orchestrator"; US9, US11; FR-060 to FR-062, FR-104; AD-14, AD-22, AD-27).
-- Declarations only: no file requires this module, and implementation files never redeclare these names.
--
-- The reviewed head (lookout.Baseline, lookout.Reviewed) and the branch review (lookout.BranchReview) are
-- Review's collaborators and live in types/review.lua (CT-5); local notes (lookout.Note,
-- lookout.PlacedNote) in types/comments.lua (CT-6). Names used here and declared by their own contracts:
-- lookout.Actor, lookout.SinceLastLookTarget, lookout.CatchUpRequest (types/target.lua, CT-4);
-- lookout.Sha, lookout.LocalGitPort, lookout.ObjectStore, lookout.BufferSnapshot, lookout.LogCommit,
-- lookout.BlamePorcelain, lookout.RefUpdate (types/overlay.lua, CT-2); lookout.FileEntry
-- (types/review.lua, CT-5); lookout.Result, lookout.Callback, lookout.NotifyFn (types/errors.lua, CT-10).
-- PrRef is declared here and used by lookout.GhPort.commit_prs (types/overlay.lua, CT-2).
--
-- Deviations from the plan's sketch, each for AD-27 (no optional field checked at use):
--   * PrRef carries `state` (open | merged{at} | closed) instead of `merged_at: integer?`.
--   * MergedPrGroup is a union, `pr{pr, commit, files} | direct{commit, subject, files}`, instead of
--     `{ pr: PrRef?, commit, files }`.
--   * BlameAnswer gains `uncommitted` (a line no commit has yet: an unsaved or uncommitted edit), so
--     History:blame is total. Its `commit` and `uncommitted` variants are lookout.BlameLine, what
--     history_core.parse_blame answers, so the two cannot drift apart.
--   * The start-point choice has its own port (StartPicker): lookout.PickerPort's entries are PRs.
--   * history_core.rebased is dropped: Baseline.rebased (types/review.lua) is `not is_ancestor`, set by
--     orchestrator/reviewed.lua; a function returning `not x` would be a pass-through.
--   * HistoryPorts.store is lookout.HistoryStorePort, the commit-prs cache alone, not the whole
--     lookout.StorePort (types/store.lua, CT-8): History reads and writes no review document. The
--     store setup builds satisfies it.
--   * History.catch_up is lookout.CatchUpFn, bound to its History (no self), so setup injects it as
--     lookout.TargetsPorts.catch_up unchanged.

-- Pull requests GitHub associates with a commit (FR-060, FR-104) ---------------------------------------

---A PR's state as GitHub's associatedPullRequests reports it.
---@alias lookout.PrRefState
---| { kind: "open" }
---| { kind: "merged", at: integer }     -- mergedAt, epoch seconds
---| { kind: "closed" }                  -- closed without merging

---One PR associated with a commit (`gh.commit_prs`, parsed by core/gh_parse.lua). Cached forever by
---commit in the store's commit-prs file (FR-104): the PR that merged a commit into a branch never changes,
---while the commit may gain further PRs (history_core.join_prs).
---@class lookout.PrRef
---@field number integer
---@field title string            sanitized, single line
---@field author lookout.Actor
---@field base_ref string         the branch it targets, e.g. "main"
---@field state lookout.PrRefState

-- Blame to PR (US9) -------------------------------------------------------------------------------------

---A line's last commit as blame reports it, before any PR lookup.
---@class lookout.BlamedCommit
---@field kind "commit"
---@field commit lookout.Sha
---@field summary string         the commit's subject line
---@field git_author string      the author's name as git records it; not a GitHub lookout.Actor

---A line no commit has yet: an unsaved or uncommitted edit.
---@class lookout.UncommittedLine
---@field kind "uncommitted"

---What blame alone knows of a line (history_core.parse_blame).
---@alias lookout.BlameLine lookout.BlamedCommit | lookout.UncommittedLine

---The PR that brought a blamed commit into the default branch (history_core.choose_pr).
---@class lookout.BlamedPr
---@field kind "pr"
---@field pr lookout.PrRef
---@field commit lookout.Sha     the line's last commit

---The git directory a fugitive blame was made in, as shell/fugitive reads it (FR-051; AD-2): `raw` as
---fugitive names it, which a refusal quotes (v1's text), and `real` its real path (vim.uv.fs_realpath, or
---`raw` when that fails), which history_core.foreign_blame compares with the common directory. Built
---only by shell/fugitive.
---@class lookout.BlameDir
---@field raw string
---@field real string

---What a line of a fugitiveblame buffer names (history_core.parse_fugitive_blame_line): the commit as
---fugitive shows it (abbreviated), or git's zero id, a line no commit has yet.
---@alias lookout.FugitiveBlameLine
---| { kind: "commit", rev: string }
---| lookout.UncommittedLine

---What the blame key found on the cursor line of a fugitiveblame buffer (shell/fugitive.attach_blame).
---commit: the line's `rev`, and `dir`, the git directory fugitive blamed in (nil when fugitive cannot
---say); unreadable: the line does not say which commit holds it, `error` naming the line.
---@alias lookout.FugitiveBlamePick
---| { kind: "commit", rev: string, dir: lookout.BlameDir? }
---| lookout.UncommittedLine
---| { kind: "unreadable", error: lookout.Error }

---What `<leader>rb` shows for the cursor line (FR-060): the PR merged into the default branch that
---brought the line's last commit in, else that commit itself, else `uncommitted`. `o` in the float opens
---a review of the PR or of the commit; an `uncommitted` answer offers none.
---@alias lookout.BlameAnswer lookout.BlamedPr | lookout.BlameLine

-- Catch-up since the last look (US11) -----------------------------------------------------------------

---What one changed range of a catch-up holds, one group per first-parent commit of `from..to`: a merge
---commit that GitHub associates with a PR merged into the branch (its files: the merge against its first
---parent), or a commit pushed directly (its files: the commit against its parent). Groups run oldest
---first; files in path order.
---@alias lookout.MergedPrGroup lookout.PrGroup | lookout.DirectPushGroup

---@class lookout.PrGroup
---@field kind "pr"
---@field pr lookout.PrRef
---@field commit lookout.Sha          the commit that landed the PR on the branch
---@field files lookout.FileEntry[]

---@class lookout.DirectPushGroup
---@field kind "direct"
---@field commit lookout.Sha
---@field subject string              the commit's subject line
---@field files lookout.FileEntry[]

---One recent merge offered as a first catch-up's start point (FR-062), newest first. Choosing it starts
---the catch-up at the merge's first parent, so the chosen merge is the first change the catch-up shows.
---@class lookout.RecentMerge
---@field merge lookout.Sha        the merge commit on the branch's first-parent history
---@field from lookout.Sha         its first parent: the catch-up's `from` when this merge is chosen
---@field subject string           e.g. "Merge pull request #120 from lookout/login"
---@field at integer               commit time, epoch seconds

---A branch's last-look point: refs/lookout/last-look/<branch>, moved only by History:done (CAS).
---@alias lookout.LastLook
---| { kind: "never", branch: string }
---| { kind: "at", branch: string, sha: lookout.Sha }

---History.catch_up, which setup injects unchanged as lookout.TargetsPorts.catch_up (no module cycle).
---The request's `from` (`:Review since <rev>`, resolved) wins over the stored last-look point;
---without it, the stored point, or the user's choice among recent merges when there is none (FR-062).
---A dismissed choice answers local_failed{ op = "catch_up.start" } (the closed error set has no
---cancellation), and Review opens no tab.
---@alias lookout.CatchUpFn fun(request: lookout.CatchUpRequest, cb: lookout.Callback<lookout.SinceLastLookTarget>)

---What `:Review done` and `D` mark caught up: the catch-up tab's branch and the head it reviewed (the
---target's `to`, never a head that moved while the tab was open).
---@class lookout.CaughtUp
---@field branch string
---@field to lookout.Sha

-- Ports and the orchestrator ------------------------------------------------------------------------------

---History's subset of lookout.GhPort.
---@class lookout.HistoryGhPort
---@field commit_prs fun(sha: lookout.Sha, cb: lookout.Callback<lookout.PrRef[]>)

---History's subset of lookout.StorePort (CT-8): the commit-prs cache (FR-104), kept forever by commit.
---History puts only an answer naming a PR merged into the branch it asks about, because that PR never
---changes. GitHub's `{}` (a direct push, or a commit no PR has merged yet) and a still-open PR are asked
---again on the next lookup. A put joins the answer with the list stored for the commit
---(history_core.join_prs, in the adapter and in a test's fake alike), so a list first stored for one branch
---gains the PR merged into another.
---@class lookout.HistoryStorePort
---@field commit_prs_get fun(sha: lookout.Sha, cb: lookout.Callback<lookout.PrRef[]?>)   -- nil: never looked up
---@field commit_prs_put fun(sha: lookout.Sha, prs: lookout.PrRef[], cb: lookout.Callback<nil>)

---The first catch-up's start-point choice (FR-062): telescope when loaded, else vim.ui.select. Each entry
---shows the merge's subject. Answers nil when the user dismisses it.
---@class lookout.StartPicker
---@field choose fun(merges: lookout.RecentMerge[], on_choice: fun(merge: lookout.RecentMerge?))

---What History is built over (orchestrator/history.lua). `store` is the commit-prs cache; `git` reads
---HEAD and the last-look ref and moves it by CAS; every object read (blame, the catch-up's log and
---files) goes through the ObjectStore (AD-22).
---@class lookout.HistoryPorts
---@field git lookout.LocalGitPort
---@field gh lookout.HistoryGhPort
---@field store lookout.HistoryStorePort
---@field start_picker lookout.StartPicker
---@field notify lookout.NotifyFn
---@field log fun(line: string)         the Session's log: given each defect in a catch-up, with its traceback
---@field now fun(): integer
---@field default_branch fun(): string   Session:facts().default_branch, for blame's PR choice (choose_pr)
---@field config lookout.Config          generated.lockfiles marks a catch-up's generated files

---The History orchestrator: one per Session, built by History.new(objects: lookout.ObjectStore,
---ports: lookout.HistoryPorts). Every function returns at once and answers its callback exactly once,
---except a blame discarded as stale: one for a buffer the user left (buf_leave) or blamed again
---before it answered never answers and is never drawn (NFR-006; the plan's stale-work row).
---@class lookout.History
---@field blame fun(self: lookout.History, snapshot: lookout.BufferSnapshot, line: integer, cb: lookout.Callback<lookout.BlameAnswer>)   -- blame of HEAD with the buffer's lines; commit→PR from the cache, else gh.commit_prs (then cached)
---@field catch_up lookout.CatchUpFn   -- bound to this History: called `history.catch_up(request, cb)`, never with `:`
---@field last_look fun(self: lookout.History, branch: string, cb: lookout.Callback<lookout.LastLook>)
---@field done fun(self: lookout.History, caught_up: lookout.CaughtUp, cb: lookout.Callback<lookout.RefUpdate>)   -- CAS update-ref of refs/lookout/last-look/<branch> from the value it read
---@field buf_leave fun(self: lookout.History, bufnr: integer)   -- BufLeave: discards that buffer's running blame

-- Pure module signatures ---------------------------------------------------------------------------------

---core/history.lua
---@class lookout.HistoryCoreModule
---@field parse_blame fun(porcelain: lookout.BlamePorcelain): lookout.BlameLine?   -- nil: not blame porcelain
---@field parse_fugitive_blame_line fun(line: string): lookout.Result<lookout.FugitiveBlameLine>   -- err: local_failed{op = "blame"} naming the line
---@field join_prs fun(stored: lookout.PrRef[], newer: lookout.PrRef[]): lookout.PrRef[]   -- by number, the newer version winning
---@field choose_pr fun(prs: lookout.PrRef[], default_branch: string): lookout.PrRef?   -- the PR merged into default_branch; earliest merge wins
---@field group fun(commits: lookout.LogCommit[], prs_by_commit: table<lookout.Sha, lookout.PrRef[]>, files_by_commit: table<lookout.Sha, lookout.FileEntry[]>, branch: string): lookout.MergedPrGroup[]   -- commits newest first (git log); groups oldest first
---@field recent_merges fun(log: lookout.LogCommit[], limit: integer): lookout.RecentMerge[]   -- merge commits only, newest first
---@field foreign_blame fun(dir: lookout.BlameDir?, common_dir: string): lookout.Error?   -- nil: a blame of the repository whose common dir is common_dir
