---
system: cl-stack-micro
test-system: cl-stack-micro/tests
brief: README.md
---

# cl-stack-micro#34: WAT mode, replay a session.wat log

Implement the README (the brief, locked) section "WAT mode" > "Log, save, replay": `--wat --replay DIR [--definitions]` and `micro:replay-session` on a WAT session rebuild it from `session.wat` with the rules of the Lisp-mode [Replay](README "Replay") section, applied to WAT runs and commands. The contract tests are `tests/wat-replay-test.lisp`; every other test file stays green.

- Reuse the Lisp replay (`src/replay.lisp`): reading the log, history rebuilding, debugger replies, restart values, divergence, `stop-replay`, the note and the plist. Share it through the per-language generics the session already has (`reply-units`, `unit-command`, `eval-unit`, ...); do not copy it into `src/wat.lisp`. Lisp-mode replay behaviour does not change.
- `:definitions` in WAT: runs of module fields and `(module ...)` runs only.
- `+wat-system-prompt+`: say what values come back as (README "The starting prompt": a value wasm can build again as the WAT that builds it, e.g. `(struct.new $point (i32.const 1) (i32.const 2))`; one it cannot as a `;;` comment line, keep it in a global). The tests look for `(struct.new` and `as a ;; comment`.
- `src/wat.lisp` `val-type-text` is a private type printer: use `stack-wasm:write-wat` of the type (wasm-protocol 0.16.0, wasm-protocol#29) and drop it.
- `.asd`: version 0.11.0; `repl-backend-wasm` 0.3.0, `wasm-protocol` 0.16.0. README: the WAT-mode status lines stay true.
- Public interface only: no `pkg::internal` of other systems, no `find-symbol`. Lisp files are edited only with the lisp-mcp tools (`mcp__lisp-code__edit`), never Edit/Write/sed. Explore and test in one lisp-image session named after this run (pass `connection` on every lisp-image call; the server is shared), disconnect it when done. One Lisp process at a time.
