# lookout.nvim — design

Date: 2026-12-11. Status: settled in a brainstorm; not yet implemented.

## Purpose

Review code in Neovim: open pull requests, merged pull requests, single commits, "what landed
on main since I last looked", and your own branch before it has a PR. And, while you browse
any branch, **see which open PRs are changing the code you are looking at**, down to the line.

A person reviews; an agent only answers questions. lookout writes no agent comments and knows
nothing about Loom. When relay.nvim is installed, its keys in review buffers send PR-aware
references, so the agent knows which PR, which side and which commits it is looking at.

## Prior art and what we take from it

No existing plugin shows open PRs touching the current file or line while browsing (surveyed
2026-12-11: octo, gh-review, pr.nvim, gh.nvim, diffview, tuicr, neo-reviewer, nvim-pr,
trace-pr, reviewr, rexr, volley, remark, review-mode, handoff, review.nvim, hunk-review). The
overlay is new ground. Taken from the others:

| Idea | From |
|---|---|
| Draw the diff over the real file (extmarks, virtual lines), not a diff-only buffer, so LSP and treesitter keep working | rexr, review-mode |
| Anchor comments by diffing a stored snapshot; say when the code under a comment changed, never silently move it | volley |
| Private ref namespace for everything lookout fetches or remembers; never touch branches, index or worktree | reviewr, handoff |
| Read-only no-checkout review, and a checked-out mode with real files | gh-review |
| Thread signs for open, resolved and pending; `]t`/`[t`; `K` peeks a thread and falls back to LSP hover | gh-review, rexr |
| Viewed tracking with "next unviewed", reset when a push changes the file | octo, GitHub |
| Drafts on disk until submit; one submit with Comment, Approve, Request changes | pr.nvim, tuicr |
| Comments GitHub refuses (outside the diff) degrade into the review body, never lost | remark |
| GitHub text quoted to an agent is attributed to its author | rexr |
| Generated files collapsed by default | tuicr |

## Settled decisions

| Question | Decision |
|---|---|
| Agent role | Ask only, through relay, with review-aware references. No agent-written comments, no agent first pass. relay is optional. |
| Loom | No integration. |
| Forge | GitHub only, through `gh` (GitHub Enterprise works through `gh`). |
| Overlay precision | Line-level and passive: gutter signs always, virtual text toggleable, a peek float, a file count in the statusline. |
| Overlay on a PR branch | Shows the *other* open PRs (a conflict radar); the PR you are on is excluded. |
| Review layout | A new tab. Left: a fugitive-style summary panel. Right: the file with the diff inline over it; `t` toggles a native side-by-side split. |
| Open PR not checked out | Read-only buffers from git objects, `:Review worktree` for a private worktree with real files. |
| Open PR checked out | Real files on the right: LSP, editing, `:w`. Local/PR divergence shown; GitHub comments anchor to the pushed head. |
| Merged code | All three: since last look, blame → PR on a line, and a review of one merged PR or commit. |
| PR data | One GraphQL call for open PRs and their files; one `git fetch` of changed PR heads into `refs/lookout/pr/N`; everything else is local git. |
| fugitive | Soft integration: git-object buffers use `fugitive://` names when fugitive is loaded (so `:Gdiffsplit`, `:GBrowse` work in them), and `<leader>rb` works in `:G blame` buffers. lookout reads objects itself and works without fugitive. |
| relay | Soft dependency. relay's own design said "the review plugin depends on it"; lookout instead treats it as optional, because the review half is useful without an agent. relay needs no change: lookout builds ordinary `relay.Item`s. |

## Ubiquitous language

- **ReviewTarget**: what a review is of. A closed sum type, each a base..head range plus
  optional PR metadata:
  `OpenPR {pr, mode = CheckedOut | Snapshot}`, `MergedPR {pr}`, `Commit {sha}`,
  `SinceLastLook {branch, from, to}`, `Branch {branch, merge_base}`.
- **PR index**: open PRs keyed by path, from one GraphQL refresh.
- **PR hunk**: one hunk of `git diff -U0 merge_base..pr_head -- path`, in merge-base line numbers.
- **Drift**: the line-index diff from a PR's merge-base version of a file to the lines you are
  looking at (buffer contents, unsaved edits included).
- **Mapping**: a PR hunk carried through the drift: `Exact {range}`, `Nearby {range}` (the
  lines were rewritten since the merge-base; points at the replacement region) or
  `Insert {after}` (a pure addition).
- **Overlay**: the per-line marks merged over every PR touching a file.
- **Anchor**: where a comment points: `{path, side, commit, range, snapshot}`. Relocation
  through drift gives `Anchored {range}`, `Drifted {range}` or `Outdated` (its lines are gone).
- **Draft**: a comment not yet on GitHub: line, range, suggestion or file-level.
- **Viewed**: a file marked read, keyed by the file's blob SHA at the reviewed head.
- **Last look**: `refs/lookout/last-look/<branch>`, the commit a `SinceLastLook` review starts from.

## Architecture

Functional core, imperative shell, as in relay. The core never touches `vim.api`,
`vim.system` or `vim.uv` (one exception, below); it takes plain tables and returns plain tables
or `Result`s, and is tested under `nvim -l` with no editor state.

```
lua/lookout/
├── core/                    pure
│   ├── result.lua           ok / err; the closed lookout.Error set
│   ├── target.lua           ReviewTarget constructors, parse(":Review" args, repo state) → Result<Target>
│   ├── hunks.lua            unified diff (-U0, renames) → [PrHunk]
│   ├── drift.lua            line-index diff → monotone old→new line map
│   ├── mapping.lua          map_hunk(PrHunk, Drift) → Exact | Nearby | Insert
│   ├── overlay.lua          [PR × [Mapping]] → per-line marks (merged, ordered, stable)
│   ├── anchor.lua           relocate(Anchor, Drift) → Anchored | Drifted | Outdated
│   ├── inline.lua           a file diff → virtual-line and highlight spans for inline mode
│   ├── panel.lua            Review state → panel lines + highlight spans + an action per line
│   ├── review.lua           immutable review state: viewed, drafts, threads, folds; pure transitions
│   ├── submit.lua           drafts → GraphQL review input; split into inline threads vs body
│   ├── gh_parse.lua         gh JSON → PR index, threads, blame → PR (parse, don't validate)
│   └── relay_item.lua       review context + selection → relay.Item list
├── shell/                   I/O
│   ├── git.lua              async vim.system: fetch, merge-base, diff, show, blame, worktree
│   ├── gh.lua               async gh api graphql / REST; rate-limit aware
│   ├── store.lua            JSON state under <git-common-dir>/lookout/ (atomic write: tmp + rename)
│   ├── overlay_view.lua     extmarks for the overlay; the peek float
│   ├── tab.lua              the review tab: panel buffer, right pane, window layout, folds
│   ├── thread_view.lua      thread buffer, comment composer float, submit float
│   ├── fugitive.lua         optional: buffer names, blame-buffer hook
│   └── relay.lua            optional: wraps require("relay").send
├── app.lua                  orchestrator: refresh single-flight, TTL, cache by head SHA, every
│                            effect through a Ports table, tested with fakes
├── health.lua               :checkhealth lookout
└── init.lua                 config, commands, keymaps; wires real ports into app
```

`drift.lua` calls `vim.diff` (`result_type = "indices"`, histogram). It is a pure function of
its two inputs and is available under `nvim -l`, so it stays in the core.

State lives under `git rev-parse --git-common-dir`, so viewed marks, drafts and last-look are
shared by every worktree of a repository.

## The overlay

### Refresh

On `FocusGained`, and on `BufEnter` once the TTL (default 120 s) has passed; `:Review refresh`
forces it. Single-flight: a refresh while one runs joins it.

1. `gh api graphql`, paginated: open PRs with number, title, author, draft flag, base ref,
   `headRefOid`, `updatedAt`, and changed files (paths, previous paths, additions, deletions).
   Parsed into the PR index. The statusline count is available now, without any fetch.
2. One `git fetch --no-tags origin refs/pull/N/head:refs/lookout/pr/N …` for the PRs whose
   head SHA changed since the last fetch. Refs of PRs no longer open are deleted.
3. Mappings for visible buffers are recomputed.

Settings: `include_drafts = true` (drawn dimmer), `max_prs = 200`, `ttl_s = 120`.

### Mapping a buffer

On `BufEnter`, after a refresh, and on `TextChanged`/`TextChangedI` debounced (150 ms):

1. For each PR in the index touching the buffer's path (or a previous path of it):
   `mb = merge-base(HEAD, refs/lookout/pr/N)` and `git diff -U0 --find-renames mb..pr -- path`
   → PR hunks. Cached by `(HEAD, pr head)`; re-run only when either moves.
   Using `HEAD`, not the PR's base branch, makes this correct on any branch.
2. `drift = drift(show(mb:path), buffer_lines)`.
3. `map_hunk(hunk, drift)` for each hunk → `Exact`, `Nearby` or `Insert`.
4. `overlay(...)` merges them per line; the shell redraws extmarks in a lookout namespace.

### On screen

```
▍ 40 │   const token = sign(user)       #142 alice · refactor auth
▍ 41 │   res.cookie("t", token)         #142 +1
┆ 57 │   return session                 #151 nearby
⌄ 63 │ }                                #160 adds 12 lines
statusline: ⎇ 3 PRs
```

- Sign `▍` for `Exact`, `┆` dimmed for `Nearby`, `⌄` for `Insert`. One color per PR state:
  open, draft, yours.
- Virtual text on the first line of each PR's mapped region only, never on every line.
  `#142 +1` when more PRs share the line. Toggle with `<leader>rv`, independent of signs.
- Statusline: `require("lookout").overlay_status()` → `⎇ 3 PRs`, and `⎇ 3 PRs · stale 9m` when
  the last refresh failed.

### Keys (all remappable or `false`)

| Key | Action |
|---|---|
| `]p` / `[p` | next / previous PR-touched region |
| `<leader>rp` | peek: float with the PR's version of the hunk diffed against your lines |
| `<leader>rv` | toggle overlay virtual text |
| `<leader>rP` | picker: PRs touching this file (title, author, updated, +/−), preview their hunks |
| `<leader>rb` | blame → PR for this line (merged direction), in the same peek float |
| `<leader>rr` | `:Review` |

Inside the peek float: `<Tab>`/`<S-Tab>` cycle the PRs on the line, `o` opens the full review at
this file and line, `a` asks through relay, `y` copies the PR URL, `q`/`<Esc>` closes. The
float title is `#142 refactor auth · alice · 2d ago`.

Blame → PR: `git blame --porcelain -L n,n` → commit → `gh api repos/{o}/{r}/commits/{sha}/pulls`,
cached forever by commit SHA. No PR (a direct push) shows the commit instead, with `o` opening a
`Commit` review.

## Reviews

### Commands

- `:Review`: on a branch with an open PR → that PR; on the default branch → `SinceLastLook`;
  otherwise → `Branch`.
- `:Review #142` or `:Review 142` → `OpenPR` or `MergedPR` by state. `:Review <url>` too.
- `:Review <sha>` → `Commit`. `:Review since [<rev>]` → `SinceLastLook` with an explicit start.
- `:Review pick` → a picker of open PRs (review requested from you first, then yours, then the rest).
- `:Review worktree` → materialize the current `OpenPR` into a private detached worktree under
  `<git-common-dir>/lookout/worktrees/N` and reopen it as `CheckedOut`.
- `:Review refresh`, `:Review close`.

### The tab

`:Review` opens a new tab, leaving your layout alone. `q` in the panel closes it. The tab label
and `require("lookout").review_status()` read `#142 · 3/7 · 1 draft`.

Left panel (≈40 columns, `filetype=lookout`). Every line is actionable; sections fold with `za`:

```
#142 refactor auth
alice → main · ✓ checks · checked out
⚠ local +2 / PR +1  (reviewing PR head)
↻ 3 commits since your last look  [i]
▸ Description
Files  3/7 viewed
  ✓ M src/auth.ts            +12 −4
  • M src/user.ts       💬1   +3 −1
    A src/token.ts           +40
  ▸ 2 generated (bun.lock …) collapsed
Threads  2 open · 1 resolved
  src/auth.ts:40  alice  should this be httpOnly?
Pending  1 draft
  src/user.ts:12  you    nit: rename
Outdated  0
▸ Commits (4)
```

- `✓` viewed, `•` changed since you viewed it, blank unviewed. Generated files are those with
  `linguist-generated` in `.gitattributes` plus lockfile defaults.
- The `⚠` and `↻` lines appear only when they apply.
- Merged targets show `merged by bob · 3d ago`; `Commit` shows the commit message;
  `SinceLastLook` lists the PRs merged in the range as sections, each with its files.

Panel keys:

| Key | Action |
|---|---|
| `<CR>` | open the item in the right pane: file, thread at its line, draft, commit (narrows the review to it; `<BS>` widens back) |
| `=` | expand or collapse the inline diff under the cursor, in the panel (fugitive's `=`) |
| `<Space>` | toggle viewed and move to the next unviewed file |
| `i` | interdiff: only what changed since your last review of this PR |
| `s` | submit review |
| `R` | refresh |
| `gx` | open in the browser |
| `g?` | help |

Right pane, inline mode (default): the file itself (real file when checked out, else a
read-only object buffer). Deleted lines are virtual lines (`DiffDelete`) above the change, so
line numbers stay honest; added lines get `DiffAdd` and word-level spans for the changed parts.
`t` switches to a native side-by-side diff (base object left, head right); cursor and folds
carry across. Unchanged runs beyond 3 lines of context fold.

Tab-wide keys:

| Key | Action |
|---|---|
| `]c` / `[c` | next / previous hunk |
| `]f` / `[f` | next / previous file |
| `]u` | next unviewed file |
| `]t` / `[t` | next / previous thread or draft |
| `K` | peek the thread on this line; falls back to LSP hover |
| `c` | comment on the line, or the visual range |
| `S` | suggestion on the line or range (prefilled with the selected lines) |
| `C` | file-level comment |
| `gF` | the same path and line in your working tree, with LSP |
| `t` | inline ↔ split |
| relay keys | PR-aware references (below) |

### Interdiff and "since last look"

- On opening a PR you reviewed before, lookout compares the stored reviewed head with the
  current head. `i` shows `diff(old_head, new_head)` restricted to the PR's files. When the PR
  was rebased (old head not an ancestor of new head) the header says so, because the interdiff
  then includes base changes.
- `SinceLastLook` on a branch: range `refs/lookout/last-look/<branch>..HEAD` (first use:
  pick a start from a list of recent merges). `:Review done` (or `D` in the panel) moves the ref
  to the reviewed head.

## Comments, threads and GitHub

- **Composer**: a float under the line, `filetype=markdown`, titled with `path:range (side)`
  and showing up to 5 lines of the code. `<C-s>` or `:w` saves; `q` closes and keeps the draft;
  `:q!` discards. Commenting again on the same range resumes its draft.
- **Drafts** persist in `<common-dir>/lookout/reviews/<owner>-<repo>/<number>.json`, written
  atomically. Each carries its anchor. On every head change anchors are relocated with the same
  drift arithmetic as the overlay: `Drifted` moves quietly with a `↷` mark; `Outdated` lands in
  the panel's Outdated section with its original code quoted, where it can be edited, deleted,
  or posted as a file-level comment.
- **Threads** come from GraphQL (`reviewThreads` with comments, `isResolved`, `isOutdated`,
  `line`, `originalLine`). `<CR>` on a thread opens a thread buffer: the conversation rendered as
  markdown, a reply area at the bottom, `<C-s>` posts the reply, `<C-r>` toggles resolved.
  Replies post immediately, as in GitHub's UI.
- **Submit** (`s`): a float listing the drafts and a body editor; `<C-m>` Comment, `<C-a>` Approve,
  `<C-r>` Request changes (also a `vim.ui.select`). Approve and Request changes are hidden on your
  own PR and on merged PRs. One `addPullRequestReview` mutation carries all threads, so it is all
  or nothing. Drafts GitHub cannot place inline (outside the diff) are moved into the review body
  as `path:line` with the quoted code; the float shows which ones before you confirm.
- **Idempotency**: before the mutation, lookout writes a submit record (draft ids and a body
  hash). Drafts are cleared only after a success response. If the outcome is unknown (timeout,
  lost connection), the next submit first reads your reviews on the PR and, when one matches the
  record, marks it done instead of posting twice.
- **Targets without a PR** (`Commit`, `SinceLastLook` on direct pushes, `Branch`): comments are
  local notes; `y` in the panel copies them as markdown with `path:line` and quoted code.

## relay integration

Only when `require("relay")` loads. The relay keys behave as usual everywhere; in a review tab
or a peek float, lookout supplies the items:

- A checked-out file (or `SinceLastLook`, `Branch` on the working tree): a `ref` item
  (`src/auth.ts:40-62`) plus a leading `text` item with the context:
  `PR #142 "refactor auth" by alice · base a1b2c3d · head d4e5f6a · see: git diff a1b2c3d...d4e5f6a -- src/auth.ts`.
- An object buffer (not on disk): a `text` item with origin `#142:src/auth.ts:40-62 (head d4e5f6a)`
  and the hunk as a fenced `diff`, plus the same context line.
- A GitHub thread: quoted with attribution, `Written by @alice on GitHub, not by me:`.

relay renders, delivers and shows the reply; lookout adds no keys of its own for this.

## Error handling

Every shell call returns a `Result` through its callback, exactly once. `lookout.Error` is a
closed set in `core/result.lua`, with one human line each in `result.describe`:
`not_git_repo`, `no_github_remote`, `gh_missing`, `gh_unauthenticated`, `rate_limited {reset}`,
`fetch_failed`, `pr_not_found`, `object_missing` (a force-push dropped a SHA; refetch once, then
report), `submit_rejected {per_thread}`, `submit_unknown`, `worktree_failed`.

- The overlay never interrupts: a failed refresh keeps the last good data and shows
  `stale Nm` in the statusline; the first failure of a kind notifies once per session.
  `gh_missing` and `no_github_remote` switch the overlay off quietly for that repository, and
  `:checkhealth lookout` explains why.
- Nothing blocks the UI: all git and gh calls are async, refresh is single-flight, and work for a
  buffer that has been left is cancelled.
- lookout writes only `refs/lookout/*`, `<common-dir>/lookout/` and its private worktrees. It
  never checks out, stashes, resets or touches your index.

## Testing

- Core, under `nvim -l tests/run.lua [filter]`, no dependencies:
  - Property checks (seeded, `LOOKOUT_SEED`) for `drift`/`mapping`: no drift maps every hunk
    to `Exact` with the same range; mapped ranges stay inside the buffer and keep their order;
    a hunk whose lines are untouched by the drift is `Exact`; relocation composes (drift A then
    B equals drift A∘B) for `anchor`.
  - Golden tests for `hunks` (renames, binary, no-newline-at-EOF, CRLF), `panel` (lines and
    spans), `inline`, `submit` (inline vs body split), `gh_parse` (recorded GraphQL fixtures).
- Orchestrator: `app.lua` against fake ports: single-flight refresh, TTL, caching by head SHA,
  stale handling, the submit idempotency path.
- Shell integration: temporary git repositories with a bare "origin" carrying `refs/pull/N/head`,
  a fake `gh` executable on `PATH` answering from fixtures, real buffers and extmarks.
- CI like relay: Linux with Neovim 0.10, stable and nightly; macOS stable.

## Delivery order

Each step ships working, tested behaviour; together they are the whole design.

1. Core mapping (`hunks`, `drift`, `mapping`, `overlay`) and the overlay end to end: refresh,
   fetch, signs, virtual text, statusline, peek, `]p`/`[p`, the picker.
2. Review tab, read-only: `target`, `:Review` dispatch, panel, inline and split diff, viewed,
   generated files, commits narrowing, `gF`, checked-out vs snapshot, `:Review worktree`.
3. GitHub: threads (read, reply, resolve), drafts with anchors, composer, submit with idempotency.
4. Merged code: blame → PR, `MergedPR`, `Commit`, `SinceLastLook` and its ref, interdiff, `Branch`.
5. relay items, fugitive integration, `:checkhealth`, README and `doc/lookout.txt`, dotfiles wiring
   (`roles/home-manager/core-apps/neovim/lua/plugins/lookout.lua`, `dev = true`, as relay).
