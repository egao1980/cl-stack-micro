---
system: cl-stack-micro
test-system: cl-stack-micro/tests
brief: README.md
---

# cl-stack-micro#17: replay a session from session.lisp

Implement the README section "After a crash" (the brief, locked): the format 1
session log (header, `;;@input` / `;;@code` / `;;@output` / `;;@note` tag lines
with keyword marks, lossless record text), `micro:replay-session`
(`:full` / `:definitions`), the `:replay` key of `with-session` and
`start-session`, the CLI options `--replay DIR` and `--definitions`, and the
conditions `micro:replay-error` (a `micro-error`) and `micro:replay-divergence`
(a warning, readers `replay-divergence-code`, `-logged-depth`, `-depth`) with
restart `micro:stop-replay`. Symbols are already exported in src/package.lisp.

Locked constraints:
- The log stays one readable `.lisp` file per session.
- No helper functions shipped into the image: state is plain variables. Replay
  is driven from the harness side.
- Replay works without `--save` and on Lisps that cannot save a core (ECL, ABCL):
  a fresh image plus the log, nothing else.
- Forms that entered the debugger, debugger replies (a bare integer,
  `(frame-locals 0)`, `(restart-frame 1)` ...) and `(read-line)` answers never
  break or block a replay. The replay never calls the input hook or the model.
- Keep the tag plist extensible: unknown keys are ignored (issue #15 will add a
  mark for a restart value given in an extra turn).
- Do not touch the repl-protocol internals in loop.lisp / image.lisp beyond what
  replay needs (issue #19 is another lane), nor output caps / system prompt
  text (issues #16, #18, another lane).

Tests: tests/replay-test.lisp (sealed). Existing tests stay green.
