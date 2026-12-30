# ADR-0036: relay asks lookout what a review file sends

## Status
Accepted (2026-12-30). Supersedes [ADR-0010](0010-relay-bridge-without-changing-relay.md) in how lookout reaches relay. What ADR-0010 says of the agent's text stands: one pure builder, the origins, the attribution, and nothing coming back.

## Context
ADR-0010 kept relay.nvim unchanged, as FR-151 and OOS-005 then asked. So lookout found relay's keys by their `desc` and shadowed them buffer-locally in each review buffer. That had costs:

- relay's commands (`:RelaySend`, `:RelayAsk`, `:RelayAdd`) are not keys. In a read-only file they sent a `lookout://` name no agent can open, without the pull request.
- The ask key offered relay's default questions, not the user's.
- A real file went into the basket as text, since the basket took only snapshots.
- lookout had to decide on every `BufEnter`, `WinEnter` and file change which buffers carry shadows, and take them off again.
- A renamed `desc` in relay would have dropped the shadows without a word.

Both plugins have one owner, who dropped the rule that relay must not change on 2026-12-30.

## Options Considered

1. **A source in relay (chosen).** relay asks each registered source, on every send and basket add from a buffer, what that buffer sends.
   - Pros: keys, commands and Lua behave alike; questions, basket and target stay relay's; nothing to attach to a buffer or remove from it.
   - Cons: lookout needs a relay that has it; the two plugins share an interface that must be kept.
2. **More shadowing**: buffer-local commands, and a way to read relay's live configuration.
   - Cons: a second implementation of relay inside lookout, for each thing relay learns.
3. **Send through `relay.send` from lookout's own keys.**
   - Cons: two keys for one action (rejected in ADR-0010 for the same reason).

## Decision
**lookout sets one source, `relay.set_source("lookout", source)`, and answers each send with one item.**

- **relay's side** ([relay.nvim](https://github.com/peterstorm/relay.nvim), `:help relay.set_source()`): the source gets what is selected and answers with an item, with nil and a reason, or with nil for a buffer that is not its own. An item may have a `note`, one line sent under its location. A source that fails sends nothing.
- **Bridge** (`lua/lookout/shell/relay.lua`): `state()` tells a relay that is ready, outdated (no `set_source`), absent or broken; health reports the same. `offer(source)` sets the source. An outdated or broken relay is told once, as a warning; an absent one never.
- **Wiring** (`lua/lookout/wiring/integrations.lua`): offers the source whenever a buffer of a review tab is entered, since relay may load late. Everything a send depends on is read at the send: the tab's review, the pane's file and side, the float's threads.
- **Item** (`core/relay_item.item`): one item, the context line its note. A real file's whole saved lines are a reference by absolute path, which relay names for the agent's directory. Edited lines, a file gone from the disk, a selection cutting through its lines, and a send that asks for the text (relay's capital keys and `!`) go as text.
- **Failures**: a diff that cannot be read, or a defect in lookout, sends nothing, never relay's own item: it would lack the pull request, or quote someone else's words as the user's. The defect is logged.

## Consequences

**Positive:**
- The two accepted limits of ADR-0010 are gone, and relay's commands send the review too.
- No buffer state: a real file that leaves its review, or is open in two tabs, needs no care.
- The selection and its context are one basket item, so dropping one drops both.

**Negative:**
- With an older relay, review files are sent without their review until relay is updated. lookout warns once, and `:checkhealth lookout` says so.
- The send still waits for the diff on the event loop. An asynchronous source would let the user change tabs before the answer, and the tab chooses the session.
- `tests/deps.lock` pins the relay the specs run against. A change to the interface shows only when the pin moves.
