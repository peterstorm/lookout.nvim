---@meta
-- CT-6 Threads and drafts: GitHub review threads, durable drafts, local notes, refused replies, the
-- composer and thread view models, and the Comments orchestrator's ports (plan: "Comments
-- orchestrator"; AD-1, AD-6, AD-20, AD-24, AD-27; FR-050 to FR-053, FR-105). Declarations only: no file
-- requires this module, and implementation files never redeclare these names.
--
-- Names used here and declared by their own contracts: lookout.Result, lookout.Callback, lookout.Token,
-- lookout.NotifyFn (types/errors.lua, CT-10); lookout.LineRange, lookout.Drift, lookout.Relocation
-- (types/mapping.lua, CT-1); lookout.Sha, lookout.RepoPath, lookout.ObjectStore (types/overlay.lua,
-- CT-2); lookout.Actor (types/target.lua, CT-4); lookout.ReviewHandle (types/review.lua, CT-5);
-- lookout.SubmitPlan, lookout.ReviewSummary, lookout.PermittedEvent, lookout.SubmitView
-- (types/submit.lua, CT-7); lookout.Config (core/config.lua).
--
-- What CT-6's acceptance tests observe (tests/acceptance/comments_spec.lua) is declared in the sections
-- "On screen" and "The GitHub boundary" below; the rest is the cross-module surface consumers import.
--
-- Trust boundaries. The invariants stated on these shapes hold for every value a consumer receives, and
-- no consumer re-checks them: a value is built either by a pure constructor declared here (drafts.start,
-- drafts.with_text, drafts.to_file) or by the parser at its boundary, which drops what breaks them
-- (AD-26). Stored drafts and refused replies are parsed by core/store_parse.lua when the review file is
-- read; GitHub's threads by core/gh_parse.lua, which drops a thread whose comments list is empty. This
-- file declares no parser.
--
-- Discriminants. Every union whose variants differ in being on a whole file or on lines of it uses
-- `kind = "file"` and `kind = "lines"`: Note, PlacedDraft, PlacedNote (and types/submit.lua's
-- InlineThread). Draft alone splits its lines variant three ways, because the three carry different
-- fields: "line" (one line, `line`, as GitHub's single-line comment), "range" (`range`, two or more
-- lines) and "suggestion" (`range` and `replacement`). Draft's kinds are declared once, by its variants.

-- Sides ----------------------------------------------------------------------------------------------------

---GitHub's diff side: RIGHT is the PR head's file, LEFT the base's.
---@alias lookout.Side "LEFT" | "RIGHT"

-- Drafts (FR-052, FR-105) ----------------------------------------------------------------------------------
--
-- A draft is a review comment not yet submitted, stored in the review document (types/store.lua's
-- `drafts` section, keyed by `id`). Every draft is written against one commit, `commit`, the head the
-- tab had loaded, and every draft names its `side`. A line draft's numbers count lines of its side's
-- file as the tab showed it for that head: RIGHT, the head's file at `commit`; LEFT, the base's file
-- GitHub diffed `commit` against (the merge base). A line draft keeps `snapshot`, the code it was
-- written against (#snapshot == the lines it covers, FR-105), so an outdated draft can quote it without
-- reading git. Relocation is never stored: drafts.place computes it (AD-6).

---A file-level comment (C, or an outdated draft posted as a file-level comment).
---@class lookout.FileDraft
---@field kind "file"
---@field id string
---@field path lookout.RepoPath
---@field side lookout.Side
---@field commit lookout.Sha
---@field body string

---A comment on one line (c on a line).
---@class lookout.LineDraftOne
---@field kind "line"
---@field id string
---@field path lookout.RepoPath
---@field side lookout.Side
---@field commit lookout.Sha
---@field line integer
---@field snapshot string[]     exactly one line: the code at `line`
---@field body string

---A comment on a range of two or more lines (c on a visual range).
---@class lookout.LineDraftRange
---@field kind "range"
---@field id string
---@field path lookout.RepoPath
---@field side lookout.Side
---@field commit lookout.Sha
---@field range lookout.LineRange   range.first < range.last
---@field snapshot string[]         the code in range, #snapshot == range.last - range.first + 1
---@field body string

---A suggested change (S on a line or a visual range): always on the PR head's side, so `side` admits
---RIGHT only. `replacement` is what the suggestion block proposes for the lines of `range`; `body` is
---the text outside the block.
---@class lookout.SuggestionDraft
---@field kind "suggestion"
---@field id string
---@field path lookout.RepoPath
---@field side "RIGHT"
---@field commit lookout.Sha
---@field range lookout.LineRange   first == last for a single line
---@field snapshot string[]         the code in range
---@field replacement string[]      the proposed lines (possibly none: delete the range)
---@field body string

---A draft on lines: it can be placed on, or go outdated from, the code it was written against.
---@alias lookout.LineDraft lookout.LineDraftOne | lookout.LineDraftRange | lookout.SuggestionDraft

---Every draft kind (AD-27): a file-level draft carries no lines, a line draft never lacks them.
---@alias lookout.Draft lookout.FileDraft | lookout.LineDraft

-- Local notes (FR-107, Phase 7) ----------------------------------------------------------------------------

---What a note is anchored to: a commit (commit and catch-up reviews), or the working tree (branch reviews).
---@alias lookout.NoteRev { kind: "commit", sha: lookout.Sha } | { kind: "worktree" }

---@class lookout.FileNote
---@field kind "file"
---@field id string
---@field path lookout.RepoPath
---@field rev lookout.NoteRev
---@field body string

---@class lookout.LinesNote
---@field kind "lines"
---@field id string
---@field path lookout.RepoPath
---@field rev lookout.NoteRev
---@field range lookout.LineRange
---@field snapshot string[]     the code in range when the note was written
---@field body string

---@alias lookout.Note lookout.FileNote | lookout.LinesNote

-- Placement (AD-6, AD-27): computed, never stored ----------------------------------------------------------

---A draft as the tab shows it. A line draft never reaches drawing, the panel or submission unplaced:
---its relocation from its commit to the loaded head is always attached. `anchored` and `drifted` carry
---the range it is drawn on (drifted: the lines moved, the panel marks it ↷); `outdated` lists it in the
---panel's Outdated section quoting its snapshot.
---@alias lookout.PlacedDraft lookout.PlacedFileDraft | lookout.PlacedLineDraft

---@class lookout.PlacedFileDraft
---@field kind "file"
---@field draft lookout.FileDraft

---@class lookout.PlacedLineDraft
---@field kind "lines"
---@field draft lookout.LineDraft
---@field relocation lookout.Relocation

---@alias lookout.PlacedNote
---| { kind: "file", note: lookout.FileNote }
---| { kind: "lines", note: lookout.LinesNote, relocation: lookout.Relocation }

-- Threads (FR-050, FR-051) -----------------------------------------------------------------------------------

---One comment of a thread, parsed from GitHub by core/gh_parse.lua.
---@class lookout.ThreadComment
---@field id string              GitHub's node id
---@field database_id integer
---@field author lookout.Actor   a deleted account is { kind = "unknown" }
---@field body string            markdown, as written
---@field created_at integer     epoch seconds
---@field url string             https://<host>/<owner>/<name>/pull/<n>#discussion_r<database_id>

---Where GitHub places a thread on the PR's current diff.
---  lines:    on lines of the `side` file at the PR head (RIGHT) or base (LEFT)
---  file:     a file-level thread (GitHub's subjectType FILE)
---  outdated: GitHub no longer places it (its `line` is null); `original` is where it was written
---@alias lookout.ThreadAnchor
---| { kind: "lines", side: lookout.Side, range: lookout.LineRange }
---| { kind: "file" }
---| { kind: "outdated", original: lookout.LineRange }

---A GitHub review thread. `comments` is never empty, oldest first; the first is the thread's opener.
---@class lookout.Thread
---@field id string              GitHub's node id (PRRT_…)
---@field path lookout.RepoPath
---@field anchor lookout.ThreadAnchor
---@field resolved boolean       GitHub's state as last read or answered; never set before GitHub answers
---@field comments lookout.ThreadComment[]

---A reply GitHub refused (AS-041, FR-051): its text is kept in the thread's reply area and stored like a
---draft (types/store.lua's `refused` section, keyed by `id`), so it survives restarts. `id` is the
---thread's own node id, so the store holds at most one per thread: a later refusal on the same thread
---replaces it (put_refused), and delete_refused names the thread. It ends when a retry posts or the
---user discards it with :q! in the reply area (AD-24). A refused resolve or unresolve keeps nothing, so
---no record of one can exist.
---@class lookout.RefusedReply
---@field id string              the refused thread's node id (PRRT_…): the record's key
---@field text string            the reply as typed
---@field reason string          GitHub's reason, as shown in the one message

-- On screen: signs (AS-038, FR-050) -------------------------------------------------------------------------
--
-- In every buffer of a review tab that shows a file (object buffers and checked-out files), each thread
-- placed on that file's lines and each placed (not outdated) draft gets a sign: an extmark in a namespace
-- whose name starts with "lookout", on the first line of its range, whose sign_hl_group is one of
-- lookout.ThreadSignHl. setup defines the three groups with pairwise-distinct definitions, and the three
-- states use pairwise-distinct sign_text, so open, resolved and pending read apart with and without
-- colour. ]t / [t move the cursor to the next / previous line carrying one of these signs.

---@alias lookout.ThreadSignState "open" | "resolved" | "pending"   -- pending: my draft

---@alias lookout.ThreadSignHl
---| "LookoutThreadOpen"
---| "LookoutThreadResolved"
---| "LookoutThreadPending"

---One sign: its line in the file shown and what it marks.
---@class lookout.ThreadSign
---@field line integer
---@field state lookout.ThreadSignState

-- On screen: the panel's comment sections (CT-5 fixes the section headers) -----------------------------------
--
-- core/panel.lua renders these entries; each carries a PanelAction (types/review.lua): `thread` for a
-- thread entry, `draft` for a Pending or Outdated entry. Two spaces separate the parts.
--   Threads   header "Threads  <open> open · <resolved> resolved"; one entry per thread, in path and line
--             order:  "  <mark> <path>:<line>  <author>: <first line of the first comment>"
--             <mark> is lookout.ThreadStateMark; <author> the login, or "unknown"; a file-level thread
--             has no ":<line>", an outdated one reads "<path>:<original first line> (outdated)".
--   Pending   header "Pending  <n> draft(s)"; one entry per placed draft that is not outdated:
--             "  <path>:<line>[-<last>][ ↷]  <first body line>", ↷ when its lines moved (drifted);
--             a file-level draft reads "  <path>  <first body line>".
--   Outdated  header "Outdated  <n>"; one entry per outdated draft, "  <path>:<line>[-<last>]  <first body
--             line>", followed by its snapshot, each line as "    > <code>" (FR-053, FR-105).
-- On an Outdated entry: <CR> opens the composer on the draft (edit; :q! there deletes it); C opens the
-- file-level composer for its path prefilled by drafts.to_file, and saving it replaces the outdated draft
-- by that file-level draft (AS-046).

---The state mark of a thread entry in the panel: open, resolved.
---@alias lookout.ThreadStateMark "●" | "✓"

-- The composer (AS-042, AS-043) -----------------------------------------------------------------------------
--
-- A float (shell/composer.lua, through safe_buf, buftype=acwrite) opened below the commented line. Its
-- window title is ComposerModel.title. The code shows as virtual lines of the composer buffer (or in a
-- lookout float beside it), never as editable text: the buffer holds only what the user writes.
--   <C-s> (keys.views.composer.save) or :w   store the draft (the float stays open)
--   q                                         store the text as it is and close
--   :q!                                       delete the draft and close
--   any other close (:close, a window command) closes, leaving the draft as last stored
-- Commenting again on a range that has a draft (same path, side and range, or the same file for C)
-- resumes that draft: the composer opens holding its text.

---What a comment key asks for, on the file shown where it was pressed: c on the cursor line or a visual
---range (the side shown), S likewise (always the head's side), C on the whole file.
---@alias lookout.ComposeRequest
---| { kind: "comment", path: lookout.RepoPath, side: lookout.Side, range: lookout.LineRange }
---| { kind: "suggestion", path: lookout.RepoPath, range: lookout.LineRange }
---| { kind: "file", path: lookout.RepoPath, side: lookout.Side }

---Where the composer opens: below `line` of window `win`.
---@class lookout.ComposerAnchor
---@field win integer
---@field line integer

---What shell/composer.lua draws, built by drafts.composer_model.
---@class lookout.ComposerModel
---@field draft lookout.Draft     the draft written: a fresh one, or the one resumed
---@field title string            "<path>:<line> (<side>)", "<path>:<first>-<last> (<side>)" for a range,
---                               "<path> (file)" for a file-level draft; e.g. "src/auth.lua:40 (RIGHT)"
---                               (a suggestion's side reads RIGHT)
---@field code string[]           the snapshot's first drafts.CODE_MAX (5) lines; none for a file draft
---@field lines string[]          the buffer's text: the body; for a suggestion the body's lines, then
---                               "```suggestion", the replacement lines, "```"

---What the composer reports. `lines` is the buffer's text.
---@class lookout.ComposerEvents
---@field save fun(lines: string[])      <C-s>, :w
---@field keep fun(lines: string[])      q
---@field discard fun()                  :q!

---@class lookout.ComposerView
---@field open fun(model: lookout.ComposerModel, at: lookout.ComposerAnchor, on: lookout.ComposerEvents)

-- The thread view and peek (AS-039, AS-040, AS-041) -----------------------------------------------------------
--
-- <CR> on a thread entry opens the thread view (shell/thread_view.lua, through safe_buf): the
-- conversation rendered by threads.markdown in a buffer with filetype markdown, and a reply area (a
-- buffer with buftype=acwrite) that holds the cursor when the view opens. Its keys (keys.views.thread):
--   <C-s>  post the reply area's text as a reply at once (FR-051): no draft, no submission; on success
--          the reply shows in the conversation and the reply area empties
--   <C-r>  resolve an open thread, unresolve a resolved one; the view and panel show GitHub's answer
--   q      close the view
-- A refused reply or toggle shows one message, `result.describe(reply_refused{action, reason})`, naming
-- GitHub's reason. A refused reply's text stays in the reply area and is stored as a RefusedReply; after a
-- refused toggle Comments reads the threads again and shows the state GitHub has.
-- K on a line with threads shows them in a float (peek); on a line without, it calls the LSP hover
-- (vim.lsp.buf.hover, looked up at call time).

---What the thread view does to its reply area when it draws a model.
---  leave:   keep what the user typed (a toggle, a refused toggle, a threads re-read)
---  empty:   clear it (a reply posted)
---  restore: set it to a kept refused reply's text (the view opened on a thread that has one, or the
---           reply just refused)
---@alias lookout.ReplyArea
---| { kind: "leave" }
---| { kind: "empty" }
---| { kind: "restore", text: string }

---@class lookout.ThreadViewModel
---@field thread lookout.Thread
---@field markdown string[]       threads.markdown(thread)
---@field reply lookout.ReplyArea

---@class lookout.ThreadViewEvents
---@field send fun(text: string)     <C-s> in the reply area
---@field toggle_resolved fun()      <C-r>
---@field discard fun()              :q! in the reply area: drops a kept refused reply

---@class lookout.ThreadView
---@field show fun(tab: integer, model: lookout.ThreadViewModel, on: lookout.ThreadViewEvents)   opens the thread's view, or updates it when open
---@field peek fun(threads: lookout.Thread[], at: lookout.ComposerAnchor)                       K: a float under the line

-- The GitHub boundary (AD-8) -----------------------------------------------------------------------------------
--
-- Every call is `gh api graphql --input -` with one JSON body { query, variables, operationName }; the
-- stand-in gh answers by operationName, so these names and variables are part of the contract. The
-- answer fields listed are the ones lookout reads, and so the ones an answer must carry; an answer may
-- carry more (GitHub's, and the fixture's: isCollapsed, resolvedBy, viewerCanReply, viewerCanResolve,
-- viewerCanUnresolve, startDiffSide, and on each comment outdated, replyTo, commit.oid and
-- originalCommit.oid), which lookout ignores.
--   LookoutReviewThreads    read; variables { owner, name, number, after? } (CT-5's review world answers
--                           it). data.repository.pullRequest.reviewThreads { totalCount, pageInfo, nodes },
--                           each node { id, isResolved, isOutdated, subjectType, path, diffSide, line,
--                           startLine, originalLine, originalStartLine, comments { nodes { id, databaseId,
--                           author { login }, body, createdAt, url } } }.
--   LookoutAddPullRequestReviewThreadReply (each name is GitHub's mutation, as CT-9, CT-10 and CT-12 serve it)
--                           addPullRequestReviewThreadReply; variables { threadId, body } (body as typed,
--                           byte-equal). data.addPullRequestReviewThreadReply.comment is the posted comment.
--   LookoutResolveReviewThread
--                           resolveReviewThread; variables { threadId }.
--   LookoutUnresolveReviewThread
--                           unresolveReviewThread; variables { threadId }.
--                           Both answer data.<mutation>.thread { id, isResolved }: GitHub's state.
-- GitHub refuses a mutation by answering JSON with a non-empty `errors` list (gh exits non-zero): that is
-- reply_refused{action, reason = errors[1].message}. A call that times out or answers no such JSON is
-- fetch_failed{from = "github"}. After a refused toggle Comments reads LookoutReviewThreads again.

---@alias lookout.CommentsGhOperation
---| "LookoutReviewThreads"
---| "LookoutAddPullRequestReviewThreadReply"
---| "LookoutResolveReviewThread"
---| "LookoutUnresolveReviewThread"

-- Ports (AD-1, AD-24) -------------------------------------------------------------------------------------------

---Comments' subset of lookout.GhPort (types/overlay.lua).
---@class lookout.CommentsGhPort
---@field viewer fun(cb: lookout.Callback<string>)
---@field threads fun(number: integer, cb: lookout.Callback<lookout.Thread[]>)
---@field reply fun(thread_id: string, body: string, cb: lookout.Callback<lookout.ThreadComment>)        the posted comment
---@field set_resolved fun(thread_id: string, resolved: boolean, cb: lookout.Callback<boolean>)           GitHub's state after the call
---@field my_reviews fun(number: integer, login: string, cb: lookout.Callback<lookout.ReviewSummary[]>)
---@field submit_review fun(plan: lookout.SubmitPlan, cb: lookout.Callback<lookout.ReviewSummary>)

---Draws the signs of one file of a tab: the file pane puts them in whichever buffer shows `path` in that
---tab, now and whenever it shows `path` again, and ]t / [t visit their lines.
---@class lookout.SignsView
---@field set fun(tab: integer, path: lookout.RepoPath, signs: lookout.ThreadSign[])

---@class lookout.CommentsViews
---@field composer lookout.ComposerView
---@field thread lookout.ThreadView
---@field submit lookout.SubmitView
---@field signs lookout.SignsView

---Comments' ports: no StorePort and no GitPort. The review document is reached through the tab's
---ReviewHandle.state, objects through the ObjectStore given to Comments.new (AD-22, AD-24).
---@class lookout.CommentsPorts
---@field gh lookout.CommentsGhPort
---@field view lookout.CommentsViews
---@field hover fun()              the LSP hover K falls back to (vim.lsp.buf.hover, looked up at call time)
---@field new_id fun(): string     a fresh random id for a draft (a refused reply takes its thread's id)
---@field notify lookout.NotifyFn
---@field log lookout.LogPort      the Session's log: the cause of a submission whose outcome is unknown
---@field now fun(): integer
---@field config lookout.Config

-- The Comments orchestrator (orchestrator/comments.lua) -----------------------------------------------------------
--
-- One per Session, built by wiring/comments.lua and subscribed to review:on_open. Every method returns at
-- once (NFR-001); after every await it calls the tab's handle.current() and drops stale work. Drafts and
-- refused replies change only through handle.state:apply({ put_draft | delete_draft | put_refused |
-- delete_refused }); threads through handle.state:set_threads. Drafts are placed whenever the tab loads
-- a head other than a draft's commit (open, R). A saved draft, a posted reply and a posted submission
-- call handle.note_review_work() (AD-20).

---@class lookout.CommentsOrchestrator
---@field attach fun(self: lookout.CommentsOrchestrator, h: lookout.ReviewHandle)                   on_open: read threads, place drafts, draw signs, handle panel items
---@field compose fun(self: lookout.CommentsOrchestrator, tab: integer, req: lookout.ComposeRequest, at: lookout.ComposerAnchor)   c, S, C; resumes a draft on the same range
---@field edit fun(self: lookout.CommentsOrchestrator, tab: integer, draft_id: string)              <CR> on a Pending or Outdated entry
---@field to_file fun(self: lookout.CommentsOrchestrator, tab: integer, draft_id: string)           C on an Outdated entry
---@field save fun(self: lookout.CommentsOrchestrator, tab: integer, draft: lookout.Draft)
---@field discard fun(self: lookout.CommentsOrchestrator, tab: integer, draft_id: string)
---@field threads_at fun(self: lookout.CommentsOrchestrator, tab: integer, path: lookout.RepoPath, line: integer): lookout.Thread[]
---@field peek fun(self: lookout.CommentsOrchestrator, tab: integer, path: lookout.RepoPath, at: lookout.ComposerAnchor)   K; hover when no thread is on the line
---@field open_thread fun(self: lookout.CommentsOrchestrator, tab: integer, thread_id: string)
---@field reply fun(self: lookout.CommentsOrchestrator, tab: integer, thread_id: string, text: string)
---@field toggle_resolved fun(self: lookout.CommentsOrchestrator, tab: integer, thread_id: string)
---@field submit fun(self: lookout.CommentsOrchestrator, tab: integer)                                s (CT-7)
---@field confirm fun(self: lookout.CommentsOrchestrator, tab: integer, choice: lookout.PermittedEvent, body: string)
---@field copy_notes fun(self: lookout.CommentsOrchestrator, tab: integer)                            y (Phase 7)

-- Pure module signatures -----------------------------------------------------------------------------------------

---require("lookout.core.drafts")
---start(id, req, commit, file_lines): a fresh draft of req's kind, its snapshot taken from file_lines (the
---  req.side file at commit); a suggestion's replacement starts as its snapshot. A comment with a
---  one-line range is a `line` draft, with a longer one a `range` draft.
---with_text(d, lines): the composer's text back into the draft (body = lines joined by "\n", trailing
---  blank lines dropped; a suggestion's block lines become its replacement).
---resume(drafts, req): the draft req would edit (same path, side and range; for C the file draft of the
---  path), or nil.
---Where a stored draft or note stands against the file the tab loaded (AD-6). Tagged, so "written at the
---loaded head" and "its drift could not be read" can never be confused:
---  head:       its commit is the loaded head: the stored lines stand (anchored)
---  drift:      the drift from the file its numbers count to the loaded one
---  unreadable: that drift could not be read: a line draft or note is outdated, never placed at its
---              stored lines
---@alias lookout.DraftDrift
---| { kind: "head" }
---| { kind: "drift", drift: lookout.Drift }
---| { kind: "unreadable" }

---place(d, at): `at` places d against the same side's file the tab loaded (lookout.DraftDrift); the drift
---  runs from the file d's numbers count (its side at d.commit, per "Drafts" above). A RIGHT draft takes the
---  head file's drift from d.commit to the loaded head; a LEFT draft takes the base file's drift, from
---  the base d.commit was diffed against to the base the tab loaded (identity when the base did not
---  move). anchor relocation through drift (AD-6): same → anchored, moved → drifted, any changed or gone
---  line → outdated; unreadable → outdated. A file draft ignores `at`. place_all places each line draft through
---  drift_of(d.side, d.commit, d.path), so a LEFT draft never meets a head file's drift.
---to_file(d, head): the file-level draft an outdated draft becomes: same id and path, RIGHT side,
---  commit = head (the head the tab loaded), body = d.body, a blank line, then the snapshot as a fenced
---  code block (FR-053, FR-105).
---@class lookout.DraftsModule
---@field CODE_MAX integer   5: the most code lines a composer shows (AS-042)
---@field start fun(id: string, req: lookout.ComposeRequest, commit: lookout.Sha, file_lines: string[]): lookout.Draft
---@field with_text fun(d: lookout.Draft, lines: string[]): lookout.Draft
---@field composer_model fun(d: lookout.Draft): lookout.ComposerModel
---@field resume fun(drafts: lookout.Draft[], req: lookout.ComposeRequest): lookout.Draft?
---@field relocation fun(a: lookout.LinesAnchor, at: lookout.DraftDrift): lookout.Relocation   the one placement rule: head → its own lines; drift whose old side holds them → anchor.relocate; old side lacking them or unreadable → outdated (notes.place answers through it)
---@field place fun(d: lookout.Draft, at: lookout.DraftDrift): lookout.PlacedDraft
---@field place_all fun(drafts: lookout.Draft[], drift_of: fun(side: lookout.Side, commit: lookout.Sha, path: lookout.RepoPath): lookout.DraftDrift): lookout.PlacedDraft[]
---@field to_file fun(d: lookout.LineDraft, head: lookout.Sha): lookout.FileDraft

---require("lookout.core.threads")
---signs(threads, drafts, path): one sign per thread anchored on lines of path (open or resolved) and one
---  per placed, not outdated draft of path (pending), ascending by line. next_sign(signs, from, dir): the
---  line ]t (dir 1) or [t (dir -1) moves to from line `from`, or nil.
---@class lookout.ThreadsModule
---@field markdown fun(t: lookout.Thread): string[]
---@field signs fun(threads: lookout.Thread[], drafts: lookout.PlacedDraft[], path: lookout.RepoPath): lookout.ThreadSign[]
---@field next_sign fun(signs: lookout.ThreadSign[], from: integer, dir: 1|-1): integer?
---@field at_line fun(threads: lookout.Thread[], path: lookout.RepoPath, line: integer): lookout.Thread[]
---@field counts fun(threads: lookout.Thread[]): { open: integer, resolved: integer }

---require("lookout.core.notes") (Phase 7)
---@class lookout.NotesModule
---@field place fun(n: lookout.Note, at: lookout.DraftDrift): lookout.PlacedNote   head → anchored; unreadable → outdated (never copied or shown at its stored range)
---@field markdown fun(notes: lookout.Note[], quote: fun(path: lookout.RepoPath, range: lookout.LineRange): string[]): string
