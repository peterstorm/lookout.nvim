# ADR-0012: Diagnostics through an in-memory ring log

## Status
Accepted (2026-12-14)

## Context
Most of lookout's work happens out of sight. The overlay refreshes the PR index in the background, fetches PR heads and reads git objects without being asked. FR-072 lets a background failure notify at most once per error kind per session (ADR-0013), and FR-073 switches the overlay off without notifying when gh or a GitHub remote is missing. So the overlay can go silent while the user only knows that nothing appears, or saw one line naming a kind once. US16 asks for a way to diagnose that without reading the source code.

Every git and gh run goes through one runner, `shell/process.lua` (ADR-0008). It knows each run's op, argv, duration, armed timeout and how it ended. Anything lookout keeps about a run must respect ADR-0008's logging rule: op names, durations, timeouts and error kinds, never tokens, request bodies or process output. A file on disk would be data at rest that the user never asked lookout to keep.

There is also a test force. NFR-022 sets per-kind timeouts (30 s gh, 120 s `git fetch`, 10 s local git) and makes each one configurable. CT-16 (ADR-0016) must prove that the defaults and the configured values are what the adapters actually arm, and it cannot wait two minutes for a fetch to time out.

## Options Considered

1. **An in-memory ring of the last runs, written by the process runner** (chosen)
   - Pros: no file, no levels, no rotation and no data at rest. It is bounded by construction. One writer sees every run. Each entry records the armed `timeout_ms`, so a test can read the timeouts without waiting them out. The same data serves both `:Lookout log` and `:checkhealth`.
   - Cons: the log is lost when Neovim exits and holds only the newest 200 runs. It is also not searchable outside Neovim.

2. **A debug log file**
   - Pros: it survives a restart, and a user can attach it to a bug report.
   - Cons: it needs log levels, rotation and a location. It keeps argv (paths, branch-derived values) at rest. It writes to disk on every run of a background refresh. Each new field becomes a new way to leak something.

3. **Notifications only**
   - Pros: there is nothing to build beyond `shell/notify.lua`.
   - Cons: FR-072 limits a background failure to one line per kind, and FR-073 to none, so the failure cannot be diagnosed beyond its kind. Raising the limit would break the quiet-overlay requirement.

## Decision
**`core/log.lua` is a pure, bounded ring of the last 200 process runs. `shell/process.lua` appends every run with the timeout it armed. `:Lookout log` and `:checkhealth lookout` read the ring. Nothing is written to disk.**

- **The ring** (`lua/lookout/core/log.lua`). `CAPACITY = 200`. `empty()`, `append(log, entry)` and `entries(log)` are pure. `append` returns a new log and evicts the oldest entry past the capacity; the old log is left unchanged. `entries` returns copies, oldest first. A `lookout.LogEntry` is `{at, op, argv_summary, ms, timeout_ms, outcome, error_kind?}`. `outcome` is `"ok" | "failed" | "timed_out"`. `error_kind` is a `lookout.Error` kind (ADR-0007) and is only allowed when the outcome is not ok. `append` parses the entry at the boundary and keeps only the declared fields. A malformed entry is the caller's bug, so `append` raises and names the field. Because only declared fields are kept, no stdout, stdin or body can reach the ring.
- **The one writer** (`lua/lookout/shell/process.lua`). The module holds the current log. Each `run` appends one entry inside the `vim.schedule` that answers its callback, just before the callback runs, so a caller sees its own run in `entries()`. `at` is `os.time()` at start, and `ms` is the measured duration. `timeout_ms` is the spec's armed timeout. `argv_summary` is the executable and its argv, each argument sanitized to a single line and the whole cut to 160 characters. The entry carries `error_kind` only when process itself answered err (`gh_missing`, `local_failed`). A timeout is logged as `timed_out`, because the kind it becomes (`fetch_failed`, `local_failed`, `submit_unknown`) belongs to the adapter above. `process.entries()` is the only reader.
- **Logging never costs a caller its answer** (`lua/lookout/shell/process.lua`). Inside the scheduled answer, `log.append` runs under `pcall`. A valid entry replaces the current log before `cb` runs. Whatever the append did, `cb` then receives the run's result. A refused entry is not kept, and its error is raised after `cb` returns, so the refusal is loud and the answer is never dropped. A bug in the diagnostics therefore shows as an error, never as a caller that hangs waiting (`tests/shell/process_spec.lua`, "logs a run before answering it" and "answers a run whose log entry is refused, then raises the refusal").
- **`:Lookout log`** (`lua/lookout/shell/log_view.lua`, wired in `wiring/overlay.lua`). It opens one float through `safe_buf` (ADR-0008) with one row per run: when it ran, the outcome and kind, the duration against the timeout, the op and the argv summary. The cursor starts on the newest row.
- **`:checkhealth lookout`** (`lua/lookout/health.lua`). The section "lookout: recent failures" lists the newest failed run of each kind, newest first. Each run is filed under its `error_kind`, or else its outcome. These lines are information, never problems of their own. The check reads the ring after its own reads, so their failures are included.

## Consequences

**Positive:**
- A silent overlay can be explained: the log shows each background run, how it ended and how long it took against its timeout, and health shows the last failure of each kind.
- The log holds no secrets. Its fields are the ones ADR-0008 allows, and the ring's parser enforces this (`tests/core/log_spec.lua`, "stores only the declared fields"; `tests/shell/process_spec.lua`, "logs every run … never its stdin").
- CT-16 checks the NFR-022 defaults and the configured timeouts by counting logged runs per `timeout_ms` (`tests/acceptance/adapters_spec.lua`), without waiting for any timeout.
- The ring is pure, so capacity, eviction and immutability are property-tested without Neovim's process layer.

**Negative:**
- The diagnostics end with the Neovim process. A failure from a previous session cannot be inspected, and a bug report needs the user to copy the float.
- A run that is still in flight is not in the ring, and a busy session keeps only its last 200 runs. An old failure can be pushed out before the user looks.
- The ring is process-wide (one per Neovim), not per repository. With several Sessions open, runs from every repository are mixed together, and only the argv summary tells them apart.
- A run whose entry the ring refuses is missing from the log. The raised error is the only trace of it, and it surfaces after the caller has already acted on the answer.
- A timeout is recorded as `timed_out` without the adapter's error kind, so health files it under "timed out" and does not say `fetch_failed` or `local_failed`.

**Departures from the plan, as built:**
- There is a second, separate bounded ring. A Session's `LogPort` (`shell/ports.lua`) is callable with a line and keeps `{at, line}` notes, sanitized and at most `log.CAPACITY`, for records the parsers drop (for example a gh record that `gh_parse` refused, named by op and id, never by body). `:Lookout log` merges these notes with the process runs by time. The plan had a single ring of process entries. Notes belong to one Session, while runs are process-wide.
- ADR-0008 lists exit codes among the fields that may be logged, but an entry does not carry the code. A non-zero exit is logged as `failed` with no kind, and health calls it a "non-zero exit" with its duration.
