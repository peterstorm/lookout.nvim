# ADR-0026: Stored files are parsed at the trust boundary

## Status
Accepted (2026-12-14); amended 2026-12-26: a dropped draft or note is announced, and a commit's cached PR lists are joined

## Context
Review state lives in one JSON file per review under the git common directory, shared by every worktree and every Neovim session of the repository (ADR-0004). The commit-to-PR cache (FR-104) is stored there too. lookout does not control what these files hold. A peer session can write a file at any time. A write can be cut short, and a file can be edited by hand. A later lookout can write a newer schema.

Values from these files go to dangerous places. A draft's `commit` reaches `git cat-file` argv through `core/gitcmd.lua` and the object fetch queue. A `path` reaches pathspecs and buffer names. A `LineRange` and its `snapshot` feed drift relocation (ADR-0006). A submission record decides whether `s` posts a review or reconciles one already posted (ADR-0005). If a stored string goes unchecked, every one of those consumers must either trust it or check it again, and a malformed draft fails deep inside relocation rather than where it was read.

Two forces pull against each other. Strictness says no stored value is used until it has been parsed into its typed form (ADR-0008). Availability says one corrupt draft must not hide the user's other drafts, notes and viewed marks. Submission records add a third force: exactly-once submission is a compare-and-swap over the live record, and that cannot be decided over a record that could not be read.

## Options Considered

1. **Check only `schema` and trust the fields**
   - Pros: Cheap, one check per file.
   - Cons: Every later use must trust or re-check. `Sha`, `RepoPath` and `LineRange` would be strings again wherever a stored item is read. Nothing stops a forged `commit` such as `--upload-pack=...` from reaching the argv builders.

2. **Parse every item, and reject the whole file when any item is bad**
   - Pros: Simple all-or-nothing rule; nothing is ever partly used.
   - Cons: One corrupt draft hides every other draft, note and viewed mark in the review. A peer running a slightly different build could lock a review for everyone.

3. **Parse every item into its section's typed value, drop a bad item alone with a log line (and one notification for a draft, a note or an unsent reply), and refuse the whole file only for what cannot safely be dropped (chosen)**
   - Pros: Consumers receive typed values only. One bad item costs one item. Submission safety is kept, because a record is never silently missing.
   - Cons: A parser has to mirror every stored type. The next write erases a dropped item from the file.

## Decision
**Every stored file is parsed into typed values by the pure `lua/lookout/core/store_parse.lua` on every read. A bad item is dropped and logged, a dropped draft, note or unsent reply is also announced once, and a file that is not this review's document loads read-only and is never overwritten.** Seeded by `.claude/plans/2026-12-11-lookout-nvim.md` (AD-26).

- **Entry points.** `parse_review_doc(decoded) -> Result<ParsedDoc>`, where `ParsedDoc = current{doc, dropped} | newer{schema, doc, dropped}`. A `newer` document is read with schema-1 rules, for display only. `parse_commit_prs(decoded) -> Result<{entries, dropped}>`. Both are typed in `lua/lookout/types/store.lua` (CT-8). Input is JSON decoded with `luanil`. Neither function raises or changes its input, and both return fresh tables that hold only the declared fields.
- **Per-item parsing.** Drafts and notes are parsed per `kind` as tagged unions. `Sha`, `RepoPath`, `LineRange` and the PR number come from `core/path.lua` (ADR-0008). Each kind's invariants are checked: a `line` snapshot is one line, a `range` spans two or more lines, a snapshot covers its range, and a suggestion is on `RIGHT`. `Viewed`, `RefusedReply` and `SubmissionRecord` are parsed the same way, and a record's `event` is checked against the module's own copy of `submit.EVENTS`. A live item carries a value whose key must equal `review_doc.key_of(section, value)`. A tombstone carries no value. The `ReviewKey` is parsed too, including a branch key's `hash8` against the SHA-256 of the name.
- **Dropping.** A bad item, or a section that is not an object, becomes `Dropped{section, id, reason}`, sorted by section then id, with the id sanitized to one line. The rest of the file is used. `shell/store.lua` passes the drops to `StoreOpts.on_dropped`, and `lua/lookout/wiring/review.lua` writes one ring-log line per drop (ADR-0012): `store <file> dropped <section> <id>: <reason>`. A dropped viewed mark shows there only.
- **A dropped draft, note or unsent reply is announced.** These hold text the user wrote, and the next write erases them. So when a read of a writable file drops one, `shell/store.lua` sends one line through `StoreOpts.on_lost`, built by the pure `store_parse.describe_unread`. It counts the drafts, notes and unsent (refused) replies and names the file, so the user can copy it before that write. A load announces before any write. A save, claim or settle reads the file again under its lock and may be the first to find the drop: once it has written, its line says the item was erased; when it wrote nothing (a lost claim, a failed write), its line is the load's. The line is said once per file in a session, and again only after a read has found all of them readable. A read-only file is not announced this way, because no write erases anything from it.
- **A write does not keep a dropped item's bytes.** Every write is built from the freshly parsed document: `save` merges base, mine and the parsed re-read (`store_merge.merge` iterates only mine's and theirs' items), and a claim or settle writes the parsed document it edited. A dropped item is in none of them, so the first write after the drop, by any session that dropped it, removes it from the file. The commit-prs `put` likewise writes the parsed entries, its own joined into them. The session that wrote the item is not told: `store_merge.lost` reports items replaced under another rev, not removed ones. That session keeps the item in memory until it reloads, and its own next save writes the item back only if it changed it since loading.
- **Submission records are never dropped alone.** A malformed record, or two live ones, make the whole file unparseable, so no claim passes over a record it could not read (ADR-0005).
- **Refusal.** A value that is not an object, a `schema` that is not an integer of at least 1, a bad key or a bad record answers `local_failed{op = "store.load"}` (ADR-0007), with a detail naming the cause: `"<path> is not a lookout review file: <why>"`. `shell/store.lua` loads such a file as `readonly{reason = "unparseable"}` with `review_doc.empty(key)`. A well-formed file holding another review's key loads the same way; `shell/store.lua` checks this, because the parser cannot know the expected key. A file of a newer schema loads as `readonly{reason = "newer_schema"}` with its parsed document. On either variant, every save, claim and settle answers `local_failed` and leaves the file byte for byte as it was. A load announces the `unparseable` refusal once through `StoreOpts.on_lost`, the store's one notification line, since `types/store.lua` declares no separate channel for it.
- **Parsed on every read.** `shell/store.lua` parses on `load`, on the re-read inside `save`, and in claims, settles and both commit-prs operations. Each reads the file freshly, under its lock wherever it writes.
- **Commit-prs cache.** An entry is keyed by a lowercase SHA. One bad PR drops the whole entry, so a partial list is never cached as the commit's complete one. Titles are sanitized and single-lined. A `put` for a commit already stored joins the two lists by PR number, the newer answer winning (`core/history.join_prs`), because a commit cached for one branch can later be merged into another. The cache has no read-only variant: any schema other than exactly 1 makes `commit_prs_get` and `commit_prs_put` answer `local_failed`.
- **Saved revs.** A writer's own saved-revs file (NFR-023) is parsed by `store_parse.parse_saved`. It drops bad entries the same way, as `Dropped`, and a file with drops is rewritten whole.

## Consequences

**Positive:**
- No stored string reaches argv, a buffer or relocation without first being parsed, so `gitcmd`, the object store and drift accept typed values only.
- A peer session, a torn write or a hand edit costs at most the items it broke. The user's other review state still opens.
- lookout never overwrites a file that is not this review's document or that a later lookout wrote, so the other writer's data is kept.
- Exactly-once submission stays sound, because "no live record" always means that none exists.
- The parser is pure and total, so its rules are tested without a filesystem (`tests/core/store_parse_spec.lua`); `tests/acceptance/store_spec.lua` (FR-100) and `tests/matrix/store_writes_spec.lua` prove drops through the real store.

**Negative:**
- `store_parse.lua` mirrors every stored type. A new section or field must be added there, or it is silently left out of the parsed document and erased by the next write.
- A dropped item is lost for good unless the user copies the file first: the next write removes its bytes, and the writer that stored it is not told. When a write is the first read to find the drop, the notification comes after the bytes are gone. For a viewed mark, there is only the log line. A peer on a build that writes a field this build rejects loses that item each time this session writes.
- One unreadable submission record makes the whole review read-only. That is a deliberate availability cost.
- The load refusal and the dropped-item line ride on `on_lost`, a channel typed for lost-edit lines.
