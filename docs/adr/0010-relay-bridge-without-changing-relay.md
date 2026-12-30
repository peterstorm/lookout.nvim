# ADR-0010: relay bridge without changing relay

## Status
Accepted (2026-12-14). Superseded 2026-12-30 by [ADR-0036](0036-relay-asks-lookout-what-a-review-file-sends.md): relay asks lookout, and no key is shadowed. The one builder, the origins, the attribution and the one-way rule below stand.

## Context
relay.nvim sends editor selections to a coding agent. In a review the selection belongs to a PR, catch-up, branch or commit, and the agent needs that context: which PR, base and head, and how to see the diff (FR-152). A read-only buffer is not a file on disk, so relay's own "ref to `path:range`" points the agent at the wrong content. GitHub comments quoted to an agent must be attributed (NFR-012), because the agent must not read text from other people as the user's own.

relay cannot be changed for this (FR-151, OOS-005), and lookout must not add keys (FR-151). relay also stays optional (OOS-009): without it lookout works and says nothing about relay. relay's public surface is `send(items, opts)`, which takes `relay.Item`s (`ref` or `text`), plus the snapshot-based `draft(snap)`, `ask(snap, opts)` and `add(snap)` that its keys call. It exposes `defaults` but no live configuration. Every byte that reaches an agent crosses a trust boundary (ADR-0008), so it needs a single builder.

## Options Considered

1. **Shadow relay's own keys buffer-locally and call relay's public functions (chosen)**
   - Pros: no change to relay; no new key, since the user's own relay mappings take on PR-aware behaviour where it applies; items are plain `relay.Item`s that relay renders and delivers as it always does; a pure builder can be tested with no editor.
   - Cons: depends on relay's key `desc` convention (`relay: <verb>…`) and the shape of `relay.Item`/`relay.Snapshot`; `ask` cannot see the user's configured questions; the basket accepts only snapshots, so a real file's lines go into it as text.

2. **A provider hook in relay (relay asks registered providers for a buffer's items)**
   - Pros: no key shadowing; relay would own its key handling end to end; real refs would also reach the basket.
   - Cons: it changes relay, which FR-151 and OOS-005 forbid; it couples relay's release to lookout's.

3. **lookout's own send keys or commands that call `relay.send`**
   - Pros: no dependency on relay's desc convention.
   - Cons: adds keys, which FR-151 forbids; the user has two keys for one action and must remember which one to use where.

## Decision
**lookout shadows relay's own selection keys buffer-locally in review buffers and peek floats, and sends only what the pure `core/relay_item.lua` builds, through relay's public `send` and `add`.**

- **Detection** (`lua/lookout/shell/relay.lua`, `attach(bufnr, source)`): runs `pcall(require, "relay")` on every attach. A missing module maps nothing and says nothing. A relay that is installed but fails to load raises relay's own error, and health reports that as `broken`, never as absent (`lua/lookout/health.lua`).
- **Which keys**: relay's global Normal- and Visual-mode maps whose desc starts with `relay: ` and whose verb is `draft`, `ask` or `add` (M.action_of, since removed). Each is shadowed at the same lhs and mode, buffer-locally, with desc `lookout: <relay's desc>`. relay's other keys are left alone, and lookout defines no lhs of its own. A Visual press sends the selected lines; a Normal-mode press sends the whole buffer.
- **Per action**: draft → `relay.send(items, { delivery = "draft" })`. ask → a choice from `relay.defaults.questions` or a typed question, then `relay.send(items, { delivery = "submit", question = q })`. add → `relay.add(snapshot)`, a synthesized `force_text` snapshot holding one text item: the origin, the context line, and the selection fenced.
- **Builder** (`lua/lookout/core/relay_item.lua`, contract types in `lua/lookout/types/relay.lua`, CT-12): `context(target, path)` is total over `ReviewTarget` and returns one of four `RelayContext` variants (pr, catch_up, branch, commit). `context_line(ctx)` renders the context as one line, with fields joined by ` · `. `items(send)` returns the selection's item followed by a `review context` text item. A saved real file becomes a `ref` to the file under review, named as relay names files: relative to Neovim's cwd when under it, absolute elsewhere (a private checkout). A buffer with unsaved edits, or whose file is gone, becomes text marked `(unsaved)`, because a ref would make the agent read other lines. An object buffer becomes text with origin `#<n>:<path>:<range> (<side> <sha>)` for a PR (the sha is the commit whose lines are shown: the merge base on the base side, or a narrowed view's own base), or `<short>:<path>:<range>` otherwise, plus a fenced `diff`. A thread becomes `quote_github` of every comment (`Written by @<login> on GitHub, not by me:` with a fence longer than any backtick run inside). One-line GitHub and git text is run through `single_line(sanitize(...))`. The `RelaySend` union pairs each context with only the selections that its review can hold. A shape it rules out (a thread outside a PR, a real file in a commit review) raises as a programming error.
- **Wiring** (`lua/lookout/wiring/integrations.lua`): decides on `BufEnter`, `WinEnter` and `User LookoutReviewChanged` which buffers get shadows. The review tab's pane (either side) and its thread floats get them. A narrowed single-commit view does not. A buffer that leaves its review loses them, so it is relay's own again. At the press, the source reads the target, path, side and lines. The diff for a read-only selection is read through the Session's ObjectStore (ADR-0022) and cached per Session.
- **One-way**: nothing that comes back from relay or an agent reaches `orchestrator/comments.lua` or `core/gh_mutation.lua`. Sending posts, writes and drafts nothing (FR-153).

## Consequences

**Positive:**
- relay is unchanged and optional. The user's existing relay keys become PR-aware inside reviews and behave as before everywhere else.
- Everything an agent receives from lookout comes from one pure module. Context, origin and attribution are tested as goldens in `tests/core/relay_item_spec.lua` and end to end against the pinned relay checkout with a capturing transport in `tests/acceptance/integrations_spec.lua` (ADR-0021).
- The context type is total over the review target kinds. Catch-up, branch and commit sends name no empty or invented PR field, and a catch-up changed only by direct pushes says `direct pushes, no PR`.

**Negative:**
- The ask list is relay's defaults, not the user's overrides, because relay exposes no live config. This was an accepted limit until ADR-0036: relay's ask key now offers the user's own questions.
- A basket item from a real file is text, not a ref, because relay's basket only takes snapshots. This is an accepted limit, documented in the same places.
- A rename of relay's desc prefix or verbs, or a change to the shape of `relay.Item`/`relay.Snapshot`, silently drops the shadows or breaks sends. The pinned checkout in `tests/deps.lock` catches this only when the pin is moved.
- relay takes the items at the moment of the press, so the first press on a read-only selection waits on the event loop for the diff read, at most `timeouts.git_ms + timeouts.fetch_ms`. A failed or late read is reported as one error line and nothing is sent. A branch's base side is diffed against the working tree on every press.
- Departures from the plan as built. `context_line` takes only the context, because the context owns its path; the plan has `context_line(ctx, path)`. Only the `draft`/`ask`/`add` verbs are shadowed, not every `relay: ` desc. The origin of a read-only PR selection names its side, `(base <sha>)` as well as `(head <sha>)`. The plan did not specify the wiring's enter/leave rules, the exclusion of narrowed views, the per-Session diff cache, or the treatment of a broken relay as an error rather than absent.
