# Issue #3: the duplicated test helpers (2026-12-28)

- **Branch:** `test/issue-3-shared-helpers`, on `main` after #14.
- **Scope:** the advisories of issue #3. Tests only; `lua/` changes in one doc comment.

| Advisories about | What owns it now |
| --- | --- |
| driving the editor: press, waits, `:Review`, opening files, composing | `support/driver`, `acceptance/support/review_driver`; the telescope waits in `support/telescope` |
| `ok`, `err`, `sha`, `value_of`, `error_of`, raises | `support/results`, `core/support/contract` |
| generators, patches, control characters, floats, buffer maps | `support/gen`, `support/patch`, `support/display`, `support/view`, `support/keymap` |
| cleanup, files, sorted keys, fresh modules, surfaced defects | `support/cleanup`, `support/files`, `support/sorted`, `support/fresh`, `support/defects` |
| static scans and their three Lua lexers | `support/source_scan` and `architecture/source`, both over `support/lua_lexer` |
| the GitPort fakes | `orchestrator/support/memory_git`, compared with `shell/git` by a property |
| the ObjectStore fakes | `orchestrator/support/object_store`, held to the real store |
| the GraphQL helpers | `core/support/graphql` |
| the second Neovims, SAVER | `acceptance/support/peer` starts each; the second writer is `store_peer`; `support/flock` takes the lock |
| two fixture families | both stay, one recorded and one templated; `support/graphql_answer` holds each answer to the query it answers |
| `world.lua` | `support/lifetime` (work in flight), `support/git_shim`, `support/plugins`; the world resets them |
| `review_world.lua` | `review_content` (the PR's text), `review_github` (GitHub's answers), `review_screen` (what the tab shows) |
| `safety_spec.lua` | `safety_world`, `confinement`, `closed_set`; the spec keeps its cases |

## Drift found

- Fake git: `delete_ref` refused a ref that was already gone, which git accepts, and one copy asserted the old value
  where git compares it.
- GitHub answers: 19 of 31 did not have the fields their query selects. Two `gh_parse` cases leaned on that: "every
  PrCore field" listed no id, and "an absent id" used a fixture that happened to lack one.
- The architecture scans read a string left open to the end of the file. It now ends at its line, as in Lua, so the
  code after it is scanned.

## Left on purpose

- `support/lifetime` still asks the call stack whether lookout is the caller. lookout and the harness call the same
  Neovim globals, and lookout has no port for them.
- One-line helpers (`cursor_line`, `R`, `pick`, `is`), and functions that share a name but not a body.
- `tests/support/gh.lua` and the peers' bootstrap read files themselves: they are loaded by path.
- The orchestrator specs that need one odd answer from the ObjectStore keep a small fake of their own.

## Validation

- The whole suite on nightly and on 0.10.4, a mixed run in one process per piece, and the type check.
