# ADR-0017: One review-tab key registry

## Status
Accepted (2026-12-14). Amended 2026-12-27: a buffer's maps follow the tab it is used in, not the latest claim (#6).

## Context
The review tab has about 25 keys. FR-037 lists the motions and actions (`]c` `[c` `]f` `[f` `]u` `]t` `[t` `K` `gF` `t` `gx` `g?` `s` `R` `i` `D` `=`), and the tab needs more: `<Space>` `<CR>` `<BS>` `q` `c` `S` `C` `y`. FR-075 requires every key to be remappable or disabled with `false`. `g?` has to list exactly the keys that work in the current tab, under the lhs the user chose.

Several forces pull these keys apart:

- **Different owners, built in different phases.** Review owns panel navigation and layout. Comments owns threads, drafts and submission. History owns catch-up. Under ADR-0001 they are separate orchestrators, built in Phases 5, 6 and 7. A key whose handler is not built yet must not be bound and must not be listed.
- **Different buffer kinds.** Some keys act only in the summary panel. Others act in the panel and in every file the tab shows. The tab shows two kinds of file: read-only snapshot object buffers, and real, editable worktree files (checked-out, branch and catch-up reviews). In an editable file the bare `c`, `S`, `C` and `t` would shadow Vim's change, substitute-line, change-to-end and till.
- **Different target kinds.** `s` applies only to PRs, `i` only to open PRs, `D` only to catch-up reviews, and `y` only to local-note targets.
- **Clashes.** If the user remaps a key onto another action's default, one lhs would run two actions in one buffer.

The floats and views (peek, thread, composer, submit, help, log) have keys of their own, and FR-075 covers those too.

## Options Considered

1. **One declarative registry in the core, one binding port in the shell**
   - Pros: each action is declared once, so remapping, clash detection, `g?` and binding all read the same table. Later phases add handlers and never edit the table. Resolution is pure and can be property-tested.
   - Cons: the registry has to know about buffer kinds and target kinds that belong to other modules. A handler is registered in one place and declared in another.

2. **Key maps spread through `init.lua`**
   - Pros: simple, and every map is visible in one file.
   - Cons: `g?` has no single source to read. Each site checks remapping and `false` on its own. Every phase edits `init.lua`, so parallel Waves would serialize on it.

3. **Each orchestrator binds its own keys**
   - Pros: each key sits next to the code it runs.
   - Cons: each orchestrator would re-implement which buffers the tab owns and when they are attached or wiped. Clashes between orchestrators would go undetected, and help would have to be assembled from three places.

## Decision
**`core/review_keys.lua` declares every review-tab action once, and `shell/review_keys.lua` binds and dispatches only the actions that have a registered handler.**

- **Registry (`lua/lookout/core/review_keys.lua`, pure).** `SPECS` lists each `lookout.ReviewKeySpec` (`types/review.lua`) in `g?` order. Each spec has `id`, default `lhs`, `desc`, `buffers` (`ReviewBufKind`: `panel`, `object`, `worktree`, `thread`), an optional `worktree_lhs` and an optional `targets` (`ReviewTargetKind[]`, where nil means every kind). Tab-wide actions bind in `panel`, `object` and `worktree` buffers. Panel actions bind in `panel` only. `ACTIONS` is the list of ids, and a test keeps it equal to the `lookout.ReviewActionId` alias.
- **Editable files (the user's choice at plan review #2).** `comment`, `suggest`, `file_comment` and `toggle_layout` carry a `worktree_lhs` (`<leader>rc`, `<leader>rS`, `<leader>rC`, `<leader>rt`). In worktree buffers that lhs replaces the bare key, and the user can override or disable each one under `keys.worktree`. Panel and object buffers keep the bare keys.
- **Resolution.** `resolve(specs, user_keys)` turns specs plus the user's `keys` into one `ResolvedReviewKey` per action and buffer kind. A user value replaces the default, `false` leaves the action unbound, and any clash raises. `conflicts(specs, user_keys)` words every clash in a buffer kind, whether the keys are the user's or the registry's defaults. `config.parse` (`core/config.lua`) calls it on the parsed `keys`, and checks the overlay keys and each view itself. What clashes and how it is worded has one owner, `core/key_clashes.lua` (`problems`), which all of them hand their bindings (issue #2). Every clash therefore fails `setup`, which keeps the defaults and says why, and `resolve` never raises on a parsed Config. Config's action lists derive from the registry: `keys` takes `review_keys.ACTIONS`, and `keys.worktree` takes the `SPECS` ids that carry a `worktree_lhs`. `key_clashes.sequence` normalizes key notation, so `<cr>` and `<CR>` count as the same key. `applies(spec, target_kind)` gates by target kind.
- **Help.** `help_lines(resolved, registered, target_kind)` lists each registered action that applies to the target, once per lhs, in an aligned column. `shell/help_view.lua` shows those lines in a `safe_buf` float (ADR-0008).
- **Port (`lua/lookout/shell/review_keys.lua`).** `new(deps)` resolves once and returns a `ReviewKeysPort` with `register(id, handler)`, `attach(tab, bufnr, buf_kind)`, `detach(tab, bufnr)` and `help(tab)`.
  - It sets buffer-local, `nowait` Normal-mode maps with desc `lookout: <desc>`. It maps only actions that have a handler, bind in that buffer kind, and apply to the tab's target.
  - `register` accepts one handler per id. It raises for an unknown id or a duplicate, and maps at once into buffers that are already attached.
  - A buffer can be claimed by several tabs. Its maps are those of the tab it is used in, set as its window is entered (`BufEnter`, `WinEnter`), and a press runs for that tab. In a tab with no claim on it, such as the user's own window on a reviewed file, the buffer has no lookout maps. The press gets the buffer it was made in (`ReviewKeyCtx.bufnr`): a split's base and head are both `object` buffers, with line numbers of their own. Claims are dropped on `TabClosed` and `BufWipeout`. A map the user has set over one of lookout's keys is never deleted.
  - The port registers `help` itself.
- **Handlers.** Review registers the panel and navigation actions plus `interdiff` (`orchestrator/review.lua`). `wiring/review.lua` registers `next_hunk` and `prev_hunk` against the file pane. `wiring/comments.lua` registers `comment`, `suggest`, `file_comment`, `next_thread`, `prev_thread`, `thread_peek`, `submit` and `copy_notes`. `wiring/history.lua` registers `caught_up`.
- **View keys.** Floats and views are not in the registry. Their keys live in `keys.views.<view>` (defaults in `core/config.lua`). `config.view_keys(cfg, view)` drops entries set to `false`, and each view binds only what that function returns.

## Consequences

**Positive:**
- Remapping, `false`, clash detection, binding and `g?` all read one table, so `g?` lists exactly the keys that are mapped.
- A clash is a `setup` error, not a failure at the first review. `keys = { next_hunk = "]f" }` is refused by `config.parse`, naming `keys.next_file (default)` and the buffer kinds where the two meet (`tests/core/config_spec.lua`).
- A new action is added by editing `SPECS` alone: `config.parse` then accepts its `keys.<id>`, and its `keys.worktree.<id>` when it has a worktree lhs, with no change to `core/config.lua`.
- Phases 6 and 7 added their keys by calling `register`, without editing the registry or the port.
- Remapped and disabled keys are covered once each: by property tests over `resolve` (`tests/core/review_keys_spec.lua`), by port tests (`tests/shell/review_keys_spec.lua`) and through the production path (`tests/acceptance/review_keys_spec.lua`, CT-5). Those tests include `keys = { next_hunk = "]h", help = false }` and the `<leader>r*` keys in checked-out files.
- In editable files, Vim's `c`, `S`, `C` and `t` keep working (`cw` still changes a word).

**Negative:**
- **Differences between the build and the plan:**
  - `resolve` and `conflicts` take `(specs, user_keys)`, and `help_lines` also takes the `target_kind`.
  - `conflicts`, `applies` and `ACTIONS` are additions the plan did not name.
  - `]c`/`[c` are registered by `wiring/review.lua` against the file pane, not by Review's `:dispatch`.
- **The `thread` buffer kind is declared but no spec binds in it.** The thread view's keys live in `keys.views.thread`.
- **Buffer maps are shared, so the claims are too.** Each Session has a port, and tabs of two Sessions can show one buffer (two worktrees of one clone, ADR-0032). `shell/review_keys.lua` therefore keeps one table of claims for all ports. Each claim names its port, and the maps and a press are of the port whose tab the buffer is used in. The Visual-mode twins of ranged `c`/`S` (`port.ranged`) are maps of the same table.
- **`core/config.lua` depends on `core/review_keys.lua`** for its action lists and for the review-tab clash check. The config parser is tied to the review tab's registry, and clash rules are split: `config.parse` checks clashes inside one scope, and `conflicts` checks clashes against the registry's defaults.
- A handler is registered far from its declaration, so a misspelled id fails at load (`register` raises), not when the code is written.
