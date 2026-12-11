# cl-stack-micro

A micro agent harness where the model talks to a live Common Lisp image and nothing else.

**Status: alpha, 0.1.1.** The loop, the debugger, the terminal front end and saving the image work and have tests. It runs on SBCL only. Claude does most of the typing here, I steer.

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

- With `--save`, the image is saved after every turn that ends idle (never inside the debugger) as `image.core` in the session directory.
- SBCL will not save with other threads running, and Slynk has threads. So the image's main thread stops Slynk, ends the other threads and calls `save-lisp-and-die`. The harness then starts the new core and reconnects. Each save is a full core, about 45 MB.
- `--resume DIR` starts from the core in DIR.
- Not on Windows yet: there the main thread cannot be interrupted out of its stdin read, so `--save` reports that and goes on without saving.
- The text log is there either way: every record is appended to `session.lisp` in the session directory, input and output as comments, code as code. Thinking goes there too, as `;;` lines.

## Running it

You need SBCL through Roswell and [cl-repo](https://github.com/egao1980/cl-repository). From a checkout:

```
cl-repo sync
bin/micro                      # interactive: a line is a prompt, !code goes to the image, Ctrl-D quits
bin/micro -p "your prompt"     # headless: printed output on stdout, code and values on stderr
```

`bin/micro` runs `cl-repo run -- sbcl ... --eval (micro:main)` in the checkout and points the image at the directory you started it from. Options: `-p PROMPT`, `--cwd DIR`, `--session-dir DIR`. Sessions go to `~/.cl-stack-micro/sessions/` (or `$MICRO_HOME/sessions/`).

The model comes from the environment:

| Variable | What |
|----------|------|
| `ANTHROPIC_API_KEY` | Claude. Model `claude-opus-5-5` unless `MICRO_MODEL` says otherwise. Adaptive thinking with summaries, prompt caching on. |
| `MICRO_EFFORT` | Claude effort, default `high`. |
| `MICRO_BASE_URL`, `MICRO_API_KEY`, `MICRO_MODEL` | Any OpenAI-compatible server instead. Takes precedence over the Claude key. |
| `MICRO_MODE` | For that server: `thinking` (default; temperature 1.0, top_p 0.95, top_k 20) or `instruct` (temperature 0.7, top_p 0.8, presence_penalty 1.5, thinking off). |
| `MICRO_MAX_TOKENS` | Reply cap, default 16000. |

A run, headless, with Claude Opus 5.5:

```
$ bin/micro -p "what is the 30th Fibonacci number? define a function for it"
The 30th Fibonacci number is 832,040 (counting F(0)=0, F(1)=1).
```

and on stderr:

```
(defun fib (n)
  "Return the Nth Fibonacci number, with F(0)=0 and F(1)=1."
  (check-type n (integer 0))
  (let ((a 0) (b 1))
    (dotimes (i n a)
      (psetf a b
             b (+ a b)))))

(fib 30)

(format t "The 30th Fibonacci number is ~:D (counting F(0)=0, F(1)=1).~%" (fib 30))
=> FIB
=> 832040
=> NIL
meter: ctx 736/1.0M · cached 0% · $0.01 · 4s · heap 125M
```

The system prompt is under the minimum cacheable size, so the first call shows 0% cached. Later calls in a session read the prefix from cache.

Libraries: the model installs with `cl-repo install`. The image does not see a new install by itself, so the prompt tells it to push the install directory onto `asdf:*central-registry*` before `asdf:load-system`.

## What the screen shows

Each part has its own marker, so it reads without colour too. With colour (a terminal, `TERM` not `dumb`, no `NO_COLOR`, no `MICRO_THEME=plain`):

| Part | Marker | Colour |
|------|--------|--------|
| Turn start | `── turn 3 ───` (or `── you, code ──` for a `!` line) | dim |
| Your prompt | `> …` | bold |
| Each model reply | `· step 2` | dim |
| Thinking | `;; …` | dim italic |
| Model code | as written, `;` comments dim | default |
| What the code printed for you | `│ ` gutter | green gutter, bright text |
| Values | `=> …` | cyan |
| Compiler and warning text | `; …` | dim yellow |
| Debugger | `DEBUGGER n  CONDITION: …`, then `restarts:` and `frames:` | bold red, then yellow |
| Meter | `meter: …` | dim |
| Harness notes | `; model call failed …`, `; the turn ended with the debugger open …` | bold magenta |
| A `(read-line)` question | `? ` | bold |

The styles are one table, `micro::*styles*`, in `src/display.lisp`. Headless stdout stays plain: it is the result.

Thinking is shown and logged but kept out of `*history*`. When I replayed it to Claude as assistant text, the next call came back as a refusal.

## From Lisp

```lisp
(micro:with-session (s :model (micro:model-from-env))
  (micro:run-prompt s "…")        ; to the empty reply
  (micro:run-user-code s "(+ 1 2)") ; a ! line
  (micro:image-history s))          ; the records
```

`micro:make-scripted-model` takes a list of replies for tests and demos.

## Later

- `(invoke …)`: a nested loop on a forked core, in its own package.
- Confinement of the image.
- A comparison against bash-only and a full toolset.

## License

MIT
