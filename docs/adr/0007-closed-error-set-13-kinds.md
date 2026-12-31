# ADR-0007: Closed error set of 13 kinds, local_failed included

## Status
Accepted (2026-12-14)

## Context
Every port in lookout (git, gh, the store, processes) answers its callback once with a `Result` (ADR-0002). FR-071 requires every failure to reach the user as one human-readable line from a closed set of kinds, and SC-008 requires each kind to have exactly one message and a test that triggers it. FR-073 adds a second requirement: some failures (not in a repository, no GitHub remote, no `gh`) must switch the overlay off for that repository and notify nothing. Every other failure must be shown, in the background once per kind per session (ADR-0013) and on a user action every time.

The first spec listed 12 kinds, all about GitHub, the remote or the private checkout. Lookout also does a lot of local work: it writes its own review files under a 2 s lock (ADR-0004), moves references under `refs/lookout/*`, runs local git commands with their own timeout, and refuses git argv that would write outside its confinement (ADR-0008). None of the 12 kinds described these failures. Each one would have needed a misleading label or an untyped Lua error.

The forces were these. The set must be closed, so that notification text, the once-per-kind notice key and the tests can each enumerate it. The quiet/loud distinction must be decided in exactly one place, or the overlay could notify about a quiet failure or silently drop a loud one. Each line must name the real cause.

## Options Considered

1. **A closed set of 13 kinds, with `local_failed` for local failures, split into quiet and loud unions**
   - Pros: Every failure has a truthful kind. Every consumer can match on `kind` exhaustively. The once-per-kind notice has a finite key. The quiet/loud split becomes a type, so LC-2 can reject a quiet `fail` or a loud `switch_off`.
   - Cons: `local_failed` is a broad bucket that its `op` and `detail` fields must narrow. Amending FR-071 and SC-008 reopened the spec.

2. **Keep 12 kinds and report local failures as `fetch_failed`**
   - Pros: No spec change.
   - Cons: A failed write of the review file or a lock timeout would read "fetching ... failed". The line would send the user to their network when the fault is on disk. ADR-0013's once-per-kind notice would also merge unrelated failures under one key.

3. **Throw Lua errors for local failures and catch them at the shell boundary**
   - Pros: Less plumbing in adapters.
   - Cons: The failure escapes the closed set and the `Result` discipline of ADR-0002. A coroutine's raise can lose the callback's exactly-once guarantee. A catch at the boundary cannot write a human line without re-classifying, which brings back an open set.

4. **An open error type (a kind string plus a message)**
   - Pros: Easy to extend.
   - Cons: Nothing can enumerate it, so SC-008 cannot be tested and no test can prove that notifications use only the defined lines.

## Decision
**`lookout.Error` is closed at FR-071's 13 kinds, `local_failed` included. It is typed as `QuietError | LoudError`, and `result.split` is the only function that tells the two halves apart.**

- **Types** (`lua/lookout/types/errors.lua`, CT-10): one class per kind, each carrying only its own fields:
  - `not_git_repo{cwd}`, `no_github_remote{remotes}`, `gh_missing`
  - `gh_unauthenticated{host}`, `rate_limited{reset_at}`, `fetch_failed{from, op, detail, git_login?}`
  - `pr_not_found{number}`, `object_missing{sha, pr?}`, `submit_rejected{per_thread, reason?}`
  - `submit_unknown{pr, retry_after?}`, `worktree_failed{detail}`, `reply_refused{action, reason}`
  - `local_failed{op, detail}`

  `QuietError` is the first three kinds. `LoudError` is the other ten. `ErrorKind = QuietKind | LoudKind` is the key of the once-per-kind notice, except that `local_failed` is keyed by its op's family too (below).
- **The notice key** (`lua/lookout/core/notice.lua`): `notice.key(e)` is `e.kind` for every loud kind but `local_failed`, whose key is `local_failed:<family>`. `notice.family(op)` sorts an op into a closed set of five: `input` (`config`, `repo.override`, `path.<parser>`, `object_need`), `store` (`store.<op>`), `lock`, `guess` (a default branch lookout had to guess), and `other` for every other local operation. `notify.background` decides on that key.
- **One line per kind** (`lua/lookout/core/result.lua`): the `LINE` table has exactly the 13 keys. `describe(e)` prefixes `lookout: ` and sanitizes and single-lines every interpolated field (ADR-0008). `split(e)` answers `{kind = "quiet" | "loud", error}`. Both raise on a kind outside the set: that is a defect, never a new kind.
- **What a `fetch_failed` and a `local_failed` say** (amended 2026-12-29): the line says what lookout was doing ("sending the review to GitHub failed", "saving the review failed"), in the words `core/op_words.lua` has for the op. The op itself is lookout's own name: the notice family, the log and the tests go by it, and no message shows it. `tests/architecture/op_words_spec.lua` reads every op from the source and fails for one without words, for words without an op, and for an op put together from parts, which the scan could not see. `tests/shell/gh_spec.lua` does the same for the gh port's calls as they fail. When git could not log in to an `https://` remote, `core/git_parse.lua` reads that from git's message into `git_login{host, state}`; the line and the health check then name `gh auth setup-git --hostname <host>` in place of git's words. It is a field and not a fourteenth kind, because the failure is still a fetch that failed: the overlay, the notice key and the refetch rule treat it as one.
- **Consumers take the narrow type.**
  - `notify.background` (`lua/lookout/shell/notify.lua`) accepts only a `LoudError` and raises on a quiet one.
  - LC-2's `IndexState` and `IndexEvent` (`lua/lookout/core/index_machine.lua`, ADR-0018) put `off`/`switch_off` on `QuietError` and `fail`/`stale`/`failing` on `LoudError`. The reducer asks `result.split` which half an event's error belongs to.
  - The `Session` (`lua/lookout/orchestrator/session.lua`) routes on `split` to switch the overlay off.
- **`local_failed`** covers local failures outside the classified kinds:
  - review-store writes, loads, claims and settles, and readonly documents (`shell/store.lua`)
  - a lock wait past 2 s, or no LuaJIT `ffi` (`op = "lock"`)
  - CAS moves under `refs/lookout/*`
  - a local git command's unexpected exit, or a timeout past `git_ms` (`shell/git.lua`)
  - a process that cannot start or passes the output cap (`shell/process.lua`), except a reply or resolve whose gh ran: that is `fetch_failed` with the may-have-posted note
  - a `core/gitcmd.lua` refusal, returned as a `Result` and never raised (`op = "gitcmd.<op>"`)
- **`fetch_failed`** covers every network read of GitHub or the remote, timeouts included: a `git fetch` past `fetch_ms` (`from = "remote"`), and a gh read, reply or resolve past `gh_ms` (`from = "github"`). Comments shows an unknown submission outcome as `submit_unknown` (ADR-0005). The gh port answers `submit_unknown` itself for a timeout or an undecided error, and the classified cause (`fetch_failed`, `gh_unauthenticated`) for a run that failed another way; Comments then shows the `submit_unknown` line followed by that cause.
- **Not an error kind:** an invalid `:Review` argument. `core/target.parse` returns `{kind = "invalid", usage}`, and its single usage line lists the accepted forms (FR-022).
- **Guard:** `tests/acceptance/safety_spec.lua` triggers each kind through production. Its 13-kind testcase also checks that `QuietKind`/`LoudKind` list exactly their half's variant kinds and that `split` puts every kind in its declared half.

## Consequences

**Positive:**
- Every failure line names its real cause, and a local disk or lock fault never reads as a network failure.
- Rendering, the quiet/loud decision and the notice key each have a single owner. A new failure has to fit an existing kind or come through an explicit spec amendment.
- LC-2 cannot represent illegal combinations such as a quiet failure that makes the index stale or a loud one that switches the overlay off.
- Local operations stay inside `Result`. No adapter raises for an expected failure, so the exactly-once callback guarantee holds.

**Negative:**
- `local_failed` is wide. The code uses it for more than the plan's list:
  - invalid `setup()` options (`core/config.lua`, `op = "config"`)
  - a malformed `repos` override (`core/repo.lua`, `op = "repo.override"`)
  - rejected path parses (`core/path.lua`, `op = "path.<parser>"`)
  - unparseable `check-attr` output (`core/generated.lua`, `op = "check_attr"`)
  - an empty `ObjectNeed` (`core/object_need.lua`)

  One notice key for all of them would let a background config error hide a later background store or lock error for the rest of the session, and the user would keep writing drafts that are not being saved. The notice key therefore carries the op's family: a refused input, the review store, its lock, a guessed default branch, and everything else each notice once per session. Two failures of one family still share a notice; the line's words (the `op`'s) and `detail` carry the only finer distinction, and a new op lands in `other` unless `notice.family` names it.
- LuaLS cannot derive a union of `kind` literals, so `QuietKind`/`LoudKind` repeat the variants' literals by hand. Only the safety_spec testcase stops them from drifting apart.
- `index_machine` calls `result.split` through `pcall`, so an error outside the set becomes an illegal step there instead of a raised defect. That is a deliberate local departure from "raise on unknown kind", and the step does not vanish: the illegal answer carries the cause (`error kind outside the closed set: <kind>`), and the Session raises it with its event and state. The Session's flow handler writes that raise, traceback included, to the Session's ring log and answers the refresh `local_failed{op = "refresh"}`, which is shown like any other failure.
- A reply or resolve that times out is `fetch_failed`, not `reply_refused`. `reply_refused` is reserved for GitHub's explicit refusal with a reason.
- The spec had to be amended (FR-071 and SC-008 now say 13 kinds, decided at plan alignment). Any further kind needs another amendment and a new ADR that amends this one.
