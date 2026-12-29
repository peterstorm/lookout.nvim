---@meta
-- CT-2: the overlay's cross-module types (declarations only; frozen with tests/acceptance/overlay_spec.lua).
--
-- Declared here once and never redeclared by an implementation file: the PR index and its freshness
-- (LC-2, AD-18), the overlay model, buffer snapshots, peek and picker models, the git and gh ports, the
-- ObjectStore (AD-22, AD-23), the HunkCache, the Session and the ports Overlay is built over.
-- Types named but declared elsewhere:
--   lookout.Result, lookout.Callback, lookout.Error, lookout.LoudError, lookout.QuietError, lookout.NotifyFn,
--     lookout.BackgroundFn, lookout.Token (types/errors.lua, CT-10);
--   lookout.LineRange, lookout.FileDiff, lookout.FileStatus, lookout.Mapping (types/mapping.lua, CT-1);
--   lookout.Actor, lookout.RepoFacts, lookout.PrDetail (types/target.lua, CT-4);
--   lookout.Thread, lookout.ThreadComment (types/comments.lua, CT-6);
--   lookout.ReviewSummary, lookout.SubmitPlan (types/submit.lua, CT-7);
--   lookout.PrRef (types/history.lua, CT-9);
--   lookout.Config (core/config.lua); lookout.LogPort (shell/ports.lua).

---A full object id: 40 (SHA-1) or 64 (SHA-256) lowercase hex characters, built only by core/path.lua.
---@alias lookout.Sha string

---A repository-relative path, built only by core/path.lua (no leading "/", no "..", no control characters).
---@alias lookout.RepoPath string

-- What the overlay shows on screen ----------------------------------------------------------------------
--
-- Signs, labels and events are the overlay's observable surface (AD-15): the acceptance specs read them
-- and nothing else.
--   * Every extmark the overlay draws lives in a namespace whose name starts with "lookout".
--   * A mark is an extmark whose sign_hl_group is lookout.OverlaySignHl: "LookoutOverlay" .. kind .. style,
--     one per (line, PR). setup defines all nine groups, with three pairwise-distinct definitions per kind
--     (FR-003: open, draft drawn dimmer, mine).
--   * A label is the virt_text of an overlay extmark (chunks through safe_buf): one per region
--     (lookout.OverlayRegion), on the region's first line. Regions never overlap, so a line carries at
--     most one label (FR-004).
--   * User autocmds (lookout.OverlayUserEvent): LookoutOverlayChanged with data { bufnr } after every
--     draw or clear of a buffer; LookoutRefreshed after every refresh outcome.

---@alias lookout.OverlayMarkKind
---| "exact"   -- the PR's lines are unchanged locally
---| "nearby"  -- rewritten locally: dimmed, on the replacement region
---| "insert"  -- a pure addition, marked on the line it follows

---@alias lookout.OverlayStyle
---| "open"  -- a ready PR by someone else
---| "draft" -- a draft PR (dimmer)
---| "mine"  -- a PR the viewer authored

---@alias lookout.OverlaySignHl
---| "LookoutOverlayExactOpen"
---| "LookoutOverlayExactDraft"
---| "LookoutOverlayExactMine"
---| "LookoutOverlayNearbyOpen"
---| "LookoutOverlayNearbyDraft"
---| "LookoutOverlayNearbyMine"
---| "LookoutOverlayInsertOpen"
---| "LookoutOverlayInsertDraft"
---| "LookoutOverlayInsertMine"

---@alias lookout.OverlayUserEvent
---| "LookoutOverlayChanged" -- data: { bufnr: integer }
---| "LookoutRefreshed"

-- The GitHub boundary -------------------------------------------------------------------------------------
--
-- GraphQL calls are `gh api graphql --input -` with one JSON body { query, variables, operationName }
-- (AD-8); the stand-in gh answers by operationName, so these names are part of the contract.
--   * LookoutOpenPrs: the open-PR index, paged by the cursor variable `after`. The answer is GitHub's
--     data.repository.pullRequests { totalCount, pageInfo { hasNextPage, endCursor }, nodes }, each node
--     { number, title, url, isDraft, isCrossRepository, author { login }, headRefName, headRefOid,
--     baseRefName, baseRefOid, updatedAt, viewerDidAuthor, files { totalCount, pageInfo, nodes { path, additions, deletions,
--     changeType } } }. A RENAMED file names only its new path, as GitHub does.
--   * LookoutViewer: data.viewer.login.
--   * A rate-limited GraphQL call exits non-zero with errors[].type == "RATE_LIMITED" in its JSON answer;
--     its reset time (rate_limited.reset_at) is `gh api rate_limit`'s resources.graphql.reset (epoch s).

---@alias lookout.OverlayGhOperation
---| "LookoutOpenPrs"
---| "LookoutViewer"

-- The PR index (AD-18, LC-2) --------------------------------------------------------------------------------

---@class lookout.PrFile
---@field path lookout.RepoPath           the path on the PR's head
---@field previous_path lookout.RepoPath? the path before the PR renamed the file (FR-001); GitHub's index never names it, so it is nil there
---@field renamed boolean?             GitHub's changeType RENAMED: `path` is the new head path and the old one is found by git's rename detection (HunkCache)
---@field additions integer
---@field deletions integer

---@class lookout.PrSummary
---@field number integer
---@field title string
---@field author lookout.Actor
---@field is_draft boolean
---@field cross_repository boolean GitHub's isCrossRepository: the head branch is in another repository (a fork), so a local branch of the same name need not be it
---@field head_ref string          the PR's branch name (display and FR-006's comparison only; never argv)
---@field head_oid lookout.Sha
---@field base_ref string
---@field updated_at integer       epoch seconds
---@field review_requested boolean
---@field viewer_is_author boolean FR-003's "mine"
---@field files lookout.PrFile[]
---@field files_truncated boolean  more files than one page: the overlay lists them with git after the fetch

---@class lookout.PrIndex
---@field prs lookout.PrSummary[]  the `shown` most recently updated open PRs (FR-010)
---@field total_open integer
---@field shown integer            min(total_open, config.max_prs)

---@alias lookout.IndexStateKind "empty" | "fresh" | "stale" | "failing" | "off"

---@alias lookout.IndexState
---| { kind: "empty" }
---| { kind: "fresh", index: lookout.PrIndex, at: integer, tried_at: integer }
---| { kind: "stale", index: lookout.PrIndex, at: integer, tried_at: integer, error: lookout.LoudError }
---| { kind: "failing", tried_at: integer, error: lookout.LoudError }
---| { kind: "off", reason: lookout.QuietError }

---@alias lookout.IndexEventKind "succeed" | "fail" | "switch_off" | "reset"

---@alias lookout.IndexEvent
---| { kind: "succeed", index: lookout.PrIndex, at: integer }
---| { kind: "fail", error: lookout.LoudError, at: integer }
---| { kind: "switch_off", reason: lookout.QuietError }
---| { kind: "reset" }

---@alias lookout.IndexTransition
---| { ok: true, state: lookout.IndexState }
---| { ok: false, illegal: { from: lookout.IndexStateKind, event: lookout.IndexEventKind, cause: string? } }  cause: why an event outside LC-2's contract (a fail with no error, an error outside the closed set) was refused

---@alias lookout.RefreshReason "focus" | "enter" | "manual"

---@alias lookout.RefreshDecision
---| { kind: "go", reset: boolean }
---| { kind: "skip" }
---| { kind: "gated", reset_at: integer }

-- The overlay model --------------------------------------------------------------------------------------------

---@class lookout.BufferSnapshot
---@field bufnr integer
---@field path lookout.RepoPath?  nil: not a file of a repository
---@field lines string[]          the buffer's lines, unsaved edits included
---@field changedtick integer

---@class lookout.OverlayMark
---@field line integer  1-based buffer line
---@field kind lookout.OverlayMarkKind
---@field pr integer
---@field style lookout.OverlayStyle

---@class lookout.OverlayLabel
---@field line integer  the first line of its region
---@field text string   "#142 alice · refactor auth" | "#160 adds 12 lines", plus " +N" when N more PRs share the line
---@field pr integer    the PR the text names

---@class lookout.OverlayRegion
---@field first integer
---@field last integer
---@field prs integer[]  every PR whose mapped range covers the region, label PR first

---@class lookout.Overlay
---@field marks lookout.OverlayMark[]
---@field labels lookout.OverlayLabel[]  one per region, on its first line, so at most one per line (FR-004)
---@field regions lookout.OverlayRegion[]  pairwise disjoint

---The peek float's model for one PR on a line (AS-012, AS-013).
---@class lookout.Peek
---@field pr lookout.PrSummary
---@field index integer   1-based position among the PRs on the line
---@field count integer   how many PRs are on the line
---@field title string    "#142 refactor auth · alice · 2d ago"
---@field diff string[]   the PR's version of the hunk diffed against the current lines
---@field url string      the PR's GitHub URL (core/urls.lua)
---@field line integer    the line `o` opens the review at

---@class lookout.PickerEntry
---@field pr lookout.PrSummary
---@field text string      "#n title · author · updated · +a −d"
---@field preview string[] precomputed (AD-11)

---@class lookout.PickerPort
---@field pick fun(entries: lookout.PickerEntry[], opts: { header: string? }, on_choice: fun(entry: lookout.PickerEntry?))

-- git (AD-22) ----------------------------------------------------------------------------------------------------
-- Every method answers its lookout.Callback<T> exactly once with a lookout.Result<T>; none raises. `T` is the
-- success payload; `nil` marks a method whose success carries nothing.

---One refspec of a fetch: the object to fetch and the ref under refs/lookout/ it lands in.
---@class lookout.FetchSpec
---@field oid lookout.Sha
---@field ref string

---update_ref's compare-and-swap outcome (AD-14): moved, or not moved because the ref was at `now`.
---@alias lookout.RefUpdate
---| { moved: true }
---| { moved: false, now: lookout.Sha? }  -- now: the ref's value when it was not `old` (nil: absent)

---@class lookout.RefEntry
---@field ref string
---@field oid lookout.Sha

---One changed file between two commits, or a commit and the working tree (`git diff --raw --no-abbrev -z --find-renames --find-copies`).
---@class lookout.FileChange
---@field path lookout.RepoPath
---@field previous_path lookout.RepoPath?  set for "R" and "C"
---@field status lookout.FileStatus
---@field blob lookout.Sha?  the file's blob at `head`, as git's raw diff names it; nil for a deleted file and for a working-tree head (git names no blob for an unhashed file)

---Which commits log lists; every field is optional, so `{}` lists the whole range.
---@class lookout.LogOpts
---@field first_parent boolean?  follow only first parents (a catch-up over the default branch)
---@field max_count integer?     at most this many commits, newest first

---One commit of a range, newest first.
---@class lookout.LogCommit
---@field sha lookout.Sha
---@field parents lookout.Sha[]  more than one: a merge commit
---@field subject string         the first line of the message
---@field body string            the message after the subject, as git's %b prints it ("" when none)
---@field author string          the author's name as git records it
---@field at integer             commit time, epoch seconds

---`git blame --porcelain` output for one line, as git printed it; core/history.lua parses it
---(history_core.parse_blame).
---@alias lookout.BlamePorcelain string[]

---@class lookout.WorktreeEntry
---@field dir string
---@field head lookout.Sha?   nil: no commit checked out
---@field prunable boolean    git still lists it, but its work tree is gone from the disk

---What a private worktree holds beside its commit: nothing; only files git ignores; or changes or untracked
---files, whatever else.
---@alias lookout.WorktreeState "clean" | "ignored" | "changed"

---The full git adapter (shell/git.lua). Only the ObjectStore and shell/ports.lua hold one.
---@class lookout.GitPort
---@field facts fun(cb: lookout.Callback<lookout.GitFacts>)  what git alone reports; Session.for_dir adds the repository choice
---@field fetch fun(remote: string, specs: lookout.FetchSpec[], cb: lookout.Callback<nil>)
---@field delete_ref fun(ref: string, old: lookout.Sha, cb: lookout.Callback<nil>)
---@field update_ref fun(ref: string, new: lookout.Sha, old: lookout.Sha?, cb: lookout.Callback<lookout.RefUpdate>)
---@field read_ref fun(ref: string, cb: lookout.Callback<lookout.Sha?>)
---@field resolve_rev fun(rev: string, cb: lookout.Callback<lookout.Sha>)
---@field list_refs fun(prefix: string, cb: lookout.Callback<lookout.RefEntry[]>)
---@field merge_base fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<lookout.Sha>)
---@field diff fun(base: lookout.Sha, head: lookout.Sha?, paths: lookout.RepoPath[], context: 0|3, cb: lookout.Callback<lookout.FileDiff[]>)
---@field diff_files fun(base: lookout.Sha, head: lookout.Sha?, cb: lookout.Callback<lookout.FileChange[]>)
---@field show fun(rev: lookout.Sha, path: lookout.RepoPath, cb: lookout.Callback<string[]>)
---@field rev_list_count fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<integer>)
---@field is_ancestor fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<boolean>)
---@field log fun(range: string, opts: lookout.LogOpts, cb: lookout.Callback<lookout.LogCommit[]>)
---@field blame_line fun(rev: lookout.Sha?, path: lookout.RepoPath, line: integer, with_contents: string[]?, cb: lookout.Callback<lookout.BlamePorcelain>)
---@field check_attr fun(source: lookout.Sha, paths: lookout.RepoPath[], cb: lookout.Callback<table<lookout.RepoPath, boolean>>)
---@field worktree_add fun(dir: string, oid: lookout.Sha, cb: lookout.Callback<nil>)
---@field worktree_remove fun(dir: string, cb: lookout.Callback<nil>)
---@field worktree_list fun(cb: lookout.Callback<lookout.WorktreeEntry[]>)
---@field worktree_state fun(dir: string, cb: lookout.Callback<lookout.WorktreeState>)
---@field on_a_ref fun(oid: lookout.Sha, cb: lookout.Callback<boolean>)   whether a branch, a tag, a remote-tracking or a lookout ref holds the commit
---@field hash_object fun(text: string, cb: lookout.Callback<lookout.Sha>)

---Every module but the ObjectStore: no commit, tree or blob content and no fetch (AD-22).
---@class lookout.LocalGitPort
---@field facts fun(cb: lookout.Callback<lookout.GitFacts>)  what git alone reports; Session.for_dir adds the repository choice
---@field delete_ref fun(ref: string, old: lookout.Sha, cb: lookout.Callback<nil>)
---@field read_ref fun(ref: string, cb: lookout.Callback<lookout.Sha?>)
---@field resolve_rev fun(rev: string, cb: lookout.Callback<lookout.Sha>)
---@field update_ref fun(ref: string, new: lookout.Sha, old: lookout.Sha?, cb: lookout.Callback<lookout.RefUpdate>)
---@field worktree_add fun(dir: string, oid: lookout.Sha, cb: lookout.Callback<nil>)
---@field worktree_remove fun(dir: string, cb: lookout.Callback<nil>)
---@field worktree_list fun(cb: lookout.Callback<lookout.WorktreeEntry[]>)
---@field worktree_state fun(dir: string, cb: lookout.Callback<lookout.WorktreeState>)
---@field on_a_ref fun(oid: lookout.Sha, cb: lookout.Callback<boolean>)   whether a branch, a tag, a remote-tracking or a lookout ref holds the commit
---@field hash_object fun(text: string, cb: lookout.Callback<lookout.Sha>)

-- gh ---------------------------------------------------------------------------------------------------------------

---What `gh auth status` reports for the host.
---@class lookout.GhAuth
---@field host string
---@field login string?  nil: gh knows the host but no login for it

---The GitHub repository a fork was made from (`gh repo view --json parent`).
---@class lookout.ForkParent
---@field owner string
---@field name string

---The gh adapter (shell/gh.lua); each orchestrator declares the subset it uses as its own port class
---(lookout.SessionGhPort for the Session).
---@class lookout.GhPort
---@field viewer fun(cb: lookout.Callback<string>)                                         the viewer's login
---@field auth_status fun(cb: lookout.Callback<lookout.GhAuth>)
---@field fork_parent fun(cb: lookout.Callback<lookout.ForkParent?>)                        nil: not a fork
---@field open_prs fun(max_prs: integer, cb: lookout.Callback<lookout.PrIndex>)
---@field pr fun(number: integer, cb: lookout.Callback<lookout.PrDetail>)
---@field threads fun(number: integer, cb: lookout.Callback<lookout.ReadThreads>)
---@field my_reviews fun(number: integer, login: string, cb: lookout.Callback<lookout.MyReviews>)
---@field commit_prs fun(sha: lookout.Sha, cb: lookout.Callback<lookout.PrRef[]>)
---@field reply fun(thread_id: string, body: string, cb: lookout.Callback<lookout.ThreadComment>)  the posted comment
---@field set_resolved fun(thread_id: string, resolved: boolean, cb: lookout.Callback<boolean>)     GitHub's resolved state after the call
---@field submit_review fun(plan: lookout.SubmitPlan, cb: lookout.Callback<lookout.ReviewSummary>)  the review GitHub created

---The Session's subset of GhPort: repository facts, the viewer and the open-PR index.
---@class lookout.SessionGhPort
---@field viewer fun(cb: lookout.Callback<string>)
---@field auth_status fun(cb: lookout.Callback<lookout.GhAuth>)
---@field fork_parent fun(cb: lookout.Callback<lookout.ForkParent?>)
---@field open_prs fun(max_prs: integer, cb: lookout.Callback<lookout.PrIndex>)

-- The ObjectStore (AD-22, AD-23) --------------------------------------------------------------------------------

---Never empty: built only by core/object_need.lua (AD-27).
---@alias lookout.ObjectNeed
---| { kind: "pr", pr: integer }
---| { kind: "oids", oids: lookout.Sha[] }                 -- non-empty
---| { kind: "pr_oids", pr: integer, oids: lookout.Sha[] } -- non-empty

---GitPort's object reads, each run through objects:read_objects (FR-074: one refetch on object_missing).
---@class lookout.ObjectReads
---@field show fun(rev: lookout.Sha, path: lookout.RepoPath, cb: lookout.Callback<string[]>)
---@field diff fun(base: lookout.Sha, head: lookout.Sha?, paths: lookout.RepoPath[], context: 0|3, cb: lookout.Callback<lookout.FileDiff[]>)
---@field diff_files fun(base: lookout.Sha, head: lookout.Sha?, cb: lookout.Callback<lookout.FileChange[]>)
---@field log fun(range: string, opts: lookout.LogOpts, cb: lookout.Callback<lookout.LogCommit[]>)
---@field merge_base fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<lookout.Sha>)
---@field rev_list_count fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<integer>)
---@field is_ancestor fun(a: lookout.Sha, b: lookout.Sha, cb: lookout.Callback<boolean>)
---@field check_attr fun(source: lookout.Sha, paths: lookout.RepoPath[], cb: lookout.Callback<table<lookout.RepoPath, boolean>>)
---@field blame_line fun(rev: lookout.Sha?, path: lookout.RepoPath, line: integer, with_contents: string[]?, cb: lookout.Callback<lookout.BlamePorcelain>)

---What open review tabs hold: PRs, whose refs, recorded OIDs and private checkout then stay, and OIDs, whose
---refs do. A count of holds each; absent: none. A PR is named by its pr ref (core/refs), which says of which
---GitHub repository: the worktrees of one clone may each have chosen another.
---@class lookout.Retained
---@field prs table<string, integer>
---@field oids table<lookout.Sha, integer>

---Turns taken one at a time (async.lane): `start` runs when its turn comes and calls `done` once when it is over.
---@alias lookout.Lane fun(start: fun(done: fun()))

---What the Sessions of one repository's worktrees share, since they share its git common directory (ADR-0032).
---Built by shell/ports.repo_share; setup's registry keeps one per common directory.
---@class lookout.RepoShare
---@field retained lookout.Retained   what any worktree's review tabs hold
---@field fetches lookout.Lane        one git fetch at a time, so no two contend for a ref lock
---@field checkouts lookout.Lane      one Checkouts operation at a time, so none races another over a directory

---@class lookout.ObjectStorePorts
---@field git lookout.GitPort
---@field shared lookout.RepoShare
---@field background lookout.BackgroundFn
---@field log fun(line: string)

---A failure already logged and put before the user (passed to `background`, or a defect surfaced): whoever
---is answered it only reacts to it. A plain lookout.Err is still to be shown.
---@class lookout.ShownErr : lookout.Err
---@field shown true

---What `pin` answers: called, it lets go of that pin. Called again it changes nothing.
---@alias lookout.Lease fun()

---@class lookout.ObjectStore
---@field fetch_pr fun(self: lookout.ObjectStore, pr: integer, oids: { head: lookout.Sha, base: lookout.Sha? }, cb: lookout.Callback<nil>)
---@field sync_heads fun(self: lookout.ObjectStore, changed: { pr: integer, head: lookout.Sha }[], cb: fun(r: lookout.Result<nil> | lookout.ShownErr))  a plain Err is logged and the caller's to show; a ShownErr is a git fetch that raised
---@field read_objects fun(self: lookout.ObjectStore, need: lookout.ObjectNeed, read: fun(cb: lookout.Callback<any>), cb: lookout.Callback<any>)  answers what `read` answers; a failure is only logged: the caller shows it
---@field reads fun(self: lookout.ObjectStore, need: lookout.ObjectNeed): lookout.ObjectReads
---@field pin fun(self: lookout.ObjectStore, need: lookout.ObjectNeed): lookout.Lease
---@field pinned fun(self: lookout.ObjectStore, pr: integer): boolean
---@field prune fun(self: lookout.ObjectStore, index: lookout.PrIndex, cb: fun(r: lookout.Result<nil> | lookout.ShownErr))
---@field drop_reviewed fun(self: lookout.ObjectStore, pr: integer, cb: fun(r: lookout.Result<nil> | lookout.ShownErr))

-- The Session and its HunkCache (AD-1, AD-18) --------------------------------------------------------------------

---What Session.for_dir is built over.
---@class lookout.SessionPorts
---@field git lookout.GitPort      reaches only the ObjectStore (the Session keeps only its facts reader)
---@field shared lookout.RepoShare   handed to the ObjectStore
---@field gh lookout.SessionGhPort
---@field now fun(): integer       os.time, looked up at call time
---@field notify lookout.NotifyFn
---@field background lookout.BackgroundFn
---@field log lookout.LogPort
---@field config lookout.Config

---What ports.session_ports(config) builds: SessionPorts whose gh is the full adapter, so setup can hand
---each other orchestrator its own gh subset. Session.for_dir takes it as lookout.SessionPorts.
---@class lookout.SetupPorts : lookout.SessionPorts
---@field gh lookout.GhPort

---Where a Session's repository choice stands (FR-076). Session:choice() answers it at any time.
---@alias lookout.SessionChoice
---| { kind: "pending" }                             -- for_dir has not answered yet
---| { kind: "chosen", facts: lookout.RepoFacts }   -- what facts() answers; objects() answers too
---| { kind: "failed", error: lookout.Error }       -- the last choice failed (or raised) and none is chosen; the next refresh that goes chooses again

---@class lookout.Session
---@field choice fun(self: lookout.Session): lookout.SessionChoice   total: never raises
---@field facts fun(self: lookout.Session): lookout.RepoFacts         raises before a repository is chosen
---@field index_state fun(self: lookout.Session): lookout.IndexState
---@field objects fun(self: lookout.Session): lookout.ObjectStore     raises before a repository is chosen; a read's failure is its asker's to show
---@field refresh fun(self: lookout.Session, reason: lookout.RefreshReason, cb: lookout.Callback<lookout.IndexState>?)  returns at once; joins a running refresh; answers the state it left
---@field on_refreshed fun(self: lookout.Session, fn: fun(state: lookout.IndexState)): fun()       returns unsubscribe

---One PR's hunks in one file, between merge-base(HEAD, PR head) and the PR head.
---@class lookout.PrHunks
---@field merge_base lookout.Sha
---@field diff lookout.FileDiff
---@field base_lines string[]  the file at the merge base (the old side drift runs from)

---@class lookout.HunkCache
---@field hunks fun(self: lookout.HunkCache, pr: lookout.PrSummary, path: lookout.RepoPath, cb: lookout.Callback<lookout.PrHunks>)  cached by (HEAD, PR head, path); a `path` the PR renamed away is diffed against its new head path, found by git's rename detection over the PR (memoized per PR head)

-- The Overlay orchestrator (orchestrator/overlay.lua) --------------------------------------------------------------

---@class lookout.OverlayView
---@field draw fun(bufnr: integer, ov: lookout.Overlay, opts: { virt_text: boolean })
---@field clear fun(bufnr: integer)

---@class lookout.OverlayPorts
---@field view lookout.OverlayView
---@field snapshot fun(bufnr: integer): lookout.BufferSnapshot?
---@field config lookout.Config
---@field now fun(): integer        epoch seconds, looked up at call time (peek titles, picker ages, the stale status)
---@field labels fun(): boolean      whether labels (virt_text) show, looked up at every draw: the one labels state, owned by
---                                   the wiring and shared by every Overlay (FR-005); config.virt_text only seeds it
---@field log fun(line: string)      the Session's log: every failed read of a PR's hunks, with its reason, and each defect, with its traceback
---@field background lookout.BackgroundFn  told a failed read that leaves a PR out of the overlay, and every object_missing

---What an Overlay knows of the open PRs' changes in a buffer: whether finding none means there is none
---(core/overlay.nothing_found says it).
---@alias lookout.OverlayKnowledge
---| { kind: "off", reason: lookout.QuietError }        -- the overlay is off for the repository
---| { kind: "no_index", error: lookout.LoudError }     -- the open PRs could not be read
---| { kind: "no_file" }                                -- the buffer is no file of the repository
---| { kind: "not_read" }                               -- the index, or the file's changes in its PRs, are still to be read
---| { kind: "read", index: lookout.IndexState, unread: lookout.UnreadPr[] }   -- index: a fresh or a stale one

---A PR whose changes in the buffer's file could not be read at its last load.
---@class lookout.UnreadPr
---@field pr integer
---@field error lookout.Error

---Every method returns at once; work for a left buffer is discarded by its lookout.Token (NFR-006).
---@class lookout.OverlayOrchestrator
---@field buf_enter fun(self: lookout.OverlayOrchestrator, bufnr: integer)
---@field buf_changed fun(self: lookout.OverlayOrchestrator, bufnr: integer)   debounced by the caller; drift only, no git or gh
---@field buf_leave fun(self: lookout.OverlayOrchestrator, bufnr: integer)
---@field labels_changed fun(self: lookout.OverlayOrchestrator)   redraws every loaded buffer with ports.labels() (FR-005)
---@field status fun(self: lookout.OverlayOrchestrator, bufnr: integer): string   "⎇ 3 PRs" | "⎇ 3 PRs · stale 9m" | ""
---@field knowledge fun(self: lookout.OverlayOrchestrator, bufnr: integer): lookout.OverlayKnowledge   what an empty prs_at or touching means
---@field prs_at fun(self: lookout.OverlayOrchestrator, bufnr: integer, line: integer): lookout.PrSummary[]
---@field peek fun(self: lookout.OverlayOrchestrator, bufnr: integer, line: integer, i: integer): lookout.Peek?
---@field touching fun(self: lookout.OverlayOrchestrator, bufnr: integer): lookout.PickerEntry[]
