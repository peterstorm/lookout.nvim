# Issue #6, part 3: the file pane (2026-12-27)

- **Branch:** `fix/issue-6-file-pane`, on top of part 2 (#10).
- **Scope:** the group "The file pane" of issue #6.

| Defect | Repair and invariant |
| --- | --- |
| two review tabs on one file share its marks: the last to draw wins until the other draws again | marks are the buffer's, so they are the tab's on screen: it draws its own as it is entered, and a tab behind it draws none over them |
| when the user splits the file's window, only one of the two gets its options back | the pane is one window, recorded (`Shown.win`). A window of the user's on its file gets the user's look as it opens, not as the review ends |
| an autocommand that raises while a file is swapped in leaves an extra window, or the record of the file before | `shell/windows`: a change that runs the user's autocommands happened or did not. An autocommand's error surfaces and stops nothing; only Neovim's own refusal raises |

Found on the way:

- With the pane split by the user, the next file opened in whichever window came first. It opens in the pane.
- A file Neovim refuses to show (`'winfixbuf'` on the pane) left the pane half changed. The refusal comes before anything is let go, and undoes what was done.
- `tab.empty` left its placeholder buffer behind when it was refused, and so did a closed panel that could not be put back. An autocommand that raised as the panel came back left a second one.
- `diffthis` and `diffoff` stop at an `OptionSet` autocommand that raises, so they go through `shell/windows` too.
- Two cases of the test suite depended on luck: the order of marks on one spot, and a second read of a file the case was about to delete.

An autocommand that raises while the file is read (`BufReadPre` and the like) still refuses the file: the buffer may be empty or half read. The pane stays as it was, with nothing left behind.

## Not covered

- The remaining groups of issue #6: overlay, setup and health, the smaller points, and the design points.
- An autocommand that raises while the review tab itself opens still stops that, as before; the tab is closed again.

## Validation

- Each defect has cases that fail on part 2's code and pass here.
- The whole suite on nightly and on 0.10.4, and the type check.
