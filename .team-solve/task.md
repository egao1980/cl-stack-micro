---
system: cl-stack-micro
test-system: cl-stack-micro/tests
brief: README.md
---

# cl-stack-micro#33: WAT mode

Implement the README section "WAT mode" (the brief, locked): `make-session`
/ `with-session` key `:language` (`:lisp` default, `:wat`; anything else
signals `micro-error` from `make-session`) and `:host-imports`;
`micro:session-language`; `micro:+wat-start-module+` (the start module text,
exactly as in the README) and `micro:+wat-system-prompt+`; the loop on a
repl-backend-wasm session (reply split with `wasm-protocol:split-wat-input`
into runs, one `repl-eval` per run); the `micro` host imports over the
exported memory; `timeout` / `value_cap` / `output_cap` globals; the debugger
in WAT (restart by number, `[value]` restarts answered with WAT instructions,
frame operations, timeout as interrupt); look-ups `describe`, `documentation`,
`arglist`, `apropos`; the `session.wat` log; `--save` note; `replay-error` for
a WAT replay; CLI option `--wat`. Symbols are already exported in
src/package.lisp; the dependencies are in the .asd.

Locked constraints:
- repl-protocol, repl-backend-wasm and wasm-protocol through their exports
  only (`pkg::` on another system is forbidden, tests included). What they
  lack: say so in notes.md; do not work around it with internals.
- Lisp mode does not change: every existing test stays green, and its
  system prompt, log format and outputs stay as they are.
- *system* and *history* of a WAT session live in the harness session
  object; the wasm session reaches them only through the host imports.
- Host functions write printed text to the harness the way Slynk output
  arrives (live to the output hook, captured for the model, display cap).
- Output text for the model reuses the Lisp mode pieces (value-lines,
  cap-middle, debugger-block, meter-line, notes); the meter has no heap part.
- No new third-party dependencies. Rules and conditions: `micro-error`
  family, no bare `error` strings.
- Prefer generic functions or a session subclass for the per-language parts
  over `(if (eq language :wat) …)` scattered through loop.lisp.

Tests: tests/wat-test.lisp (sealed). Existing tests stay green.
