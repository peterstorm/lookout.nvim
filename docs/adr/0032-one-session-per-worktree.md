# ADR-0032: One Session per worktree

## Status
Accepted (2026-12-26). Amends [ADR-0001](0001-context-sliced-orchestrators-over-session.md), which kept one Session per git common directory.

## Context
A Session answers for the checkout lookout works in: its HEAD, its toplevel, its remotes, the repository chosen for it, and the open PRs. `Session.for_dir(cwd, ports)` binds every git call to one directory, once.

`init.lua` kept one Session per git common directory, so every linked worktree of a repository got the Session of the worktree entered first. HEAD and the toplevel are not shared between worktrees. In the second worktree the overlay mapped PRs onto the first one's HEAD, excluded the PR of the first one's branch, and saw the user's buffers as files outside the repository. `:Review` alone reviewed the first one's branch, and `gF` opened the first one's file.

Three things do belong to the common directory, and were correct only because one Session held them:
- **What open review tabs hold.** Pruning keeps the refs of pinned PRs and OIDs (ADR-0014), and `Checkouts` keeps a pinned PR's private checkout. Both live in the common directory.
- **Fetches.** Two at once contend for a ref lock (ADR-0023).
- **Private checkouts.** A creation and a removal of one directory must not overlap.

## Options Considered

1. **One Session per worktree, sharing a small record per common directory (chosen)**
   - Pros: HEAD, the toplevel and the `repos` override are right in every worktree, and no caller passes a directory. The Session's contract does not change. What is shared is named in one type.
   - Cons: Each worktree reads the open-PR index for itself. A second kind of lifetime, the repository's, sits beside the Session's.

2. **One Session per common directory, with the directory passed to each call that depends on it**
   - Pros: One index and one queue per repository.
   - Cons: Facts, the HunkCache, Targets, BranchReview and every wiring module would take a directory, and forgetting it is this same defect again. The PR index is per chosen repository, and `repos` may name another one per worktree.

3. **One Session per worktree, sharing nothing**
   - Pros: The smallest change.
   - Cons: A refresh in one worktree prunes the refs, and removes the private checkout, of a PR reviewed in a tab of another. That loses no commit, but it breaks the open review.

## Decision
**The registry in `lua/lookout/setup/sessions.lua` keeps one Session per worktree, keyed by the worktree's git directory. The Sessions of one repository share a `lookout.RepoShare`, kept per common directory.**

- **The key.** `shell/git_dirs.lua` finds both directories on disk. In the main worktree they are the same; a linked one names the common directory in its `commondir` file. Subdirectories and symlinks lead to the same Session.
- **Where git runs.** `Session.for_dir` gets the worktree's top directory, the one holding `.git`, whichever directory asked first. That one may be inside `.git`, where git knows no worktree, or be removed later, and the Session is bound to its directory once.
- **`lookout.RepoShare`** (`types/overlay.lua`, made by `shell/ports.repo_share`) has three fields:
  - `retained`: the holds on PRs and OIDs. `pin` and the leases it answers, `pinned` and `prune` of every ObjectStore of the repository read and write it, and `Checkouts` asks `pinned`.
  - `fetches`: a lane. Each ObjectStore keeps its own queue, with its own joins and priorities, and takes a turn for each fetch. The job is picked when the turn comes, so a user fetch still goes before its own Session's background batches.
  - `checkouts`: a lane for the operations of `Checkouts`.
- **A lane** (`async.lane`) gives one turn at a time, first come first served. A turn ends when its holder calls `done`.
- **How it travels.** `session_ports(config, share)` carries it as `ports.shared`. The Session hands it to the ObjectStore it builds, and `wiring/review` hands `checkouts` to `Checkouts`.
- **When the disk cannot say.** A `.git` or `commondir` file that cannot be read gives the directory a Session with a share of its own, and that Session's log says that it does not know what the other worktrees have open.
- **What stays per Session:** the PR index and its freshness, the recorded OIDs, the HunkCache, the review tabs and the list of checkouts kept.
- **What Neovim shares:** an object buffer is named by repository, commit and path, so tabs of two Sessions can show the same one. Its key maps and marks are the buffer's: `shell/review_keys.lua` and `shell/file_pane.lua` keep what each tab claims and shows once for all Sessions, by tabpage. The marks are those of the tab on screen, drawn again as another one is entered.
- **Two repositories in one clone:** `repos` may name another GitHub repository for each worktree. A PR's refs and holds carry the repository (ADR-0014), so the Sessions never take one's PR for the other's.
- **What was already shared through the disk:** review documents (ADR-0004), the refs and the private checkouts.

**Tests.** `tests/init_spec.lua` pins the key and the share. `tests/orchestrator/object_store_spec.lua` and `tests/orchestrator/checkouts_spec.lua` cover two worktrees' pins, prunes, fetches and cleanups. `tests/acceptance/overlay_spec.lua` enters two worktrees in one Neovim, through setup. `tests/async_spec.lua` covers the lane.

## Consequences

**Positive:**
- Every feature works on the worktree the user is in, whichever was entered first.
- A review tab stays whole while another worktree refreshes.

**Negative:**
- Working in two worktrees reads the open-PR index once for each, within each one's TTL.
- One PR can be open in two review tabs, one per worktree. Their edits meet in the stored document, as two Neovims' do (ADR-0004).
- A user fetch may wait for one fetch of each other worktree's Session.
- The checkouts kept are listed by the Session that last looked, so `:checkhealth` in one worktree may name one that another has since removed, until its next refresh.
- Another Neovim still shares nothing but the disk. The ref-lock rule of ADR-0023 and the CAS deletes cover it as before.
