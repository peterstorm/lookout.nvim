# lookout.nvim

Review code in Neovim: open, merged and closed pull requests, single commits, "what landed on
the default branch since I last looked", and your own branch before it has a PR. And, while
you browse any branch, **see which open PRs are changing the lines you are looking at**.

```
 ▍ 40 │   const token = sign(user)       #142 alice · refactor auth
 ▍ 41 │   res.cookie("t", token)
 ┆ 57 │   return session                 #151 bob · session cleanup +1
 ⌄ 63 │ }                                #160 adds 12 lines
 statusline: ⎇ 3 PRs
```

GitHub only, through the GitHub CLI (`gh`, so GitHub Enterprise works too). lookout writes
nothing outside `refs/lookout/`, `<git common dir>/lookout/` and its own private worktrees: it
never checks out, stashes, resets or touches your index or branches.

The full reference is `:help lookout`.

## The overlay

Every file of the current directory's repository gets a gutter sign on each line an open PR
changes, and a label on the first line of each changed region:

| Sign | Meaning |
|---|---|
| `▍` | the PR changes exactly this line |
| `┆` | the PR changes lines that have since been rewritten here (nearby) |
| `⌄` | the PR adds lines after this one |

Colours tell open, draft and your own PRs apart. The PR of the branch you have checked out is
left out: the overlay shows the *other* PRs touching your code. Unsaved edits are followed as
you type.

The PR index is one GraphQL query; only PR heads that moved are fetched (under
`refs/lookout/pr/`). It refreshes when Neovim gains focus, when you enter a buffer once
`ttl_s` has passed, and on `:Review refresh`. A failed refresh keeps the last good data and the
statusline says `· stale 9m`; each kind of background failure is announced once per session.
No GitHub remote, or no `gh`, switches the overlay off quietly; `:checkhealth lookout` says why.

| Key | Config | Action |
|---|---|---|
| `]p` / `[p` | `keys.next_pr` / `keys.prev_pr` | next / previous PR region |
| `<leader>rp` | `keys.peek` | peek: the PR's change on this line, in a float |
| `<leader>rP` | `keys.picker` | pick among the PRs touching this file, with a preview, then peek |
| `<leader>rv` | `keys.toggle_virt_text` | show or hide the labels (signs stay) |
| `<leader>rb` | `keys.blame_pr` | which PR (or commit) last changed this line |

In the peek float: `<Tab>` / `<S-Tab>` cycle the PRs on the line, `o` opens the review at this
file and line, `y` copies the PR's URL, `q` or `<Esc>` closes. A blame answer uses the same
float; its `o` opens the review of that PR or commit.

## Reviews

| Command | Reviews |
|---|---|
| `:Review` | your branch's open PR; on the default branch, what landed since your last look; on any other branch (or a detached HEAD), the branch against its merge base, unsaved edits included |
| `:Review 142`, `:Review #142`, `:Review <PR URL>` | that PR, open, merged or closed |
| `:Review <sha>` | one commit (7 or more hex characters) |
| `:Review since [<rev>]` | the catch-up on the current branch, from `<rev>` or from your last look; the first time, pick a start among recent merges |
| `:Review pick` | a picker of open PRs: review requested from you first, then yours, then the rest |
| `:Review worktree` | the current open-PR review, reopened in a private checkout with real, editable files |
| `:Review refresh` | refresh the PR index now |
| `:Review done` | mark the current catch-up done: your last look moves to the head it reviewed |
| `:Review close` | close the current review tab (`:tabclose` works too) |
| `:Lookout log` | the last 200 git and gh runs, with the session's notes and the traceback of any bug lookout hit in a session's work |

A review opens in a new last tab. The first file shows on the right, then the panel appears on
the left:

```
#142 refactor auth
alice → main · ✓ checks · checked out
⚠ local +2 / PR +1 (reviewing PR head)
↻ 3 commits since your last look [i]
▸ Description
Files  3/7 viewed
  ✓ M src/auth.ts  💬1  +12 −4
    M src/user.ts  +3 −1
  …
Threads  2 open · 1 resolved
Pending  1 draft
Outdated  0
▸ Commits (4)
```

Every panel line does something on `<CR>`: a file opens in the pane (on the file the pane
already shows, `<CR>` walks to its next change), a thread opens the thread view, a draft its
composer, a commit narrows the review to it (`<BS>` widens back; the pane follows, on the same
file when that commit changed it), a section header folds, and the first two lines open the PR,
commit or branch in the browser. The right pane shows the
diff inline over the file (deleted lines as virtual lines, so line numbers stay honest); `t`
switches to a side-by-side split. A PR you have checked out is reviewed on your real files,
with LSP and `:w`; any other open PR in read-only buffers, until `:Review worktree`.

### Review keys

Defaults, each remappable through its config name or disabled with `false`. `g?` in the panel
lists the keys active for the review at hand.

| Key | Config | Where | Action |
|---|---|---|---|
| `]c` / `[c` | `keys.next_hunk` / `keys.prev_hunk` | tab | next / previous hunk (both windows in split mode) |
| `]f` / `[f` | `keys.next_file` / `keys.prev_file` | tab | next / previous file |
| `]u` | `keys.next_unviewed` | tab | next unviewed file |
| `]t` / `[t` | `keys.next_thread` / `keys.prev_thread` | tab | next / previous thread or draft |
| `K` | `keys.thread_peek` | tab | peek the threads on the line, else LSP hover |
| `gF` | `keys.goto_worktree` | tab | open this line of your working tree's file, in a new tab |
| `gx` | `keys.browse` | tab | open the PR, commit, thread or line on GitHub |
| `t` | `keys.toggle_layout` | tab | inline ↔ side-by-side (`<leader>rt` in editable files) |
| `c` | `keys.comment` | tab | comment on the line or Visual range (`<leader>rc` in editable files) |
| `S` | `keys.suggest` | tab | suggest a change to the lines (`<leader>rS` in editable files) |
| `C` | `keys.file_comment` | tab | comment on the file (`<leader>rC` in editable files) |
| `<CR>` | `keys.open` | panel | open the line (see above) |
| `<BS>` | `keys.widen` | panel | widen a narrowed or interdiff view back to the whole review |
| `=` | `keys.expand_diff` | panel | expand or collapse the file's diff in the panel |
| `<Space>` | `keys.toggle_viewed` | panel | toggle viewed, then go to the next unviewed file |
| `s` | `keys.submit` | panel | submit the review (PRs) |
| `R` | `keys.refresh` | panel | refresh the review |
| `i` | `keys.interdiff` | panel | only what changed since your last review (open PRs) |
| `D` | `keys.caught_up` | panel | mark the catch-up done (catch-ups) |
| `y` | `keys.copy_notes` | panel | copy the local notes as markdown (commits, branches, catch-ups) |
| `g?` | `keys.help` | panel | list the review keys |
| `q` | `keys.close` | panel | close the review |

In editable files (checked-out PRs, private checkouts, branch reviews and catch-ups) the bare
`c`, `S`, `C` and `t` would shadow Vim's own keys, so there they are `<leader>rc`, `<leader>rS`,
`<leader>rC` and `<leader>rt`, configured on their own under `keys.worktree`.

### Comments, drafts and submitting

On a PR, `c`, `S` and `C` open a composer float: `<C-s>` or `:w` saves the draft, `q` keeps it
and closes, `:q!` discards it; one closed with nothing written is not kept. Drafts are anchored to the PR's pushed head and stored on disk
until you submit; when the code under one changes they follow it, or land in the panel's
Outdated section with the code they were written on, never on different code. Commenting on
the lines a draft now stands on resumes it. A thread opens in a thread view: type a reply,
`<C-s>` (or `:w`) posts it, `<C-r>` toggles resolved, `q` closes.

`s` opens the submit view: `<Tab>` chooses Comment, Approve or Request changes (only Comment on
your own PR and on merged or closed ones), `<C-s>` posts everything as one review, `q` cancels
and keeps the body you typed for the next `s`.
A draft written before a push goes on the line its code is on now. Drafts GitHub cannot place on
the diff go into the review body, quoted with their code, and so do comments on a whole file,
which a GitHub review takes no other way; the view lists them before you confirm. Submission is
exactly once: when GitHub gives no answer, the next `s` first asks GitHub whether the review
arrived and never posts it twice, nor as another account than the one it was written as.

On a commit, branch or catch-up the same keys write local notes; `y` copies them as markdown.

## Install

Requires Neovim 0.10 or later (LuaJIT, as every official build), git (2.40 or later for
`.gitattributes`-based generated-file detection), and the GitHub CLI, logged in
(`gh auth login`). git must be able to fetch from the GitHub remote without asking: for an
`https://` remote, `gh auth setup-git` gives it `gh`'s login. Optional:
[telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) for pickers with previews,
[vim-fugitive](https://github.com/tpope/vim-fugitive) and
[relay.nvim](https://github.com/peterstorm/relay.nvim).

```lua
-- lazy.nvim
{
  "peterstorm/lookout.nvim",
  main = "lookout",
  event = "VeryLazy",
  opts = {},
}
```

`require("lookout").setup(opts)` starts it; calling it again with the same options changes
nothing, and with other options closes the open review tabs and rebuilds everything (or changes
nothing, and says so, while one of them holds text you have not saved or sent). An invalid option is named in one message and lookout runs with the defaults.

`:checkhealth lookout` shows what is reachable, each problem with how to fix it: setup, `gh` and
the account logged in to the repository's host, the GitHub repository in use and how it was
chosen, its open-PR index (and how many PRs `max_prs` leaves out), private checkouts kept because
removing them would lose work, Neovim, git and LuaJIT `ffi`, the last failed run of each kind and operation, and the
optional integrations:

- **relay.nvim**: active, not active, or failed to load (a warning). When active, the relay keys
  that send review context in review files and thread floats, each with its action
  (`\as draft, \aa ask`), and that lookout never posts or drafts what an agent writes; or, when
  relay's keymaps are off, that none of its selection keys is mapped.
- **vim-fugitive**: active or not; when active, `:Gdiffsplit` / `:GBrowse` in read-only review
  files and blame-to-PR in its blame buffers through `keys.blame_pr`.
- **telescope.nvim**: active, not active (pickers fall back to `vim.ui.select`), or failed to
  load (a warning; pickers use `vim.ui.select` meanwhile).

## Configuration

The defaults:

```lua
require("lookout").setup({
  include_drafts = true,     -- draft PRs in the overlay (drawn dimmer)
  max_prs = 200,             -- open PRs indexed; :checkhealth says how many are left out
  ttl_s = 120,               -- entering a buffer refreshes once this has passed
  debounce_ms = 150,         -- after an edit, before the overlay and a branch review follow it
  virt_text = true,          -- overlay labels shown at start
  timeouts = {
    gh_ms = 30000,           -- one GitHub API call
    fetch_ms = 120000,       -- one git fetch of PR heads
    git_ms = 10000,          -- one local git command
    submit_ms = 60000,       -- a review submission; past it the outcome is unknown
  },
  repos = {},                -- [toplevel or "owner/name"] = remote name or "owner/name"
  generated = { lockfiles = { "package-lock.json", "yarn.lock", "Cargo.lock", --[[ … ]] } },
  keys = {
    next_pr = "]p", prev_pr = "[p", peek = "<leader>rp", picker = "<leader>rP",
    toggle_virt_text = "<leader>rv", blame_pr = "<leader>rb",
    -- every review key by its config name above, e.g. comment = "c", submit = false
    worktree = { comment = "<leader>rc", suggest = "<leader>rS",
                 file_comment = "<leader>rC", toggle_layout = "<leader>rt" },
    views = {
      peek = { next = "<Tab>", prev = "<S-Tab>", yank = "y", open = "o", close = "q", close_alt = "<Esc>" },
      thread = { send = "<C-s>", toggle_resolved = "<C-r>", close = "q" },
      composer = { save = "<C-s>" },
      submit = { next_event = "<Tab>", confirm = "<C-s>", cancel = "q" },
      help = { close = "q" },
      log = { close = "q" },
    },
  },
})
```

Any key can be `false` to leave it unmapped. Two actions of one place may not share a key: the
setup message names both. `repos` picks the GitHub repository a checkout reviews; without it,
lookout uses the remote of `origin`'s fork parent when you have one, else `origin`.
`generated.lockfiles` replaces the default list of lockfile names collapsed in the panel
(files marked `linguist-generated` are collapsed too).

## Statusline and tabline

```lua
require("lookout").overlay_status() -- "⎇ 3 PRs", "⎇ 3 PRs · stale 9m", or ""
require("lookout").review_status()  -- "#142 · 3/7 · 1 draft" in a review tab, else ""
```

Each review tab also carries its summary in `t:lookout_label`. lookout fires `User` events
when these change, so redraw on them:

```lua
vim.o.statusline = "%f %{v:lua.require'lookout'.overlay_status()} %{v:lua.require'lookout'.review_status()}"

vim.api.nvim_create_autocmd("User", {
  pattern = { "LookoutRefreshed", "LookoutOverlayChanged", "LookoutReviewChanged" },
  callback = function() vim.cmd.redrawstatus() end,
})
vim.api.nvim_create_autocmd("User", {
  pattern = "LookoutReviewChanged",
  callback = function() vim.cmd.redrawtabline() end,
})
```

`:help lookout-statusline` has a tabline function that uses `t:lookout_label`.

## Integrations

- **Telescope**: the PR pickers and the catch-up start picker use it when it loads (a lazily
  loaded Telescope is picked up); otherwise `vim.ui.select` with a preview float.
- **vim-fugitive**: read-only files are fugitive's own `fugitive://` buffers, so `:Gdiffsplit`
  and `:GBrowse` work in them. In `:Git blame` buffers the blame key (`keys.blame_pr`) shows
  the PR that brought the line's commit, else the commit; a line naming no commit and a blame
  of another repository than the current directory's (a submodule's included) are each refused
  with one error line.
- **relay.nvim**: relay's own keys, in a review tab's files and thread floats, send PR-aware
  items, each followed by a line naming the PR (or commit, branch, catch-up), its base, its
  head and the `git diff` (a commit's `git show`) that shows the change. A real file sends a
  reference to the file under review (relative to Neovim's directory, absolute outside it, as
  relay names files), or its lines as text while it has unsaved changes. A read-only file sends
  its lines' origin, naming the commit you see (a PR's base side: the merge base), and a fenced
  diff: the hunks of the review's diff that overlap the selection, else the selected lines as unchanged context, and
  for a root commit the whole file as one added hunk. GitHub comments are quoted with their author. lookout adds no
  key of its own. Two accepted limits: the ask list is relay's default questions, not your
  own (relay exposes no live configuration), and a basket item from a real file goes as
  text, not a reference.

## Where state lives

Drafts, viewed marks and notes: one JSON file per review under
`<git common dir>/lookout/reviews/`, shared by every worktree and merged item by item, so two
Neovims keep each other's items as long as both can parse them (an edit replaced unseen is
announced). An edit shows at once and is written in the background; quitting waits for it.
The file is locked with `flock` while written; on NFS `flock` may not hold, so keep the
repository on a local disk when two machines review it at once. A review file that is not
lookout's JSON, holds a submission record lookout cannot parse, or was written by a newer
lookout is announced once and the review is read-only.

**A stored item that fails parsing is lost.** Every read parses each draft, viewed mark, note
and refused reply on its own. One that fails (a hand edit, or a field another lookout build
writes and this one rejects) is dropped at load: the rest of the file is used and the drop is one
line in `:Lookout log`. The next write by any session that dropped it rebuilds the file from what
parsed, so the item is erased from disk for good, and the session that wrote it is not told. For a
draft, a note or a reply not yet sent lookout says so once per file, naming the file, so you can copy it before that write
([ADR-0026](docs/adr/0026-stored-files-parsed-at-boundary.md)).

Refs, under `refs/lookout/`: `pr/<repo>/<n>`, `base/<repo>/<n>`, `reviewed/<repo>/<n>` (your last
reviewed head, for `i`), `checkout/<repo>/<n>` (the PR head a private checkout was last seen at),
`rescued/<repo>/<n>` (your commits of a private checkout that could not be made again),
`commit/<oid>` and `last-look/<branch>` (for catch-ups). `<repo>` names the GitHub repository, so
worktrees that review different ones never share a PR's. Private checkouts live under
`<git common dir>/lookout/worktrees/`; one is removed when its PR closes, unless it has uncommitted
changes, changes unsaved in any Neovim, files git ignores (a `.env`, installed packages), or commits that no branch, tag
or remote branch holds (`:checkhealth lookout` lists those). Real files in private checkouts follow your `'modeline'` setting like any file you open;
every buffer lookout makes itself has modelines off.

## Development

`nvim -l tests/run.lua --all` runs the suite with no dependencies beyond git; optional plugins
come pinned from `tests/deps.lock` (`scripts/fetch-test-deps.sh`). `LOOKOUT_SEED` varies the
property inputs. `nvim -l scripts/typecheck.lua` runs LuaLS over `lua/` and fails on a diagnostic that
`scripts/typecheck-baseline.txt` does not count (Neovim 0.10.4 and the LuaLS version CI pins). `bun test scripts/` tests the two scripts: Loom's runner (`scripts/loom-test.ts`)
and the dependency fetcher, both run as processes against a stub `nvim` or local repositories. Design: [`docs/plans/2026-12-11-lookout-design.md`](docs/plans/2026-12-11-lookout-design.md).

## Licence

[MIT](LICENSE)
