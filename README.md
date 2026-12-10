# cl-stack-micro

A micro agent harness where the model talks to a live Common Lisp image and nothing else.

**Status: alpha, first version in progress.** Claude does most of the typing here, I steer.

I wanted to see how small a harness can get when the language already has a REPL, a debugger with restarts, and images you can save. Other small harnesses return an error as traceback text after the stack is gone. A Lisp image stops with the stack still live, so the model can fix the function and carry on from where it broke.

**It is not sandboxed.** The model's code runs in an SBCL process with your rights. Run it where that is fine.

## Prior art

- [Pi](https://github.com/badlogic/pi-mono): four tools, a short prompt, small enough to read.
- [Freehand](https://github.com/microsoft/FreeHand): one `bash` tool, a transcript the model edits, a meter after every turn.
- [JAZ](https://www.alphaxiv.org/abs/2609.26891): one primitive, the reply is code run in a REPL, everything the model sees is a variable.

## The loop

1. The harness reads `*system*` and `*history*` from the image and sends them to the model.
2. The model's whole reply is Lisp forms. No prose, no tool calls. Its thinking is written as `;;` comments above the forms.
3. The forms are evaluated at top level in package `WORK`, over Slynk through [repl-protocol](https://github.com/egao1980/repl-protocol).
4. The harness appends a `code` record and an `output` record to `*history*`.
5. An empty reply (no forms) ends the turn. The harness waits for the next prompt.

## State lives in the image

All of it is plain data the model can change with ordinary code. The image starts with no harness functions.

| Variable | What |
|----------|------|
| `*system*` | The system prompt, a string. `+system+` keeps the shipped text. |
| `*history*` | A list of `(kind . string)` records, in time order. |
| `*timeout*` | Seconds one reply may run before it is interrupted. |

| Record | What | Sent to the model as |
|--------|------|----------------------|
| `input` | What the user typed: the prompt, or an answer to `(read-line)`. | user |
| `code` | Code sent to the image, written by the agent or by the user. | assistant |
| `output` | What the code gave back, as a REPL or debugger shows it. | user |

- If `*history*` or `*system*` has a bad shape, the harness uses the last good value and says so in the next output.
- Timestamps in records may come later.

## Who sees what

- Return values go to the model. `*`, `**` and `***` hold recent ones.
- Standard output goes to the user, so `(format t "…")` is how the model speaks. The model gets a capped copy.
- `(read-line)` asks the user and returns the answer.
- A meter line follows every turn: context size, cached share, cost when known, time, heap, debugger level.

```
=> #<BATCH 3124 records>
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

## The user can type code too

A line that starts with `!` goes straight to the image and skips the model:

```
> !(length *history*)
=> 12
```

- It is recorded as `code` plus `output`, the same as the agent's code.
- No model turn runs. The model sees both records on its next turn.
- It works in the debugger as well.

## The starting prompt

`+system+` is short. It gives the rules above and then tells the model to make the image its own:

- define functions, tools and shortcuts for what it does twice;
- note each tool it keeps in `*system*`;
- write source files, `compile-file` and `load` them;
- get libraries through `cl-repo`.

## Saving

The session is the image, so a saved core is the whole session: history, prompt, definitions.

- SBCL will not save with other threads running, and Slynk has threads. So the image stops Slynk, saves with `save-lisp-and-die`, and the harness starts the new core and reconnects.
- Saves happen when the image is idle after an empty reply, never inside the debugger.
- A text log on disk stays as the readable trail.

## Later

- `(invoke …)`: a nested loop on a forked core, in its own package.
- Confinement of the image.
- A comparison against bash-only and a full toolset.

## License

MIT
