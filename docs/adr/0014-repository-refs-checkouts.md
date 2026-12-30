# ADR-0014: Which repository, which refs, which checkouts

## Status
Accepted (2026-12-14). Amended 2026-12-27: a private checkout holding files git ignores is kept, and so is one with unsaved edits in another Neovim.

## Context
lookout runs inside the user's own checkout, and it must not change anything the user owns. FR-070 and NFR-011 forbid touching branches, tags, the index, the stash or the working tree. Even so, lookout needs PR heads, PR bases and old reviewed heads present locally, and some reviews need a real checkout to edit. Three questions follow, and every module that reads objects or writes git state depends on the answers.

- **Which repository?** In a fork workflow, `origin` is the user's fork, but the PRs that matter are on the upstream repository. FR-076 says to use the repository `origin` was forked from when the checkout has a remote for it, and otherwise `origin`. A per-repository setting overrides that choice.
- **Which refs?** PR heads move on force-push. Bases are GitHub branch names, which must never reach argv (ADR-0008). Refs that are never deleted pile up, and refs deleted carelessly can race another Neovim or a review tab that still uses them. FR-103 requires that a refresh downloads only heads that changed and removes content for PRs that are no longer open.
- **Which checkouts?** `:Review worktree` needs an editable tree without switching the user's branch. FR-106 says the private checkout of a closed PR is removed automatically, but never if it holds uncommitted changes.

The diff range also has to be fixed. If the review's diff is not GitHub's, comments land on the wrong lines.

## Options Considered

1. **Upstream-aware repository choice, typed refs under `refs/lookout/*` fetched by OID, private detached worktrees**
   - Pros: Works on any branch and in fork workflows. The diff matches GitHub's Files tab. Every write is confined to a namespace that can be checked mechanically. No branch name reaches argv.
   - Cons: Fetching by OID only works when the server allows it (GitHub does for reachable commits). Deciding when a ref can be deleted means tracking pins and knowing whether the index is complete.

2. **Always `origin`**
   - Pros: Simple. Needs no `gh repo view` call.
   - Cons: In a fork workflow it shows the fork's PRs, not upstream's. The clarification chose upstream.

3. **Fetch base branches by name (`git fetch origin main`)**
   - Pros: Uses familiar refspecs and needs no OID support from the server.
   - Cons: A GitHub-controlled string reaches argv. A base that moves after the PR was read makes the diff disagree with GitHub's.

4. **Use the user's remote-tracking refs or `git checkout` for reviews**
   - Pros: No private namespace is needed.
   - Cons: It writes user-owned state, which FR-070 forbids.

## Decision
**`core/repo.lua` chooses the repository: the override first, then the local remote of `origin`'s fork parent, then `origin`. All objects arrive by OID through the ObjectStore into `refs/lookout/<family>/…`, where each family has one writer. Private checkouts are detached worktrees under `<common>/lookout/worktrees/`. A checkout is removed only when that loses no uncommitted change, no ignored file and no commit.**

- **Repository (FR-076).** `repo.override_for(config.repos, facts)` reads the `repos` setting. It looks up the toplevel first, then `origin`'s `<owner>/<name>`, matching case-insensitively. If two spellings with different values match, it refuses with `local_failed{op = "repo.override"}`. `repo.choose(facts, parent, override)` returns `lookout.RepoChoice{reason = override | fork_parent | origin, repo, fetch}`. The fetch source is a remote name, or `https://<host>/<owner>/<name>.git` when the override names a repository with no local remote. `orchestrator/session.lua` reads the fork parent (`gh repo view --json parent`) only when it could change the answer. A failed read fails the choice rather than falling back to `origin`, and the next refresh chooses again. The health check reports the choice and its reason.
- **Refs and their single writers.** `core/gitcmd.lua` refuses any ref outside `refs/lookout/*` and any worktree directory outside `<common>/lookout/worktrees/`.

  | Ref | Writer |
  |---|---|
  | `refs/lookout/pr/<repo-key>/<n>`, `base/<repo-key>/<n>` (forced `+<oid>:`) | ObjectStore: `fetch_pr`, `sync_heads`, refetch |
  | `refs/lookout/commit/<oid>` (unforced, named by its oid) | ObjectStore: FR-074 refetch |
  | `refs/lookout/reviewed/<repo-key>/<n>` | `orchestrator/reviewed.lua`, CAS (ADR-0020); deleted by ObjectStore `prune` and `drop_reviewed` |
  | `refs/lookout/checkout/<repo-key>/<n>` | `orchestrator/checkouts.lua`, CAS; deleted with the checkout |
  | `refs/lookout/rescued/<repo-key>/<n>` | `orchestrator/checkouts.lua`, CAS; deleted once a checkout stands on its commit |
  | `refs/lookout/last-look/<branch>` | `orchestrator/history.lua` `done`, CAS |
  | `<common>/lookout/worktrees/<repo-key>-<n>` | `orchestrator/checkouts.lua` |

- **PR refs carry the repository.** `core/refs.lua` names them, with `repo.repo_key` of the chosen repository. The worktrees of one clone share its refs and may each choose another repository (`repos`, ADR-0032), where the same number is another PR. `prune` and the pins of a Session act on its own repository's PRs only. Refs without a repository, `refs/lookout/{pr,base,reviewed}/<n>`, come from builds before this rule; nothing reads or deletes them.
- **One fetch path (ADR-0023).** `orchestrator/object_store.lua` is the only holder of the full `GitPort` (ADR-0022). It runs `fetch_pr` (a user action), `sync_heads` (background, in batches of 50) and the refetch, all through one serialized queue that joins duplicate requests.
- **Refresh and prune.** The Session syncs only heads that are new or moved since the last good index (FR-103). Then `objects:prune(index)` lists `refs/lookout/*` and CAS-deletes (`update-ref -d <ref> <old>`) three kinds of ref. The first is the pr and base refs of PRs that are neither in the index nor pinned. The second is commit refs whose OID is not pinned. The third is reviewed refs of PRs that a complete index (`total_open == shown`) proves closed. The rule is asked again right before each delete, so a need pinned while the prune runs keeps its refs. `targets.lua` calls `drop_reviewed` when it resolves a merged or closed PR. A review tab holds the lease of its PR's pin (`objects:pin` answers it, `Targets` hands it on) and releases it when it closes.
- **Checkouts (FR-106).** `checkouts:create` adds a detached worktree at the head. An existing worktree is returned as it is and never reset; one whose directory is gone (`prunable` in git's list) is removed from the list and added again. `wiring/review.lua` calls `cleanup_closed` on every `refreshed`, and `Review:close` calls `release(n)` once it released its pin. Both read the open PRs from the Session's last good index themselves (`index_machine.open_heads`, `prune`'s source too), and remove nothing while there is none. Removal happens only through `git worktree remove`, only for a clean checkout or one whose directory is gone, and never while `objects:pinned(n)` holds or a Neovim has unsaved edits of a file in it. Another Neovim's are read from its swap files (`shell/buffers.lua` `unsaved_under`), in the directories of this one's `'directory'`; a swap file beside the file makes the checkout unclean by itself. Git deletes ignored files with the worktree and says nothing, and one of them may be a `.env` the user wrote there, so a checkout holding any is kept (`git status --ignored`; `git_parse.parse_worktree_state` answers `clean`, `ignored` or `changed`). Git also removes a worktree whose detached HEAD is all that holds its commits, so those are asked for first: a checkout whose HEAD reaches a commit on no branch, tag, remote-tracking or lookout ref (`git.on_a_ref`) is kept. The PR's own commits may be on none once it is squash-merged and pruned, so the checkout ref remembers the last PR head the checkout stood at. Making a gone checkout again drops git's entry first, the only hold on commits of the user's, so `create` puts the rescued ref on them before and deletes it after, or when it later finds a checkout standing on that commit (an add that failed in a hook can leave one). When the add fails they stay there, the error names the commit and the ref, and the next `create` stands on them. A rescued ref does not count as holding a commit, so it never makes a checkout look safe to remove. `kept()` lists the checkouts kept, each with what it holds, for the health check.
- **Ranges.** The overlay (`orchestrator/hunk_cache.lua`) diffs `merge-base(HEAD, pr head)..head`. A PR review in any state (`orchestrator/review_reads.lua` `span`) diffs `merge-base(base_oid, head_oid)..head`, as GitHub's Files tab does. A branch review diffs against `merge-base(HEAD, refs/heads/<default>)`, which it reads but never writes.
- **Tests.** `tests/core/repo_spec.lua` and the FR-076 cases in `tests/acceptance/target_spec.lua` cover the repository choice. `tests/orchestrator/object_store_spec.lua` covers prune and pinning. `tests/orchestrator/checkouts_spec.lua` property-tests cleanup. `tests/matrix/git_write_confinement_spec.lua` checks every writer's argv against `gitcmd.classify`.

## Consequences

**Positive:**
- lookout is correct on any branch, in a fork or not. Its reviews match GitHub, and nothing outside `refs/lookout/*` and its private worktrees is written. That confinement is enforced by one pure owner and a matrix test, not by convention.
- Base and head are pinned by OID, so a branch that moves after the PR was read cannot skew the diff, and no GitHub string reaches argv.
- CAS deletes and pins make pruning safe against another Neovim and against open tabs, those of the repository's other worktrees included (ADR-0032). Refs, worktrees and the store all live in the common directory, so every worktree of the repository shares them.

**Negative:**
- It depends on the remote serving fetch-by-OID. The test origin sets `uploadpack.allowAnySHA1InWant`.
- lookout cannot tell a `.env` from installed packages or build output. A checkout the user built in therefore stays until they remove it; the health check says how.
- A repository whose index is always capped never proves a PR closed. A closed PR that is never resolved again therefore keeps its `reviewed/<n>` ref.
- An edit made in another Neovim less than `'updatetime'` ago (4 seconds by default), or with `'noswapfile'` or a `'directory'` this Neovim does not have, is not seen.
- A rescued ref whose PR closes before `:Review worktree` is run again stays. Only the error that named it tells the user, not the health check.
- Reading the fork parent costs one gh call per choice. While gh fails, no repository is chosen and the overlay stays off.
- **Departures from the plan.**
  - The plan said "closed PRs" for checkout cleanup. As built, `cleanup_closed` and `release` treat any PR missing from the last good index as closed. A capped index (`max_prs`) can therefore remove the clean, unpinned checkout of an open PR. Nothing is lost, and `:Review worktree` adds it again.
  - The plan did not cover branch reviews. As built, they read the local default branch's tip, not a fetched ref.
  - The plan did not cover how overrides are matched. As built, the case-insensitive `<owner>/<name>` lookup refuses a setting whose spellings conflict, and a fork parent counts only on `origin`'s host.
