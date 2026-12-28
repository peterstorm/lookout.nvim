# ADR-0011: Optional UI integrations by capability detection

## Status
Accepted (2026-12-14)

## Context
lookout's owner uses telescope.nvim and vim-fugitive, and relay.nvim (ADR-0003, ADR-0010) already treats such plugins as optional. The spec has the same rule: requiring fugitive or relay is out of scope (OOS-009), and FR-154 says every feature must still work without fugitive. Yet the spec asks for things those plugins do well:

- **A picker with a preview.** FR-011 and AS-014 want `<leader>rP` to list the PRs touching a file and preview each PR's hunks in it. `:Review pick` lists open PRs under a header such as `showing 200 of 340 open PRs`. The spec gives no exception for users without telescope, so the preview has to work without it too. `vim.ui.select` has no preview, and it does not report the cursor moving between entries.
- **fugitive in read-only files.** With fugitive loaded, FR-154 wants `:Gdiffsplit` and `:GBrowse` to work in the review tab's read-only files, and blame-to-PR to work in fugitive's `fugitiveblame` buffers.

Three constraints apply. Plugins are often lazy-loaded, so a check made once at `setup` can be wrong by the time a pick happens. Every piece of text lookout shows goes through `shell/safe_buf` (ADR-0008), and that includes text inside another plugin's windows. Every git object read goes through the ObjectStore, which refetches a missing object once (FR-074, ADR-0022, ADR-0023). fugitive reads objects on its own, so it would bypass that refetch.

## Options Considered

1. **Detect each plugin when it is used, and give each one a fallback that keeps the spec's behaviour**
   - Pros: works with no plugins, with any `vim.ui.select` UI (dressing, fzf-lua, the built-in list), and with lazy loading. lookout owns no picker UI. fugitive users keep their own commands on lookout's buffers.
   - Cons: two picker backends and two object-buffer kinds to test. The native preview cannot follow the selection, so it shows every entry at once.

2. **lookout's own float picker**
   - Pros: one backend, and a preview that can follow the cursor.
   - Cons: a whole picker UI to own (filtering, keys, layout) that duplicates what users already have installed, and the user's `vim.ui.select` and telescope setup would be ignored.

3. **Native backend without a preview**
   - Pros: the simplest fallback.
   - Cons: breaks FR-011 and AS-014 for everyone without telescope. The spec allows no such exception.

4. **Native backend with a preview that follows the selection**
   - Pros: looks like telescope.
   - Cons: `vim.ui.select` reports only the final choice, not the cursor's movement, so this would only work with UIs that expose their internals.

5. **Require telescope and fugitive**
   - Pros: one code path for each feature.
   - Cons: OOS-009 rules this out directly.

## Decision
**Each optional plugin is detected each time it is used, never `require`d at load, and each has a fallback that still gives the behaviour the spec asks for.**

- **PickerPort, `lua/lookout/shell/picker.lua`.** `new(notify)` returns `pick(entries, opts, on_choice)`. `on_choice` is called exactly once, through a guard that drops any later answer. It receives the chosen `lookout.PickerEntry` (`{ pr, text, preview }`), or nil if the user cancels or there is nothing to choose from. Every label and the header are reduced to one line with control characters removed (`core/text`).
  - **Detection.** `shell/optional_plugin.lua` owns it. Its `load(name)` runs `pcall(require, name)` at every pick and gives one of three results: `loaded`, `absent` (falls back silently) or `broken` (installed but raises while loading). Its `new(name, notify, without).use` is shared by `shell/picker.lua` and `shell/start_picker.lua`. A broken load, or a telescope submodule that raises while the picker is built, falls back to `vim.ui.select` and is reported as one WARN per port. Any later answer from the failed telescope is dropped, so `on_choice` is still answered exactly once. `shell/relay.lua` uses `load` too. `tests/shell/optional_plugin_spec.lua` covers it, and `tests/architecture/dependency_spec.lua` checks that no module requires an optional plugin while it loads.
  - **Telescope, `shell/picker_telescope.lua`.** This file is required only after telescope has loaded. The prompt title is the header, or `lookout` if there is none, and entries keep their order. The previewer writes the selected entry's precomputed lines into a fresh `safe_buf` buffer and swaps it in with `win_set_buf_noautocmd`. `<CR>` answers with the chosen entry, and any other way of closing the prompt answers nil. The answer is scheduled to run after the picker has closed.
  - **Native.** Just before `vim.ui.select` (header as `prompt`), a non-focusable float titled `lookout preview` opens on the right half at zindex 40, below a floating select UI. It shows every entry's preview under the heading `<i>. #<n> <title>`, numbered like the list. The float closes in `on_choice` (whether chosen or cancelled), when a new pick starts, and if `vim.ui.select` raises.
  - **Previews are precomputed.** The orchestrator builds `preview` before the pick: `Overlay:touching` (`orchestrator/overlay.lua`) gives each PR's mapped hunks in the file, and Review's pick list (`orchestrator/review_pick.lua`) gives each PR's `+a −d path` summary. Neither backend does any async work.
- **Object buffers, `lua/lookout/shell/object_buf.lua`.** fugitive is detected with `shell/fugitive.active()`: `g:loaded_fugitive` is set and `*FugitiveFind` exists. A `pcall(require)` check is not possible because fugitive is Vimscript. The check runs on every open.
  - **With fugitive.** The buffer is `fugitive://<common-dir>//<sha>/<path>`. It is opened by `shell/fugitive.open_object` through `safe_buf.load_named` (modelines off while it loads) and checked for `b:fugitive_type == "blob"`. Any failure returns `local_failed` (ADR-0007). `bufhidden` is set to `wipe` instead of fugitive's `delete`, so an unloaded buffer cannot later be reloaded with the user's modelines turned back on.
  - **Without fugitive.** The buffer is `lookout://<repo-key>/<sha>/<path>`, a `safe_buf` scratch buffer filled with the lines Review read.
  - **A deleted file.** The head has no blob for it, so fugitive could not read one, and in a branch review it would show the base's. Its buffer is lookout's own, empty and named `lookout://<repo-key>/deleted/<sha>/<path>`, with fugitive or without.
  - **Rule for both.** A buffer is opened only after Review's own read of the blob through the Session's ObjectStore has answered, so FR-074's single refetch has already run. Both modules run no git and start no process. `tests/architecture/dependency_spec.lua` checks this: no chain of requires from either module reaches `shell/process`, `git`, `gh` or `ports`. Both kinds of buffer are read-only, marked `b:lookout_safe`, and tagged `b:lookout_object = { sha, path }`.
- **Blame in fugitive.** `shell/fugitive.attach_blame` maps `keys.blame_pr` (default `<leader>rb`) buffer-locally in every `fugitiveblame` buffer, both existing ones and later ones (on `FileType`). It reads the commit from the cursor line with the pure `core/history.parse_fugitive_blame_line`, which answers the commit, `uncommitted` (the zero id only), or an error naming a line it cannot read. `wiring/history` attaches it, and `History:blame_commit` answers it. `detach_blame` removes only lookout's maps, identified by their `desc`.
- **Health.** `lua/lookout/health.lua` reports telescope as active, absent or broken (with the load error), and fugitive as active or not. Absence is INFO, never an error.
- **Tests.** Optional plugins come only from the pinned `tests/deps.lock` through `world.use_deps` (ADR-0021). `tests/shell/picker_spec.lua` runs both backends. `tests/acceptance/overlay_view_spec.lua`, `target_spec.lua` and `integrations_spec.lua` (the fugitive block) cover the acceptance cases. `tests/matrix/safe_display_spec.lua` and `object_refetch_spec.lua` carry the picker, picker_telescope and fugitive rows.

## Consequences

**Positive:**
- lookout loads and every feature works with none of the plugins. Health says what is missing and why it is optional.
- A lazily loaded telescope is used from the first pick after it loads. A broken install degrades with one warning instead of an error at every pick.
- The native preview works with any `vim.ui.select` UI, so FR-011 holds without telescope.
- fugitive users get `:Gdiffsplit`, `:GBrowse` and blame-to-PR on lookout's buffers. The FR-074 refetch and the AD-8 display protections still hold, because Review reads first and fugitive's load runs with modelines off.

**Negative:**
- The native preview shows every entry at once, not the selected one. With many PRs the float is long and the user has to scroll to match a number to the list.
- There are two picker backends and two object-buffer kinds. Each needs its own tests, and telescope's internal modules (`telescope.utils.win_set_buf_noautocmd`, `actions.select_default:replace`) are coupled to a pinned commit.
- With fugitive, the object's lines are fugitive's read of the blob, not lines lookout wrote. lookout relies on fugitive finding the object locally after Review's read, and if fugitive fails to read it, the pane open fails with `local_failed`.
- The build departs from the plan in these ways:
  - `shell/start_picker.lua` (the catch-up start-point choice, FR-062) is a second telescope consumer. It is not built on `shell/picker.lua` and is not in AD-11's file list. It shares the detection through `shell/optional_plugin.lua`.
  - fugitive is detected through `g:loaded_fugitive` and `FugitiveFind`, not `pcall(require)`.
  - The `broken` telescope state and its single warning, and the move from `bufhidden=delete` to `wipe`, were added during the build.
  - The blame hook is wired from `wiring/history`, not `wiring/integrations`. Integrations wires relay only.
