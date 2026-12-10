# cl-stack-micro

A micro agent harness where the model talks to a live Common Lisp image and nothing else.

**Status: design only. Nothing runs yet.** This README is the plan I'm building from. Claude does most of the typing here, I steer.

I wanted to see how small a harness can get when the language already has a REPL, a debugger with restarts, and images you can save. Other small harnesses return an error as traceback text after the stack is gone. A Lisp image stops with the stack still live, so the model can fix the function and carry on from where it broke.

## Prior art

- [Pi](https://github.com/badlogic/pi-mono): four tools, a short prompt, small enough to read.
- [Freehand](https://github.com/microsoft/FreeHand): one `bash` tool, a transcript the model edits, a meter after every turn.
- [JAZ](https://www.alphaxiv.org/abs/2609.26891): one primitive, the reply is code run in a REPL, everything the model sees is a variable.

## The loop

1. The harness reads `*system*` and `*history*` from the image and sends them to the model.
2. The model's whole reply is Lisp forms. No prose, no tool calls. Its thinking is written as `;;` comments above the forms.
3. The forms are evaluated at top level in the session package, over Slynk through [repl-protocol](https://github.com/egao1980/repl-protocol).
4. The harness appends a `(code . …)` record and an `(output . …)` record to `*history*`.

## State lives in the image

All of it is plain data the model can change with ordinary code.

| Variable | What |
|----------|------|
| `*system*` | The system prompt, a string. `+system+` keeps the shipped text. |
| `*history*` | A list of `(kind . string)` records, in time order. Three kinds, below. |
| values table | Earlier results, named `#vN` in the output. |

| Record | What | Sent to the model as |
|--------|------|----------------------|
| `input` | What the user typed: the prompt. | user |
| `code` | Code sent to the image, written by the agent or by the user. | assistant |
| `output` | What the code gave back, as a REPL or debugger shows it. | user |

## The user can type code too

A line that starts with `!` goes straight to the image and skips the model:

```
> !(length *history*)
=> 12
```

- It is recorded as `code` plus `output`, the same as the agent's code.
- No model turn runs. The model sees both records on its next turn.
- It works in the debugger as well, so the user can pick a restart or fix a function by hand.

## Who sees what

- Return values go to the model.
- Standard output goes to the user, so `(format t "…")` is how the model speaks.
- A meter line follows every turn: context size, cached share, cost, time, heap, debugger level.

```
=> #v4 #<BATCH 3124 records>
meter: ctx 12k/200k · cached 91% · $0.04 · 41s · heap 180M
```

## The debugger

An error does not end the evaluation. The model sees the condition, the restarts and the top frames:

```
DEBUGGER 1  PARSE-ERROR: bad date "2026-13-01" at record 1841
restarts: 0 USE-VALUE 1 SKIP-RECORD 2 RETRY 3 ABORT
frames:   0 (PARSE-DATE "2026-13-01") 1 (PARSE-RECORD …) 2 (LOAD-BATCH …)
```

- Any form is evaluated as usual, so a fix is a redefinition.
- A lone integer picks that restart.
- Frame work uses the protocol's own operations by name: `(backtrace 0 20)`, `(frame-locals 1)`, `(eval-in-frame 1 "…")`, `(restart-frame 1)`, `(return-from-frame 1 "…")`.
- A timeout is an interrupt, so the model lands in the debugger where the code was stuck.

## Helpers in the image

| Form | What |
|------|------|
| `(done)` / `(done value)` | End the turn and wait for the user. The next prompt arrives as an `input` record. `(done value)` returns a value in a headless run. |
| `(ask "…")` | Print a question, return the answer. |
| `(sh "…")` | Run an external program. |
| `(checkpoint)` | Save the image. |
| `(invoke "…" …)` | Later: a nested loop on a forked core, in its own package. |

## Saving

The session is the image, so a saved core is the whole session: history, prompt, definitions, values.

- SBCL will not save with other threads running, and Slynk has threads. So the image stops Slynk, saves with `save-lisp-and-die`, and the harness starts the new core and reconnects.
- Saves happen at `(done)`, at exit and on `(checkpoint)`, never inside the debugger.
- A text log on disk stays as the readable trail.

## Build order

1. Loop: spawn, the turn, `*history*`, `*system*`, output format, `(done)`, `!` lines, tests with a mock model.
2. Debugger: the block, integer restarts, frame operations, timeout as interrupt.
3. Core: the main-thread loop, `(checkpoint)`, resume.
4. Real models: Claude and a local Qwen, thinking to comments, the meter.
5. Demo: a batch hits a bad record and is fixed in place.
6. Later: `(invoke …)`, confinement, a comparison against bash-only and a full toolset.

## License

MIT
