---@meta
-- CT-4: review targets and repository choice (FR-010, FR-020 to FR-024, FR-076; AD-8, AD-14, AD-19,
-- AD-25, AD-27). Declarations only; frozen with tests/acceptance/target_spec.lua. No file requires this
-- module, and implementation files never redeclare these names.
--
-- Declared here once: the GitHub repository and the checkout's facts, the repository choice, `:Review`'s
-- parsed arguments (ReviewCommand, TargetRequest, RevArg), the PR as GitHub reports it (PrCore, PrDetail,
-- PrState, Actor, ChecksState), the review targets (ReviewTarget, one named class per variant), the pick
-- list, and the Targets collaborator with its ports.
-- Types named but declared elsewhere:
--   lookout.Result, lookout.Callback, lookout.QuietError (types/errors.lua, CT-10);
--   lookout.Sha, lookout.PrSummary, lookout.PrIndex, lookout.ObjectStore, lookout.LocalGitPort,
--     lookout.ForkParent (types/overlay.lua, CT-2);
--   lookout.ReviewTargetKind (types/review.lua, CT-5);
--   lookout.MergedPrGroup, lookout.CatchUpFn (types/history.lua, CT-9);
--   lookout.Config (core/config.lua).
-- LuaLS cannot check that the `kind` literals of lookout.ReviewTarget's variants are the literals of
-- lookout.ReviewTargetKind, nor that lookout.Byline (types/review.lua) has one variant per kind. The guard
-- is tests/acceptance/target_spec.lua's FR-020 kinds testcase, which reads both files and fails unless
-- all three name exactly FR-020's six kinds.

-- The GitHub boundary ------------------------------------------------------------------------------------
--
-- Every GraphQL read scoped to a repository (lookout.OverlayGhOperation's LookoutOpenPrs, and
-- LookoutPrDetail below) carries the chosen repository (lookout.RepoChoice's repo) as the variables
-- `owner` and `name`; FR-076's choice is observable in those variables alone.
--   * LookoutPrDetail: one PR, variables { owner, name, number }. The answer is GitHub's
--     data.repository.pullRequest { number, title, body, url, isDraft, isCrossRepository, state ("OPEN" |
--     "MERGED" | "CLOSED"), merged, mergedAt, mergedBy { login }, closed, closedAt, author { login },
--     viewerDidAuthor, baseRefName, baseRefOid, headRefName, headRefOid, updatedAt,
--     commits(last: 1) { nodes { commit { oid, statusCheckRollup { state } } } },
--     timelineItems(last: 1, itemTypes: CLOSED_EVENT) { nodes { actor { login }, createdAt } } }
--     (tests/fixtures/graphql/review/pr_detail.json). An unknown number answers errors[].type ==
--     "NOT_FOUND", which is pr_not_found{number}; any other failed read is
--     fetch_failed{ from = "github" }. Either opens nothing.
--   * The index node's review requests (FR-024): a PR requests the viewer's review when its
--     reviewRequests(first: 100) { nodes { requestedReviewer { __typename, ... on User { login } } } }
--     lists a User whose login is the viewer's. That is lookout.PrSummary.review_requested.
--   * The fork parent (FR-076) is `gh repo view --json parent`: { "parent": null } when origin is no
--     fork, else { "parent": { "name": <name>, "owner": { "login": <owner> } } } (lookout.ForkParent).
--     A failed read chooses no repository: no repository-scoped read runs and the failure is shown as
--     fetch_failed{ from = "github", op = "fork_parent" } (a background failure once per kind, FR-072;
--     on `:Review refresh` every time). The next refresh reads the parent again: origin is never
--     assumed in its place.

---@alias lookout.TargetGhOperation
---| "LookoutPrDetail"

-- The repository (FR-076, AD-14) ---------------------------------------------------------------------------

---A repository on github.com or a GitHub Enterprise host, parsed from a remote URL (https, ssh or
---scp-like `git@host:owner/name.git`), a fork parent or a `repos` setting. Built only by core/repo.lua.
---@class lookout.GitHubRepo
---@field host string   "github.com" or a GitHub Enterprise host
---@field owner string
---@field name string   without ".git"

---One configured remote, its URL as stored (`remote.<name>.url`, before any insteadOf rewrite).
---@class lookout.GitRemote
---@field name string
---@field url string

---A remote whose stored URL names a GitHub repository (core/repo.lua's github_remotes).
---@class lookout.GitHubRemote
---@field name string
---@field repo lookout.GitHubRepo

---A HEAD that names a commit: on a branch, or detached. A detached HEAD has no name, so no branch name
---(not even one spelled "HEAD") stands for it.
---@alias lookout.CommittedHead
---| { kind: "branch", name: string, oid: lookout.Sha }   -- on a branch with at least one commit
---| { kind: "detached", oid: lookout.Sha }

---Where HEAD is.
---@alias lookout.HeadState
---| lookout.CommittedHead
---| { kind: "unborn", name: string }                     -- on a branch with no commit yet

---What git alone reports about a checkout (shell/git.lua's facts). The repository choice needs the
---fork parent, a gh read, so it is not here: Session.for_dir adds it, giving lookout.RepoFacts.
---GitPort.facts and LocalGitPort.facts (types/overlay.lua, CT-2) answer this GitFacts.
---@class lookout.GitFacts
---@field toplevel string              the working tree's root, a real path
---@field common_dir string            the git common directory, shared by every worktree (a real path)
---@field head lookout.HeadState
---@field remotes lookout.GitRemote[]  every configured remote, in `git remote` order
---@field remote_heads table<string, string>  remote name -> the branch its tracking HEAD names (refs/remotes/<remote>/HEAD), when set

---A per-repository `repos` setting (FR-076), parsed by core/config.lua from `"remote-name"` or
---`"owner/name"`. Its key is the checkout's toplevel path or origin's `owner/name`.
---@alias lookout.RepoOverride
---| { kind: "remote", remote: string }               -- use this local remote's GitHub repository
---| { kind: "repo", owner: string, name: string }     -- use this repository (on origin's host)

---Object fetches through a local remote.
---@class lookout.RemoteFetch
---@field kind "remote"
---@field remote string

---Where object fetches for the chosen repository go: a local remote, or the repository's https URL when
---an override names a repository no local remote points at (AD-14).
---@alias lookout.FetchSource
---| lookout.RemoteFetch
---| { kind: "url", url: string }   -- https://<host>/<owner>/<name>.git, built from parsed parts

---The GitHub repository lookout talks to for a checkout (FR-076): every repository-scoped GraphQL read
---names `repo`, and every fetch goes to `fetch`. Keyed on why it was chosen (the health check shows the
---reason, FR-155). Only an override can send fetches to a URL: origin and a fork parent are chosen only
---through a local remote. Built only by core/repo.lua's choose.
---@alias lookout.RepoChoice
---| { reason: "origin", repo: lookout.GitHubRepo, fetch: lookout.RemoteFetch }        -- origin is no fork, or its parent has no local remote
---| { reason: "fork_parent", repo: lookout.GitHubRepo, fetch: lookout.RemoteFetch }   -- the local remote pointing at origin's fork parent
---| { reason: "override", repo: lookout.GitHubRepo, fetch: lookout.FetchSource }      -- a `repos` setting for this checkout

---A checkout's facts with its repository choice: what Session:facts() answers and ObjectStore.new takes.
---@class lookout.RepoFacts : lookout.GitFacts
---@field github lookout.RepoChoice
---@field default_branch string   the chosen repository's default branch (FR-021, FR-061)

-- `:Review` arguments (FR-022, AD-8) -----------------------------------------------------------------------

---A typed revision: a full object id, or anything else that may name a commit (other hex, or a ref name
---of [A-Za-z0-9._/-] not starting with "-"). A `short` one reaches git only through
---`rev-parse --verify --quiet --end-of-options <rev>^{commit}`, which resolves it to a Sha before any
---other use; an unresolvable one is local_failed{op = "resolve_rev"} naming it.
---@alias lookout.RevArg
---| { kind: "full", sha: lookout.Sha }
---| { kind: "short", rev: string }

---What a review is asked for; targets:resolve is total over it.
---@alias lookout.TargetRequest
---| { kind: "default" }                         -- `:Review`: core/target.lua's choose_default decides
---| { kind: "pr", number: integer }             -- `:Review 142`, `#142`, or a PR URL of the chosen repository
---| { kind: "commit", rev: lookout.RevArg }     -- `:Review <sha>`: 7 or more hex characters
---| { kind: "since", rev: lookout.RevArg? }     -- `:Review since [<rev>]`: no rev = the stored last-look point

---`:Review <args>`, parsed by core/target.lua (the trust boundary for these arguments). Anything that is
---not one of the accepted forms is `invalid`, a PR URL naming another repository included: it opens
---nothing, starts no process and shows `usage`, one line naming every accepted form (FR-022), e.g.
---`:Review [<number> | #<number> | <PR URL> | <commit SHA> | since [<rev>] | pick | worktree | refresh | close | done]`.
---An invalid argument is not a lookout.Error (AD-7).
---@alias lookout.ReviewCommand
---| { kind: "open", request: lookout.TargetRequest }
---| { kind: "pick" }       -- the open-PR picker (FR-024)
---| { kind: "worktree" }   -- reopen the current open-PR review in a private checkout (FR-040)
---| { kind: "refresh" }    -- session:refresh("manual")
---| { kind: "close" }      -- close the current review tab
---| { kind: "done" }       -- the current catch-up is caught up (FR-061)
---| { kind: "invalid", text: string, usage: string }   -- text: the arguments as typed

-- The PR as GitHub reports it (AD-19, AD-27) ------------------------------------------------------------------

---A GitHub account; GitHub answers null for a deleted account or an unknown merger.
---@alias lookout.Actor
---| { kind: "user", login: string }
---| { kind: "unknown" }

---The head commit's statusCheckRollup (AD-19): SUCCESS -> passing; FAILURE, ERROR -> failing; PENDING,
---EXPECTED, or a rollup on a commit other than headRefOid -> pending; null or anything else -> none.
---@alias lookout.ChecksState "passing" | "failing" | "pending" | "none"

---A PR's state on GitHub. A closed PR's closer and time are the last ClosedEvent's actor and createdAt.
---@alias lookout.PrState
---| { kind: "open" }
---| { kind: "merged", merged_by: lookout.Actor, merged_at: integer }   -- epoch seconds
---| { kind: "closed", closed_by: lookout.Actor, closed_at: integer }   -- closed without merging

---Everything about a PR that does not depend on its state. Base and head are read only from here,
---never copied into a target (AD-27).
---@class lookout.PrCore
---@field number integer
---@field id string?               GitHub's node id for the PR (`PR_...`), which addPullRequestReview takes as
---                                pullRequestId. LookoutOpenPrs and LookoutPrDetail request it; it is nil only
---                                in an answer that omits it. A submission of a PR without it is refused
---                                locally by submit.review_at (local_failed naming the missing id) before any
---                                GitHub call: the id is GitHub's to give, never lookout's to invent
---@field title string
---@field body string
---@field author lookout.Actor
---@field url string               the PR's GitHub URL (core/urls.lua builds links; this one is display only)
---@field is_draft boolean
---@field cross_repository boolean GitHub's isCrossRepository: the head branch is in another repository (a fork), so
---                                a local branch of the same name need not be it
---@field base_ref string          the base branch name (display only; never argv)
---@field base_oid lookout.Sha
---@field head_ref string          the head branch name (display and the current-branch match only; never argv)
---@field head_oid lookout.Sha
---@field viewer_is_author boolean
---@field checks lookout.ChecksState
---@field updated_at integer       epoch seconds

---core/gh_parse.lua's answer for LookoutPrDetail; core/target.lua's of_detail splits it into a target.
---@class lookout.PrDetail
---@field core lookout.PrCore
---@field state lookout.PrState

-- Review targets (FR-020, AD-27) ---------------------------------------------------------------------------------

---Whose checkout holds an open PR's head: the user's own branch, or lookout's private detached worktree
---under `<common>/lookout/worktrees/` (FR-040, `:Review worktree`). The byline shows `checked out` or
---`checked out · private` (lookout.Checkout, types/review.lua).
---@alias lookout.CheckoutOwner "user" | "private"

---How an open PR is reviewed (FR-020): a read-only snapshot of its objects, or its real files in `root`
---when its head is checked out. The divergence counts are commits only in the checkout and only on the
---PR's head.
---@alias lookout.PrMode
---| { kind: "snapshot" }
---| { kind: "checked_out", owner: lookout.CheckoutOwner, root: string, local_only: integer, pr_only: integer }

---An open PR. Only this target tracks a last-reviewed head (types/review.lua's ReviewedHead).
---@class lookout.OpenPrTarget
---@field kind "open_pr"
---@field pr lookout.PrCore
---@field mode lookout.PrMode

---A merged PR: read-only, Comment only (FR-023, FR-055).
---@class lookout.MergedPrTarget
---@field kind "merged_pr"
---@field pr lookout.PrCore
---@field merged_by lookout.Actor
---@field merged_at integer

---A PR closed without merging: read-only like a merged PR; its header says
---`closed without merging by <who> · <when>` and its threads are shown (FR-023).
---@class lookout.ClosedPrTarget
---@field kind "closed_pr"
---@field pr lookout.PrCore
---@field closed_by lookout.Actor
---@field closed_at integer

---A single commit (AS-057).
---@class lookout.CommitTarget
---@field kind "commit"
---@field sha lookout.Sha
---@field parent lookout.Sha?   the first parent (nil: a root commit)
---@field subject string
---@field message string        the whole message, subject included
---@field author string         the author's name as git records it

---A catch-up on a branch: from the last-look point (or `since <rev>`) to the head, grouped by merged PR
---(FR-061). Built only by History's catch_up (TargetsPorts.catch_up).
---@class lookout.SinceLastLookTarget
---@field kind "since_last_look"
---@field branch string         a named branch: a catch-up is never of a detached HEAD
---@field from lookout.Sha
---@field to lookout.Sha
---@field groups lookout.MergedPrGroup[]

---A branch without a PR (FR-064): its merge base with the base branch against the working state,
---uncommitted and unsaved edits included. `head` is the branch, or the detached HEAD, under review.
---@class lookout.BranchTarget
---@field kind "branch"
---@field head lookout.CommittedHead
---@field base_branch string
---@field merge_base lookout.Sha
---@field root string           the working tree the review's files are read from

---The three PR variants: built only by core/target.lua's of_detail, from the PR's state on GitHub.
---@alias lookout.PrTarget lookout.OpenPrTarget | lookout.MergedPrTarget | lookout.ClosedPrTarget

---Exactly the targets FR-020 names; `kind` is a lookout.ReviewTargetKind.
---@alias lookout.ReviewTarget
---| lookout.OpenPrTarget
---| lookout.MergedPrTarget
---| lookout.ClosedPrTarget
---| lookout.CommitTarget
---| lookout.SinceLastLookTarget
---| lookout.BranchTarget

---The commit each side of a ReviewTarget shows, by which sides are commits. Its diff runs from base to
---head, a PR's from their merge base.
---@alias lookout.TargetSides
---| { kind: "both", head: lookout.Sha, base: lookout.Sha }        -- a PR, a catch-up, a commit with a parent
---| { kind: "root", head: lookout.Sha, base: nil }               -- a root commit: nothing before it
---| { kind: "worktree", head: nil, base: lookout.Sha }           -- a branch: its merge base against the working tree

---What `:Review` with no argument reviews (FR-021), in this order: the open PR whose head branch is the
---current branch (the most recently updated when several are; a PR from another repository only when HEAD
---is its head commit, since a fork's branch may have the name of mine); else, on the default branch, a catch-up
---on it; else a branch review, a detached HEAD included. A branch with no commit yet has nothing to
---review: `:Review` opens nothing and shows local_failed{ op = "review.default" } naming the branch.
---@alias lookout.DefaultTarget
---| { kind: "open_pr", number: integer }
---| { kind: "since_last_look", branch: string }
---| { kind: "branch", head: lookout.CommittedHead, base_branch: string }
---| { kind: "unborn", branch: string }

-- The pick list (FR-010, FR-024) ---------------------------------------------------------------------------------

---The pick list's groups, in display order. A PR is `review_requested` when it requests the viewer's
---review (lookout.PrSummary.review_requested), else `mine` when the viewer authored it, else `rest`.
---Within a group, the most recently updated first.
---@alias lookout.PickOrder "review_requested" | "mine" | "rest"

---How many open PRs the index lists against how many are open (FR-010): lookout.PrIndex's two counts.
---@class lookout.OpenPrCount
---@field shown integer        min(total_open, config.max_prs)
---@field total_open integer

---What `:Review pick` shows. With no open PR, no picker opens and `:Review pick` shows one line,
---`no open PRs`. Otherwise every PR of the index in PickOrder, under the header hidden_line(count): the
---picker shows it as telescope's prompt title (else `lookout`) or as vim.ui.select's `prompt` (else
---none). Nothing is notified about hidden PRs either way (FR-010).
---@alias lookout.PickList
---| { kind: "none" }
---| { kind: "prs", prs: lookout.PrSummary[], count: lookout.OpenPrCount }   -- prs: never empty

-- Targets (AD-25) -------------------------------------------------------------------------------------------------

---The gh reads Targets uses.
---@class lookout.TargetsGhPort
---@field pr fun(number: integer, cb: lookout.Callback<lookout.PrDetail>)   pr_not_found for an unknown number
---@field viewer fun(cb: lookout.Callback<string>)                          the viewer's login

---What History's published catch_up is asked: a branch, from a resolved revision or (nil) its stored
---last-look point, a start the user picks among recent merges on first use (FR-062).
---@class lookout.CatchUpRequest
---@field branch string
---@field from lookout.Sha?

---What the default target reads from the Session that owns this Targets (FR-021): the chosen
---repository's default branch, and the open PRs its index lists. open_prs answers {} when the index
---holds none (empty, failing or off), so `:Review` falls to a catch-up or a branch review; Review refreshes
---the index first, and says when it could not be read. Setup binds both to that Session.
---@class lookout.TargetsSessionPort
---@field default_branch fun(): string           Session:facts().default_branch
---@field open_prs fun(): lookout.PrSummary[]    the PRs of Session:index_state()'s index, or {}

---@class lookout.TargetsPorts
---@field gh lookout.TargetsGhPort
---@field git lookout.LocalGitPort
---@field session lookout.TargetsSessionPort   the default target's inputs
---@field catch_up lookout.CatchUpFn   History's, injected (AD-1, Phase 7)
---@field log fun(line: string)        the Session's log: given each defect, with its traceback
---@field config lookout.Config

---A target, and what keeps its objects: `release` lets go of the pin its resolution took, if it took one.
---@class lookout.ResolvedTarget
---@field target lookout.ReviewTarget
---@field release lookout.Lease

---Resolves a request to its target and draws nothing (AD-25). PR requests: gh.pr, of_detail,
---objects:fetch_pr, objects:pin (merged and closed: objects:drop_reviewed); an unknown PR answers
---pr_not_found. Commits: a `short` RevArg through git.resolve_rev. Catch-ups through catch_up. Branches:
---the merge base with the default branch and the working-tree root. The default: HEAD and the
---working-tree root from git.facts, then core/target.lua's choose_default over session.default_branch()
---and session.open_prs(); an unborn branch answers local_failed{ op = "review.default" } naming it.
---@class lookout.Targets
---@field resolve fun(self: lookout.Targets, request: lookout.TargetRequest, cb: lookout.Callback<lookout.ResolvedTarget>)

-- Module signatures ---------------------------------------------------------------------------------------------

---orchestrator/targets.lua
---@class lookout.TargetsModule
---@field new fun(objects: lookout.ObjectStore, ports: lookout.TargetsPorts): lookout.Targets

---core/target.lua (pure)
---@class lookout.TargetCoreModule
---@field parse fun(args: string, repo: lookout.GitHubRepo?): lookout.ReviewCommand                -- "#N" or 1 to 6 digits -> pr; a PR URL of `repo` (nil, none chosen: of any repository) -> pr; 7+ hex -> commit
---@field choose_default fun(head: lookout.HeadState, default_branch: string, open_prs: lookout.PrSummary[]): lookout.DefaultTarget
---@field of_detail fun(d: lookout.PrDetail, mode: lookout.PrMode?): lookout.PrTarget             -- the variant follows d.state; mode is used for an open PR only (nil: snapshot)
---@field is_pr fun(t: lookout.ReviewTarget): boolean
---@field side_commits fun(t: lookout.ReviewTarget): lookout.TargetSides
---@field diff_key fun(t: lookout.ReviewTarget): string?                                        -- nil without a commit on both sides
---@field tip fun(t: lookout.ReviewTarget): lookout.Sha
---@field pick_list fun(index: lookout.PrIndex): lookout.PickList
---@field hidden_line fun(count: lookout.OpenPrCount): string?                                    -- the one renderer of `showing <shown> of <total_open> open PRs`, nil unless total_open > shown; the pick header and health.lua (FR-155) both show it

---core/repo.lua (pure)
---@class lookout.RepoCoreModule
---@field parse_url fun(url: string): lookout.GitHubRepo?                                           -- nil: not a GitHub repository URL
---@field github_remotes fun(remotes: lookout.GitRemote[]): lookout.GitHubRemote[]
---@field choose fun(facts: lookout.GitFacts, parent: lookout.ForkParent?, override: lookout.RepoOverride?): lookout.Result<lookout.RepoChoice>   -- FR-076: override, else the fork parent's local remote, else origin; no_github_remote when none applies
---@field override_for fun(repos: table<string, string>, facts: lookout.GitFacts): lookout.Result<lookout.RepoOverride?>
---@field review_key fun(target: lookout.ReviewTarget): lookout.ReviewKey
---@field key_string fun(key: lookout.ReviewKey): string
---@field repo_key fun(repo: lookout.GitHubRepo): string
