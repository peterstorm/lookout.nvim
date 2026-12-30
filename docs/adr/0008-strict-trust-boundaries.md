# ADR-0008: Strict trust boundaries, one owner module per boundary

## Status
Accepted (2026-12-14)

## Context
Most of what lookout handles was written by someone else. Branch names, file paths, PR titles, review bodies and thread URLs come from GitHub or from other people's commits. Text a user types (`:Review <url>`, a revision, a draft) goes to `git`, `gh` or GitHub. Agents receive forwarded text through relay (ADR-0003). Stored review files can be edited by hand or by another session (ADR-0004).

Each of these is an attack surface:
- **Argument injection.** git has options that run programs (`--upload-pack`, `-c core.sshCommand`). `gh api -F` coerces `true`, `123` and `null` and reads `@file`.
- **Path traversal**, from repository paths and from store file names.
- **Deserialization**, when JSON is trusted field by field.
- **Terminal and modeline tricks**, from control characters or a modeline in text lookout displays.
- **Prompt injection**, from GitHub text forwarded to an agent.
- **Secret leaks**, from a ring log (ADR-0012) that a user may paste into a bug report.

The user asked for strict rules plus a security-expert pass at design time. This ADR records how that pass places each boundary. The submit-idempotency finding has its own ADR (ADR-0005).

## Options Considered

1. **Standard care: argv, never a shell, and nothing more**
   - Pros: Cheap, and it removes shell injection.
   - Cons: argv alone does not stop a branch name or path that starts with `-` from reading as a git option. It also leaves `gh -F` coercion, `..` paths, modelines and control characters open. Each call site would have to remember the rest.

2. **Escape or quote at each call site**
   - Pros: No new types or modules.
   - Cons: The rule is spread across dozens of sites and enforced by none. One missed site is a hole, and review cannot see every site at once.

3. **One owner module per trust boundary, typed values that are parsed once, and a matrix spec per owned rule (chosen)**
   - Pros: Each rule lives in exactly one place and can be tested there. A value that reaches argv, a URL, the store or the screen has already been parsed. Siblings are listed in matrix specs, so a new entry point can be checked against the rule.
   - Cons: More modules and types. Ownership rules such as "only this module runs processes" need a static scan of their own (see Consequences).

## Decision
**Every trust boundary has one owner module, and untrusted text crosses it once and leaves as a typed value or a `local_failed` error (ADR-0007).**

- **Processes** (`lua/lookout/shell/process.lua`). This is the only caller of `vim.system`. It accepts `git` and `gh` only, by argv. Each is resolved to its absolute path with `exepath`. Every run has the timeout for its kind (NFR-022) and a 64 MiB cap on stdout and stderr together; a run that passes the cap gets SIGTERM, then SIGKILL after 200 ms, and answers `local_failed`. The environment is `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0`, `GH_PROMPT_DISABLED=1`, `GH_PAGER=cat`, `NO_COLOR=1`. A run with no stdin is given an empty one, not the editor's.
- **Typed values** (`lua/lookout/core/path.lua`). This holds the parsers for `Sha` (40 or 64 hex), `RepoPath`, `RefName` (under `refs/lookout/*`, by git's ref-name rules), `PrNumber` (1 to 2^31-1), `RemoteName` and `RevArg`. `RepoPath` rejects absolute paths, empty, `.` and `..` segments, C0 and C1 control characters, and a segment that starts with `-`. No accepted value starts with `-`.
- **git argv** (`lua/lookout/core/gitcmd.lua`, pure). This is the closed set of git ops lookout runs. Every argv starts with `--literal-pathspecs --no-optional-locks`. `--` goes before paths, or the path is folded into `<sha>:<path>`. A short `RevArg` is resolved by `rev-parse --verify --quiet --end-of-options <rev>^{commit}` before any other use. Writes are limited to refs under `refs/lookout/*` and worktrees under `<common>/lookout/worktrees/`. A PR's base and head are fetched by OID into `refs/lookout/…`, so no GitHub branch name reaches argv. `classify(argv)` maps an argv back to the op that builds it.
- **GraphQL** (`lua/lookout/core/gh_query.lua` `graphql`, reused by `core/gh_mutation.lua`). Every call is `gh api graphql --hostname <host> --input -`. Its stdin is one `vim.json.encode` body holding `{query, variables, operationName}`. Documents are constants, and every input travels in `variables`.
- **`:Review` arguments** (`lua/lookout/core/target.lua`). A URL is parsed to host, owner, repo and number, and it must match the session's repository.
- **Store paths.** Path components come only from `core/repo.lua`: `key_string(ReviewKey)` and `repo_key`, over `[A-Za-z0-9._-]`. Keys derived from a branch add 8 hex of the name's SHA-256, from the pure `core/sha256.lua` (INV-1 rules out `vim.fn.sha256`). `key_string` raises on a forged key.
- **Stored and fetched JSON.** It is decoded with `luanil` and parsed into typed values: GitHub data in `core/gh_parse.lua`, stored files in `core/store_parse.lua` (ADR-0026). A record that fails parsing is dropped and reported with its op, never its body. It is never partly trusted.
- **Screen** (`lua/lookout/shell/safe_buf.lua`, owned rule). This is the only module that creates buffers or writes their text. It sets `modeline=false`, `swapfile=false`, `buftype=nofile` (`acwrite` for the composer and reply area) and `b:lookout_safe = true`. Every line, virt-text chunk and virtual line goes through `core/text.sanitize`, which keeps `\t` only.
- **Notifications** (`lua/lookout/shell/notify.lua`, owned rule). This is the only reference to `vim.notify`. `line` runs `single_line(sanitize(msg))`. It is passed as the `NotifyFn` port by `shell/ports.lua` and `init.lua`. `result.describe` and `store_merge.describe_lost` clean each interpolated field.
- **Relay** (`lua/lookout/core/relay_item.lua`). This is the only builder of agent text. GitHub text is labeled "Written by @login on GitHub, not by me:" and fenced longer than any backtick run inside it. Titles are put on one line.
- **Browser** (`lua/lookout/core/urls.lua`). This is the only builder of links, assembled from parsed parts with percent-encoding. A thread URL is accepted only as `https://<session host>/<owner>/<name>/pull/<n>#<id>`, and it is rebuilt rather than passed through.
- **Logging.** The ring log records op, a cleaned argv summary of at most 160 characters, duration, timeout, outcome and error kind. It never records stdin, so it never holds a draft body or a token. `gh` owns authentication (FR-150).

## Consequences

**Positive:**
- The rules are checked where they are owned:
  - `tests/core/path_spec.lua` covers the parsers.
  - `tests/core/gitcmd_spec.lua` and `tests/matrix/git_write_confinement_spec.lua` run every sibling's argv through a real git and check that it writes only under `refs/lookout/*` and the private worktrees.
  - `tests/core/gh_query_spec.lua` sends `@/etc/hostname`, `true`, `123` and `null`, checks they arrive byte-equal, and fails if any lookout file holds a `-F`/`-f` literal.
  - `tests/matrix/safe_display_spec.lua` and `tests/matrix/notify_text_spec.lua` cover every view and notifier.
  - `tests/shell/process_spec.lua` covers the environment, the cap, timeouts and the stdin-free log.
  - `tests/architecture/owners_spec.lua` checks that no module but `shell/process.lua` starts a process and no module but `shell/notify.lua` notifies.
- The relevant parts of argument injection, path traversal, untrusted deserialization, modelines in lookout buffers, prompt injection and leaks through the log are each closed at one module.
- A new entry point gets a typed value to call with, not a rule to remember.

**Negative:**
- "Only `shell/process.lua` runs processes" is held by `tests/architecture/owners_spec.lua` over all of `lua/lookout/**`. It also covers `vim.fn.system`, `jobstart`, `termopen`, `uv.spawn`, `io.popen` and `os.execute`, and it does the same for `vim.notify` with `shell/notify.lua`. An Ex command that runs a shell (`vim.cmd("!…")`) is a string, so that scan cannot see it.
- Real files in private worktrees are loaded as files, not `safe_buf` scratch buffers. They follow the user's `modeline` setting, as `doc/lookout.txt` notes.
- Strict parsers refuse some legitimate input: a revision with characters outside `[A-Za-z0-9._/-]` or holding `..`, and a path segment that starts with `-`. Each gets `local_failed` naming the value.
- An executable is resolved once per Neovim session, so a `git` or `gh` replaced on PATH afterwards is not picked up.
- **Departures from the AD-8 seed, as built:**
  - Every git argv also carries `--literal-pathspecs --no-optional-locks`. `show` puts the path in `<sha>:<path>` instead of after `--`.
  - The GraphQL body also carries `operationName`, and argv carries `--hostname <host>` for GitHub Enterprise.
  - `RevArg` also rejects `..`, so a range is not a revision.
  - The control-character rule also covers UTF-8 C1 characters.
  - A missing executable is not cached, so installing `gh` later is picked up.
  - A capped run is killed through SIGTERM and then SIGKILL.
  - The store's `saved/*` directory adds a component of 16 hex from the SHA-256 of the writer's identity.
  - A fetch forces (`+`) only `refs/lookout/pr/*` and `refs/lookout/base/*`, and `refs/lookout/commit/<oid>` must be named by its own OID (FR-071).
