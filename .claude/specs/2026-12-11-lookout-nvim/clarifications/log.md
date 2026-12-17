# Clarifications log: 2026-12-11-lookout-nvim

Spec: `../spec.md`. All 11 `NEEDS CLARIFICATION` markers were business (WHAT) decisions. None was
technical or deferred. Every answer below is the user's own choice: the clarify agent proposed
the options, and the orchestrator showed them to the user with AskUserQuestion. Each answer
means exactly the option description quoted here.

Implicit ambiguity found while scanning: P1 scenario AS-017 relied on the health check, which
was P3 (US16). Question 1 settled this.

## 2026-12-11: Scenario priorities

**Question:** Which priorities should the spec use? The drafted order was P1 = US1-US5, P2 = US6-US13, P3 = US14-US16, but P1 scenario AS-017 relies on the P3 health check.
**Answer:** "Drafted, health check to P1": keep the drafted priorities and move US16 (health check) to P1. The first release is read-only; commenting comes at P2.
**Updated:** US6-US13 "Why this priority" (confirmed), US16 (now P1), Open Questions
**Rationale:** AS-017 is fully deliverable in the first slice without growing P1 by the reliability-heavy commenting work.

## 2026-12-11: Concurrent writers of review state

**Question:** Two Neovim sessions save the same review's state at once. What should happen? (NFR-023)
**Answer:** "Merge per item": each save re-reads and merges draft by draft and mark by mark. When both sessions edited the same draft, the later save wins and the other session gets one message.
**Updated:** NFR-023, SC-004, Risks
**Rationale:** No work is lost and no session is blocked. It costs more to build and test.

## 2026-12-11: Repository used in a fork workflow

**Question:** When `origin` is the user's fork, which repository's PRs do the overlay and `:Review` use? (FR-076)
**Answer:** "Upstream, overridable": the remote for the repository that origin was forked from, if one exists, otherwise origin. A per-repository setting overrides this.
**Updated:** FR-076, FR-155
**Rationale:** Fork contributors see the PRs that matter without setup.

## 2026-12-11: Retention of review state and private checkouts

**Question:** What happens to the review state and the private checkout of a PR that closes or merges? (FR-106)
**Answer:** "Keep state; auto-remove clean checkouts": review state is kept indefinitely. A private checkout is removed automatically on the next refresh after its PR closes or merges, but only if it has no uncommitted changes. Otherwise it is kept and listed by the health check.
**Updated:** FR-106, FR-155, Risks
**Rationale:** Merged-PR reviews keep their viewed marks, unsent drafts survive, and no user edit is removed automatically.

## 2026-12-11: Local notes persistence and lookup

**Question:** Do local notes persist across restarts, and how are they found again? (FR-107)
**Answer:** "Persist, keyed by target": commit SHA for a commit review; branch for a branch review, where notes follow the code and become outdated like drafts; branch plus start point for a catch-up, until it is marked done.
**Updated:** FR-107
**Rationale:** Local notes get the same durability as drafts.

## 2026-12-11: Branch review and uncommitted changes

**Question:** Does a branch review include uncommitted and unsaved changes? (AS-069, FR-064)
**Answer:** "Include working tree": the review covers the merge base up to the current working state, as the overlay does.
**Updated:** AS-069, FR-064
**Rationale:** The diff matches the real files on screen, and problems are found before the PR exists. Consequence: viewed marks and notes anchor to changing content and are relocated like drafts.

## 2026-12-11: Closed, unmerged PRs

**Question:** What does `:Review 130` do for a PR closed without merging? (AS-059)
**Answer:** "Open read-only like merged": header `closed without merging by <who> · <when>`, threads visible, Comment is the only submission option.
**Updated:** AS-059, AS-048, FR-020, FR-023, FR-055, NFR-013, Glossary (Review target)
**Rationale:** Abandoned work can be inspected and commented on. GitHub still accepts comments on closed PRs, but not Approve or Request changes.

## 2026-12-11: Open PRs above the limit

**Question:** Above the open-PR limit (default 200), which PRs are kept, and is the user told? (FR-010)
**Answer:** "Most recent, count shown quietly": keep the most recently updated. There is no notification. The health check and the `:Review pick` header show `showing 200 of 340 open PRs`.
**Updated:** FR-010, FR-155, Risks
**Rationale:** The overlay stays passive, and missing PRs can still be explained.

## 2026-12-11: Latency targets

**Question:** Which p95 latency targets should the benchmark enforce? (NFR-002, NFR-005, SC-009)
**Answer:** "Tight", on a 2,000-line file touched by 5 PRs, 200 open PRs, network excluded:
- buffer entry: 50 ms with hunks cached, 300 ms on a cache miss
- remap after the edit pause: 30 ms
- tab panel visible: 500 ms
- first file diff: 1 s
- PR index refresh: 2 s

**Updated:** NFR-002, NFR-005, SC-009
**Rationale:** The overlay must feel instant. The benchmark guards against slow regressions.

## 2026-12-11: Timeouts

**Question:** How long may a git or GitHub call run before it counts as failed, or, for a submission, as outcome unknown? (NFR-022)
**Answer:** "Per kind, configurable":
- GitHub API calls: 30 s
- `git fetch` of PR heads: 120 s
- local git commands: 10 s
- review submission: 60 s, then outcome unknown

All of these are configurable.
**Updated:** NFR-022
**Rationale:** Local failures surface fast, and large first fetches don't time out falsely.

## 2026-12-11: GitHub refuses a reply or resolve

**Question:** What does the user see when GitHub refuses a thread reply or resolve toggle, and what happens to the reply text? (AS-041, FR-051)
**Answer:** "Reason shown, reply kept durably": one message with GitHub's reason. The reply text stays in the reply area and is persisted like a draft, so it survives restarts. After a refused toggle, the thread shows the resolved state GitHub actually has.
**Updated:** AS-041, FR-051, FR-071 (12th error kind: reply or resolve refused), FR-100, SC-008 (12 kinds). Later amended to 13 kinds, with "local operation failed" added (see the spec's Change Log, 2026-12-11).
**Rationale:** Typed text is never lost, which matches the spec's no-lost-work stance for drafts.
