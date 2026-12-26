---@meta lookout.types.relay
-- CT-12 contract types: what lookout hands relay.nvim when relay's own keys are pressed in a review
-- buffer or a peek float (AD-10, FR-151, FR-152, NFR-012). Declarations only. Frozen after its Wave
-- Gate; only an operator Contract Revision changes this file. No file requires this module, and
-- implementation files never redeclare these names.
--
-- Names used here and declared by their own contracts: lookout.ReviewTarget, lookout.Actor
-- (types/target.lua, CT-4); lookout.Sha, lookout.RepoPath (types/overlay.lua, CT-2); lookout.LineRange
-- (types/mapping.lua, CT-1); lookout.ThreadAnchor (types/comments.lua, CT-6). relay.Item and
-- relay.Range are relay.nvim's own types (lua/relay/core/item.lua), used as relay declares them:
-- lookout requires no change to relay (FR-151).
--
-- Text rules. core/relay_item.lua is the only builder of what reaches an agent (AD-8), and every
-- string it builds follows them:
--   * <short> is a SHA's first 7 hex digits. <sha>, and every SHA inside a git command, is the full SHA.
--   * <range> is `<first>-<last>`, or `<first>` alone when first == last (relay's own rendering).
--   * Text from GitHub or git that sits on one line (a PR title, a commit subject, an author name, a
--     login, a branch name) is `single_line(sanitize(s))` (core/text.lua): one line, no control
--     character.
--   * Text from GitHub that spans lines (a comment body) keeps its line breaks: it is split on "\n" and
--     each line is `sanitize`d.
--   * A login is the Actor's login. Actor `unknown` reads `unknown` in a context line and `ghost`
--     (GitHub's name for a deleted account) in an attribution.
--   * The parts of a context line are joined by " · " (space, U+00B7, space).

-- Context: who and what a selection belongs to (AD-10) ------------------------------------------------
--
-- A context is built for one path of one review target and owns that path: the `-- <path>` of its line
-- and the PRs a catch-up names are both of `path`, so a context cannot be rendered for another file.

---One PR as a context line names it: `PR #<n> "<title>" by <login>`.
---@class lookout.RelayPr
---@field number integer
---@field title string            as GitHub returned it; single-lined when rendered
---@field author lookout.Actor

---An open, merged or closed PR (ReviewTarget open_pr, merged_pr, closed_pr). Its line:
---`PR #<n> "<title>" by <login> · base <base short> · head <head short> · see: git diff <base>...<head> -- <path>`
---@class lookout.RelayPrContext
---@field kind "pr"
---@field path lookout.RepoPath
---@field pr lookout.RelayPr
---@field base lookout.Sha        the PR's base commit (PrCore.base_oid), as the three-dot git diff takes it;
---                               the base side's lines come from its merge base with `head`
---@field head lookout.Sha        the PR's head commit (PrCore.head_oid)

---A catch-up (ReviewTarget since_last_look). `prs` holds, in range order and once each, the merged PRs
---whose group changed `path`; empty when only direct pushes changed it. Its line, with PRs:
---`Catch-up on <branch>: PR #<n> "<title>" by <login>, PR #<m> "<title>" by <login> · base <from short> · head <to short> · see: git diff <from>..<to> -- <path>`
---and with none:
---`Catch-up on <branch>: direct pushes, no PR · base <from short> · head <to short> · see: git diff <from>..<to> -- <path>`
---@class lookout.RelayCatchUpContext
---@field kind "catch_up"
---@field path lookout.RepoPath
---@field branch string
---@field from lookout.Sha        the last-look point (or the `since` revision)
---@field to lookout.Sha          the reviewed head
---@field prs lookout.RelayPr[]

---A branch without a PR (ReviewTarget branch): its head is the working tree, unsaved buffers included
---(FR-064). Its line:
---`Branch <branch>, no PR · base <merge_base short> (merge base with <base_branch>) · head: working tree, unsaved edits included · see: git diff <merge_base> -- <path>`
---@class lookout.RelayBranchContext
---@field kind "branch"
---@field path lookout.RepoPath
---@field branch string
---@field base_branch string      the default branch the merge base is taken with
---@field merge_base lookout.Sha

---One commit (ReviewTarget commit). Its line:
---`Commit <short> "<subject>" by <author> · base <parent short> · head <short> · see: git show <short> -- <path>`
---and for a root commit `base none (root commit)` in place of `base <parent short>`.
---@class lookout.RelayCommitContext
---@field kind "commit"
---@field path lookout.RepoPath
---@field sha lookout.Sha
---@field parent lookout.Sha?     nil: a root commit
---@field subject string
---@field author string           the author's name as git records it (CommitTarget.author): git names no
---                               GitHub account, so this is no lookout.Actor

---What a context line says about a review, one variant per kind of target: total over ReviewTarget, so
---no target sends an empty or invented PR field.
---@alias lookout.RelayContext
---| lookout.RelayPrContext
---| lookout.RelayCatchUpContext
---| lookout.RelayBranchContext
---| lookout.RelayCommitContext

-- Selections: what relay's key was pressed on -------------------------------------------------------
--
-- A selection's repository path is its context's. What it adds is what only the pane knows: where a real
-- file is on disk, and the commit a read-only buffer shows.

---Which side of the target's diff a read-only buffer shows.
---@alias lookout.RelaySide "head" | "base"

---Whole lines of a real file under the review's root (a checked-out PR, lookout's private checkout of
---one, a catch-up or a branch review). `lines` are the selected lines as the buffer holds them, unsaved
---edits included: they go as text when the file is not `saved`, and into relay's basket (AD-10's accepted
---limit).
---@class lookout.RelayFileSelection
---@field kind "file"
---@field path string             the file under review as the agent reads it (relay_item.display_path of its
---                               real path): relative to Neovim's cwd when under it, absolute otherwise
---@field saved boolean           the file on disk holds these lines: the buffer is unmodified and the file there
---@field filetype string         the buffer's
---@field range lookout.LineRange
---@field lines string[]          #lines == range.last - range.first + 1

---What a read-only selection's diff block holds: never empty.
---  hunks:     the unified-diff lines of the target's hunks that overlap the range, each hunk with its
---             `@@` header
---  unchanged: no change overlaps the range; the selected lines, each sent as a diff context line
---             (prefixed with one space)
---@alias lookout.RelayDiff
---| { kind: "hunks", lines: string[] }
---| { kind: "unchanged", lines: string[] }

---Lines of a read-only object buffer: content at a commit that is not on disk.
---@class lookout.RelayObjectSelection
---@field kind "object"
---@field side lookout.RelaySide
---@field commit lookout.Sha      the commit whose lines the buffer shows: head is the PR's `head`, the
---                               catch-up's `to`, the commit's `sha`; base is the merge base of the PR's `base`
---                               and `head`, the catch-up's `from`, the commit's `parent`, the branch's `merge_base`
---@field range lookout.LineRange
---@field diff lookout.RelayDiff

---A read-only selection of a branch review: only its base is a commit, its head is the working tree
---(sent as a RelayFileSelection).
---@class lookout.RelayBaseObjectSelection : lookout.RelayObjectSelection
---@field side "base"

---One comment of a GitHub thread, as GitHub returned it.
---@class lookout.RelayQuote
---@field author lookout.Actor
---@field body string

---A GitHub thread (a peek float or the thread view). Non-empty by shape: the opener, then its replies.
---`anchor` is the thread's own (types/comments.lua): on lines, on the file, or outdated.
---@class lookout.RelayThreadSelection
---@field kind "thread"
---@field anchor lookout.ThreadAnchor
---@field opener lookout.RelayQuote          the thread's first comment
---@field replies lookout.RelayQuote[]       every later comment, oldest first

-- What is sent: a context with a selection its review can hold ------------------------------------------
--
-- Threads exist only on PRs; a branch review's head is the working tree; a commit review shows no real
-- file. A root commit has no base side, so its review offers no base selection.

---@alias lookout.RelaySend
---| { context: lookout.RelayPrContext, selection: lookout.RelayFileSelection | lookout.RelayObjectSelection | lookout.RelayThreadSelection }
---| { context: lookout.RelayCatchUpContext, selection: lookout.RelayFileSelection | lookout.RelayObjectSelection }
---| { context: lookout.RelayBranchContext, selection: lookout.RelayFileSelection | lookout.RelayBaseObjectSelection }
---| { context: lookout.RelayCommitContext, selection: lookout.RelayObjectSelection }

-- Items: what relay sends ----------------------------------------------------------------------------------

---relay.Item's ref variant: the agent reads `path` itself, from its own cwd.
---@alias lookout.RelayRef { kind: "ref", path: string, range: relay.Range }

---relay.Item's text variant with no `range`: the origin already names the lines. relay renders it as
---the origin on a line of its own, then `text` fenced with `lang`.
---@alias lookout.RelayText { kind: "text", origin: string, lang: string, text: string }

---What one key press sends: never empty, by shape. Always the selection's item, then the context item
---`{ kind = "text", origin = "review context", lang = "", text = context_line(context) }`. The
---selection's item, per selection kind:
---  file    saved: `{ kind = "ref", path = selection.path, range = selection.range }`; not saved:
---          `{ kind = "text", origin = "<selection.path>:<range> (unsaved)", lang = filetype, text }`, `text`
---          the selected lines, each `sanitize`d, since the file on disk holds others
---  object  `{ kind = "text", origin, lang = "diff", text }`: `text` is the RelayDiff's lines joined by
---          "\n"; `origin` for a PR context is `#<n>:<path>:<range> (<side> <commit>)` (AS-071's head form
---          `#142:src/auth.ts:40-62 (head <sha>)`), for every other context `<commit short>:<path>:<range>`
---  thread  `{ kind = "text", origin, lang = "markdown", text }`: `text` is `quote_github` of the opener
---          then of each reply, joined by a blank line, so no GitHub-authored text goes unattributed
---          (NFR-012); `origin` is `#<n>:<path>:<range> (GitHub thread)` on lines, `#<n>:<path> (GitHub
---          thread on the file)` for a file-level thread, `#<n>:<path>:<original range> (GitHub thread,
---          outdated)` for an outdated one
---@alias lookout.RelayItems
---| [lookout.RelayRef, lookout.RelayText]
---| [lookout.RelayText, lookout.RelayText]

-- Pure module signature ---------------------------------------------------------------------------------

---core/relay_item.lua: pure, the only builder of text sent to an agent (AD-8, AD-10).
---
---`quote_github(author, body)` is `Written by @<login> on GitHub, not by me:`, a newline, then `body`
---fenced with core/text.lua's `fence_for(body)` (longer than every backtick run in it, so the body
---cannot close its fence), each body line sanitized and its line breaks kept.
---
---`text_item(send)` is `items(send)[1]`, but for a saved real file, whose lines it gives as text under the
---origin `<path>:<range>`: relay's basket takes no ref.
---@class lookout.RelayItemModule
---@field context fun(target: lookout.ReviewTarget, path: lookout.RepoPath): lookout.RelayContext   -- total over ReviewTarget
---@field context_line fun(ctx: lookout.RelayContext): string                                        -- one line, per the variant's format above
---@field items fun(send: lookout.RelaySend): lookout.RelayItems
---@field text_item fun(send: lookout.RelaySend): lookout.RelayText
---@field quote_github fun(author: lookout.Actor, body: string): string
---@field display_path fun(path: string, cwd: string): string   -- relative when under cwd, else as it is; as relay's own display_path
