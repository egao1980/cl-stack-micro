# cl-stack-micro

A micro agent harness where the model talks to a live Common Lisp image and nothing else.

**Status: alpha, 0.14.0.** Micro has a line prompt and [a shared UI](#interactive-frontends) for terminals, browsers and native windows. [WAT mode](#wat-mode) runs the same loop on a live WebAssembly session. See [Lisps](#lisps) for implementation support.

I wanted to see how small a harness can get when the language already has a REPL, a debugger with restarts, and images you can save. Other small harnesses return an error as traceback text after the stack is gone. A Lisp image stops with the stack still live, so the model can fix the function and carry on from where it broke.

**It is not sandboxed.** The model's code runs in a Lisp process with your rights. Run it where that is fine.

## Prior art

- [Pi](https://github.com/badlogic/pi-mono): four tools, a short prompt, small enough to read.
- [Freehand](https://github.com/microsoft/FreeHand): one `bash` tool, a transcript the model edits, a meter after every turn.
- [JAZ](https://www.alphaxiv.org/abs/2609.26891): one primitive, the reply is code run in a REPL, everything the model sees is a variable.

## The loop

1. The harness reads `*system*` and `*history*` from the image and sends them to the model.
2. The model's whole reply is Lisp forms. No prose, no tool calls. The provider's thinking is put above the forms as a `;;@think n` block (see [Thinking](#thinking)).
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
| `*value-cap*` | Characters of one printed value the model gets, 2000. |
| `*output-cap*` | Characters of one form's printed output the model gets, 6000: a third from the head, the rest from the tail. |
| `*thinking*` | The provider's reasoning items by id, sent back on later turns. See [Thinking](#thinking). |

| Record | What | Sent to the model as |
|--------|------|----------------------|
| `input` | What the user typed: the prompt, or an answer to `(read-line)`. | user |
| `code` | Code sent to the image, written by the agent or by the user. | assistant |
| `output` | What the code gave back, as a REPL or debugger shows it. | user |

- If `*history*` or `*system*` has a bad shape, the harness uses the last good value and says so in the next output. The same goes for `*timeout*` and the caps, which the harness reads at the start of each reply.
- The image also starts with `*print-length*` 100, `*print-level*` 8 and `*print-circle*` t, so the model's own `print` and `format` are bounded too. The model can change them; values are printed with them (`*print-circle*` always on), and so is `eval-in-frame`.
- Timestamps in records may come later.

## Who sees what

- Return values go to the model. `*`, `**` and `***` hold recent ones.
- Standard output goes to the user, so `(format t "…")` is how the model speaks. The model gets a copy cut to `*output-cap*`.
- A cut keeps the head and the tail and says how much went: `; … 48002 characters cut …` in printed output, `; … 3002 more characters cut` after a value.
- The user's screen shows the first 20000 characters of one form's printed output, then `; … N characters of printed output not shown …` and the last part (`micro:*display-cap*`, or `:display-cap` of `make-session`; NIL shows all). Headless stdout is the result and is not cut.
- Look-ups are forms: `describe`, `documentation`, `apropos`. The ones that print go to the user's screen; `(with-output-to-string (*standard-output*) (describe 'x))` keeps one for the model alone. `+system+` says so.
- Look-ups Common Lisp has no function for are forms named after the [repl-protocol](https://github.com/egao1980/repl-protocol) operation, as in the debugger, and work at any time: `(arglist 'f)`, `(xref :calls 'f)` and `(find-definitions 'f)`. See [Look-ups](#look-ups).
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
- A restart that needs a value is marked `[value]`. One with required arguments and no reader of its own, picked by number, is not invoked yet: the output says `; restart 0 USE-VALUE takes a value: reply with one Lisp form`, and the model's next reply is that form. Its value goes to the restart, and the resumed call's values come back as `=> …`.
- A restart that reads its value itself (an `:interactive` reader such as SBCL's own USE-VALUE, or code reading `*query-io*`) is invoked at once and shows its own prompt, `; restart 1 USE-VALUE asks: Enter a form to be evaluated:`. The model's next reply is the answer. A `(read-line)` in user code still asks the user.
- An empty reply leaves the restart: the debugger level stays as it was. An error in the value form opens one level deeper. A value given on a level an ABORT returned to comes back too.
- Frame work uses the protocol's own operations by name: `(backtrace 0 20)`, `(frame-locals 1)`, `(eval-in-frame 1 "…")`, `(restart-frame 1)`, `(return-from-frame 1 "…")`.
- A timeout is an interrupt, so the model lands in the debugger where the code was stuck.

## Look-ups

Three forms go to repl-protocol instead of the image, in or out of the debugger:

| Form | Operation | Answer |
|------|-----------|--------|
| `(arglist 'f)` | `repl-arglist` | The lambda list: `(HELPER X)` |
| `(xref :calls 'f)` | `repl-xref` | One caller per line, with its file and line (or character position, [repl-protocol#47](https://github.com/egao1980/repl-protocol/issues/47)). Types: `:calls` `:references` `:binds` `:sets` `:macroexpands` `:specializes` |
| `(find-definitions 'f)` | `repl-find-definitions` | One definition per line, with its file and line, or `; …` when it has no source file |

- The answer goes to the model alone, as output after the form, cut to `*value-cap*`. Nothing reaches the user's screen.
- Arguments are literals: a quoted symbol or a string, and a keyword for the xref type. Names are read in `WORK`; `'cl:mapcar` names another package. Any other shape (`(arglist #'f)`, `(arglist name)`) is ordinary code.
- A function or macro of that name the model defines in `WORK` wins: then the form is ordinary code.
- No answer is a `;` line: `; no function or macro named F`, `; no :calls entries for F`, `; xref type :WHO is not one of …`. A look-up the Lisp or backend cannot do answers `; xref is not supported on …`. One that fails inside the image (Slynk's `find-definitions` on ECL for a function with no source file) answers `; find-definitions failed in the image: …`: repl-protocol aborts the debugger level it opened there and signals `repl-remote-debugger-error`.
- `describe`, `documentation`, `apropos` and `macroexpand` are Common Lisp functions and stay ordinary code.

## The user can type code too

A line that starts with `!` goes straight to the image and skips the model:

```
> !(length *history*)
=> 12
```

- Recorded as `code` plus `output`, like the agent's code; the model sees both next turn.
- No model turn runs. Works in the debugger too.

## The starting prompt

`+system+` is short. It gives the rules above and then tells the model to make the image its own:

- define functions, tools and shortcuts for what it does twice;
- note each tool it keeps in `*system*`;
- write source files, `compile-file` and `load` them;
- get libraries through `cl-repo`.

## Lisps

The image is the harness's own Lisp.

| Lisp | Tests | Debugger | Save |
|------|-------|----------|------|
| SBCL | all | all | yes |
| CCL 1.14 | all | no `restart-frame`, `return-from-frame` | yes |
| ECL 26.5.5 | 2 skipped | same; `eval-in-frame` on copies of the locals | no |
| ABCL 1.9.3 | 2 skipped | same; `eval-in-frame` on copies of the locals | no |

Debugger gaps are Slynk's ([#9](https://github.com/egao1980/cl-stack-micro/issues/9)). The harness asks the image: repl-protocol's `repl-capability-p` and `repl-capability-gaps`. A missing operation answers `; restart-frame is not supported in this image: <reason>` with the gap's reason, and the debugger stays open; a missing `eval-in-frame` runs on copies of the locals. ECL shows no heap; ABCL talks HTTP through `java.net.http`, and Ctrl-C ends it. CCL binds the print variables afresh in every thread: each form starts with the bounded values, and a `setf` of one lasts for that form.

## Saving

The session is the image, so a saved core is the whole session: history, prompt, definitions.

- `--save` writes `image.core` to the session directory after each turn that ends idle (never in the debugger).
- The save is repl-protocol's `repl-save-image` (0.12.0): the image ends Slynk and its other threads, writes the core and exits. The harness starts the new core and reconnects. A save is a full core, about 45 MB.
- The file `runtime` beside it has the command that starts the core, an argument a line. Cores saved before 0.12.0 do not resume.
- `--resume DIR` starts from the core in DIR.
- SBCL and CCL only, not on Windows yet ([#5](https://github.com/egao1980/cl-stack-micro/issues/5)). Elsewhere `--save` says so and goes on.
- Either way every record goes to `session.lisp` there: input and output as comments, code as code, thinking as `;;@think` blocks.

## After a crash

Three things survive a crash, and each gives back something different:

| What | Gives back | Where |
|------|------------|-------|
| The log, `session.lisp` | Every record, so `--replay` rebuilds definitions, variables and `*history*` | Every Lisp, no flag needed |
| The core, `image.core` | The whole image as it was after the last idle turn | `--save`, SBCL and CCL only |
| Files the model wrote | Whatever it put in them; `load` them again | The image's working directory |

### The log

`session.lisp` is one readable Lisp file per session. It starts with a header:

```lisp
;;;; cl-stack-micro session log, format 1
(cl:defpackage "WORK" (:use "COMMON-LISP"))
(cl:in-package "WORK")
```

Then every record follows a tag line, `;;@` and its kind, then a keyword plist when there is something to mark:

```lisp
;;@input
;; > load the batch

;;@code
(load-batch '(1 :bad 3))

;;@output :debugger 1
;; DEBUGGER 1  SIMPLE-ERROR: bad record :BAD
;; ...

;;@code :debugger 1
0

;;@input :answer t
;; > yes

;;@output
;; => (1 NIL 3)
```

- Tag kinds: `input`, `code`, `output`, and `note` for harness notes (a failed model call, thinking with no code, a replay). Other `;;@` lines (`;;@think 3`) are part of the record.
- `;;@code :debugger N`: the code was evaluated with the debugger at level N. A bare integer, `(frame-locals 0)` and `(restart-frame 1)` are debugger replies.
- `;;@output :debugger N`: the evaluation left the debugger at level N. No key means level 0.
- `;;@input :answer t`: an answer to `(read-line)`, given while the code record before it ran.
- Input lines are written behind `;; > `, output and note lines behind `;; `, a blank line as the bare prefix. Code is written as it is. Each record is followed by one blank line. A record reads back exactly as it was in `*history*`.
- `;;@code :restart-value t`: the reply gave a restart its value, after `; restart N NAME takes a value`. `;;@code :restart-answer t`: the reply answered a restart's own prompt, after `; restart N NAME asks: …`. Replay hands such a reply to the restart that waits for it, never to top level, and skips it when none waits.
- Replay ignores keys it does not know, so later marks do not break old readers.
- The log is for replay, not for `(load "session.lisp")`: forms that entered the debugger would enter it again.

### Replay

```
bin/micro --replay DIR                 # rebuild the session in DIR, then go on as usual
bin/micro --replay DIR --definitions   # definitions only
```

From Lisp: `(micro:with-session (s :model m :directory dir :replay :full) ...)`, or `(micro:replay-session s :mode :definitions)` on a session that has just started a fresh image. Both read the log in `s`'s directory.

- A fresh image, no core: it works on every Lisp, and without `--save`.
- The model is not called. Printed output from replayed code is dropped: not shown, not recorded.
- `*history*` is rebuilt by appending the logged records in their order around the replayed code, as the session did. Code that edited `*history*` edits it again (full mode). After a replay of a session that left it alone, `*history*` is `equal` to what it was.
- `*thinking*` starts empty: the provider's signed items are not in the log. The `;;@think` blocks stay in the code records.
- The replay writes one `;;@note` to the log and adds nothing to `*history*`. The session then goes on in the same log, so a second crash replays the same way.
- It never waits for the user. A `(read-line)` gets the answers recorded after its code record, in order, and end of file when they run out. The input hook is not called.

`:full` (the default) evaluates every code record:

- A record tagged `:debugger N` is a debugger reply. It runs as one when the replay is in the debugger, and is skipped when it is not.
- [Look-ups](#look-ups) (`(arglist 'f)`, `(xref :calls 'f)`, `(find-definitions 'f)`) run as look-ups, in or out of the debugger; their answers are dropped like printed output.
- After each record it evaluates, the replay compares its debugger level with the logged one. When they differ, that is a divergence: the replay signals `micro:replay-divergence` (a warning) and aborts the levels above the logged one. Restart `micro:stop-replay` stops the replay there, with the image as it is.
- The warning carries the code record's text (`micro:replay-divergence-code`), the logged level (`micro:replay-divergence-logged-depth`) and the replay's level (`micro:replay-divergence-depth`). `muffle-warning` silences it; the replay goes on.

`:definitions` evaluates only top-level forms whose operator is named `defun`, `defmacro`, `defgeneric`, `defmethod`, `defvar`, `defparameter`, `defconstant`, `defclass`, `defstruct`, `deftype`, `define-condition`, `defpackage`, `defsetf`, `define-compiler-macro`, `define-modify-macro`, `define-setf-expander`, `define-symbol-macro`, `define-method-combination`, `in-package` or `load` (by name, in any package). Debugger replies and look-ups are skipped, and a debugger level a definition opens is aborted at once. Later definitions win, as they did in the session.

`replay-session` returns a plist: `:mode`, `:records` (code records in the log), `:forms` (forms evaluated), `:skipped` (forms not evaluated), `:aborted` (debugger levels the replay aborted), `:divergences`. A missing log, or one without the format 1 header, signals `micro:replay-error` (a `micro:micro-error`).

## WAT mode

The same harness with a different language: the model's whole reply is annotated WebAssembly text, run in a live wasm session through [repl-backend-wasm](https://github.com/egao1980/repl-backend-wasm) (repl-protocol only). The instance lives in the harness's own Lisp ([wasm-backend-lisp](https://github.com/egao1980/wasm-backend-lisp), no second process); a trap stops with the wasm stack live, as a Lisp error does in Lisp mode.

```
bin/micro --wat                     # interactive
bin/micro --wat -p "your prompt"    # headless
```

From Lisp: `(micro:make-session :language :wat …)`, or `:language :wat` in `with-session`. `micro:session-language` gives `:lisp` (the default) or `:wat`; any other value signals `micro-error`. `:host-imports` adds host functions the model can call (below).

### The loop

As in [The loop](#the-loop), with these differences:

- The reply is WAT: module fields, `(module …)`, instructions, `;;` and `(; ;)` comments. No prose, no Markdown; one wrapping fence (```` ```wat ````) is stripped.
- The provider's thinking goes above the code as `;;@think n` blocks, exactly as in [Thinking](#thinking).
- The reply is cut at its top-level items (`wasm-protocol:split-wat-input`). Consecutive items of one kind make one run: fields, instructions, or one `(module …)`. Each run is one `repl-eval`, in order. A comment goes with the item after it.
- A reply with nothing but comments (or nothing) ends the turn.
- A reply the lexer refuses (unbalanced parens, an open string) is not run: `; reader error at line L, column C: …` and `; the reply was not run`.
- A run that repl-backend-wasm refuses (read or validation error, an import on a live instance, a type change, instructions that need operands) is `; aborted: <reason>`. The runs after it are not run: `; N forms after it not run`.

What the model gets back, per run:

| Run | Output |
|-----|--------|
| Fields | `=> added func 12 $add`, `=> redefined func 12 $add`, one line per field |
| `(module …)` | `=> added …` per field |
| Instructions | `=> (i32.const 5)`, one line per result; nothing for no results |

Values are cut to `value_cap` characters, printed output to `output_cap`, as in Lisp mode. The meter line follows every turn; it has no heap part.

### State lives in the session

The session starts with this module (`micro:+wat-start-module+`). Function indices of the model's own functions start after the imports.

```wat
(module
  (import "micro" "print" (func $print (param $ptr i32) (param $len i32)))
  (import "micro" "print_i32" (func $print_i32 (param i32)))
  (import "micro" "print_i64" (func $print_i64 (param i64)))
  (import "micro" "print_f64" (func $print_f64 (param f64)))
  (import "micro" "read_line" (func $read_line (param $ptr i32) (param $cap i32) (result i32)))
  (import "micro" "system_length" (func $system_length (result i32)))
  (import "micro" "system_read" (func $system_read (param $ptr i32) (param $cap i32) (result i32)))
  (import "micro" "system_write" (func $system_write (param $ptr i32) (param $len i32)))
  (import "micro" "history_length" (func $history_length (result i32)))
  (import "micro" "history_kind" (func $history_kind (param $i i32) (result i32)))
  (import "micro" "history_read" (func $history_read (param $i i32) (param $ptr i32) (param $cap i32) (result i32)))
  (import "micro" "history_delete" (func $history_delete (param $i i32)))
  (memory $memory (export "memory") 1)
  (global $timeout (export "timeout") (mut i32) (i32.const 60))
  (global $value_cap (export "value_cap") (mut i32) (i32.const 2000))
  (global $output_cap (export "output_cap") (mut i32) (i32.const 6000)))
```

- Strings are UTF-8 bytes in the exported memory `"memory"`, passed as `(ptr, len)`. A function that hands text back takes a buffer `(ptr, cap)`, writes at most `cap` bytes and returns the text's full length in bytes, so a longer text can be read again with a bigger buffer. The harness never allocates in wasm memory.
- `print` writes text to the user, as `format t` does in Lisp mode: live on the user's screen, and a copy, cut to `output_cap`, to the model. `print_i32`, `print_i64` and `print_f64` print a number (signed decimal; a float as Lisp prints a double) and no newline.
- `read_line` asks the user (the input hook) and writes the answer, no newline, into the buffer; it returns the length, or -1 at end of file. The answer is an `input` record, as for `(read-line)`.
- `*system*` and `*history*` are kept by the harness; the session reaches them through the imports. `system_length` / `system_read` / `system_write` read and replace the system prompt; the next model call sends the new one. `history_length` counts the records, `history_kind i` is 0 input, 1 code, 2 output, `history_read i …` copies record i's text, `history_delete i` removes record i (oldest is 0). An index out of range is a host error: the debugger opens.
- `timeout` (seconds), `value_cap` and `output_cap` are read from the exported globals at the start of each reply. A missing export or a value under 1 gives the last good value; a bad value is put back, with a note `; timeout had a bad shape: put back 60`.
- `(module …)` replaces the instance. It gets the same imports when it asks for them; without an exported `"memory"` the string imports are host errors, and without the globals the last good values stay.
- `:host-imports` of `make-session`: an alist `(name . host-function)` (`wasm-protocol:make-host-function`). Each is imported in the start module from module `"host"` as `$name`, with the host function's type, after the `micro` imports.

The meter has no heap. `micro:image-history` and `micro:image-system` give the harness's values.

### The debugger

A trap, a host error, a timeout or `;;@step` opens the debugger. The model sees the same block as in Lisp mode, the frames from `repl-backtrace` when the stop carries none:

```
DEBUGGER 1  WASM-INTEGER-DIVIDE-BY-ZERO: integer divide by zero: func 12 $avg, i32.div_s (body 2)
restarts: 0 RETRY-INSTRUCTION (Run the instruction again.) 1 USE-VALUE (Skip the instruction, VALUES its results.) [value] 2 RESTART-FRAME (Run a frame again from its entry.) 3 RETURN-FROM-FRAME (Return values from a frame.) [value] 4 ABORT (Leave this request.)
frames:   0 func 12 $avg, i32.div_s (body 2) 1 func 13 $repl:i32, call (body 2)
```

- Any WAT runs as usual, so a fix is a redefinition of the function: `=> redefined func 12 $avg`, then `(restart-frame 0)`.
- A reply that is one integer picks that restart. One marked `[value]` is not invoked yet: the output says `; restart 1 USE-VALUE takes a value: reply with WAT instructions`, and the model's next reply, as text, is the restart's argument: instructions run in frame 0, their values the restart's values. The log marks that reply `:restart-value t`. An empty reply leaves the restart; the level stays.
- Frame operations by name, as in Lisp mode, with WAT strings: `(backtrace 0 20)`, `(frame-locals 0)` (`$sum = (i32.const 10)`, one per line), `(eval-in-frame 0 "(local.get $n)")` (`=> (i32.const 0)`), `(restart-frame 0)`, `(return-from-frame 0 "(i32.const 0)")`.
- A timeout interrupts the call: `WASM-INTERRUPTED`, restarts `CONTINUE` and the steps.
- More than `*max-debug-depth*` levels are aborted, as in Lisp mode.

### Look-ups

`(describe $f)`, `(documentation $f)`, `(arglist $f)` and `(apropos "text")` go to repl-protocol (`repl-describe`, `repl-documentation`, `repl-arglist`, `repl-apropos`), in or out of the debugger. Names keep their case and their `$`. The answer goes to the model alone, cut to `value_cap`: the field's WAT with its comments, its comment text, its type as `(param …) (result …)`, the matching `func $f` lines. No answer is a `;` line: `; no field named $f`.

### Log, save, replay

- The log is `session.wat` in the session directory (`micro:session-log-path`), format 1 with the header `;;;; cl-stack-micro session log, format 1, wat` and the same tags and marks as `session.lisp`.
- `--save` writes `session.wasm` after each turn that ends idle: the instance as a standard WebAssembly module (repl-backend-wasm's `save-session`: globals at their values, memory as data segments, `$names` and comments kept), loadable by other runtimes too. Beside it `session-state.lisp` keeps the system prompt, the history and the thinking. A value with no constant form (a non-null externref) is saved as `ref.null`, with a note; a failed save is a note.
- `--wat --resume DIR` starts from `session.wasm` with the same imports and puts the system prompt, history and thinking back. No save there: `image-start-error`.
- `--wat --replay DIR [--definitions]` rebuilds the session from `session.wat` ([#34](https://github.com/egao1980/cl-stack-micro/issues/34)): a fresh start module with the session's `:host-imports`, then the logged code records, as [Replay](#replay) does in Lisp mode. The same rules hold: the model and the input hook are not called, printed output is dropped, the history is rebuilt in its order (a replay of a session that left it alone gives an `equal` history), `read_line` gets the recorded answers and then -1, one `;;@note` goes to the log, and the same plist comes back.
  - A code record runs as the session ran it: cut into runs and commands as in [The loop](#the-loop-1). `:forms` counts the runs and commands evaluated, `:skipped` those not evaluated. A refused run skips the rest of its record, as it did.
  - `:full`: a record tagged `:debugger N` is a debugger reply (a restart number, a frame operation, a fix); it runs when the replay is in the debugger and is skipped when not. A `:restart-value t` record goes to the restart that waits for it. Look-ups run and their answers are dropped. A record that leaves another debugger level than the log signals `replay-divergence` and aborts the levels above, inside restart `stop-replay`, as in Lisp mode.
  - `:definitions`: only runs of module fields and `(module …)` runs; instruction runs, debugger replies and look-ups are skipped, and a level a run opens is aborted at once. Later definitions win.
  - A missing `session.wat` signals `replay-error`.
- `!` lines are WAT too.

### The starting prompt

`micro:+wat-system-prompt+` teaches the input rules above: what a reply is, what comes back (a value wasm can build again as the WAT that builds it, such as `(struct.new $point (i32.const 1) (i32.const 2))`; one it cannot, such as a cycle, a shared object, an exception or a host object, as a `;;` comment, so keep such a value in a global), the imports and the memory convention, the debugger, the look-ups, and to make the session its own (define functions for what it does twice, note each one in the system prompt with `system_write`).

## Running it

You need Roswell and [cl-repo](https://github.com/egao1980/cl-repository). From a checkout:

```
cl-repo sync
bin/micro                      # interactive: a line is a prompt, !code goes to the image, Ctrl-D quits
bin/micro -p "your prompt"     # headless: printed output on stdout, code and values on stderr
```

`bin/micro` runs `cl-repo run -- sbcl ... --eval (micro:main)` in the checkout, with the image in your current directory; `MICRO_LISP=ccl-bin` (or `ecl`, `abcl-bin`) picks another Lisp. Options: `-p PROMPT`, `--cwd DIR`, `--session-dir DIR`, `--save`, `--resume DIR` (see [Saving](#saving)), `--replay DIR` and `--definitions` (see [After a crash](#after-a-crash)). Sessions go to `~/.cl-stack-micro/sessions/` (or `$MICRO_HOME/sessions/`).

The model comes from the environment:

| Variable | What |
|----------|------|
| `ANTHROPIC_API_KEY` | Claude. Model `claude-opus-5-5` unless `MICRO_MODEL` says otherwise. Adaptive thinking with summaries, prompt caching on. |
| `MICRO_EFFORT` | Claude effort, default `high`. |
| `MICRO_BASE_URL`, `MICRO_API_KEY`, `MICRO_MODEL` | Any OpenAI-compatible server instead (vLLM, llama-server, ...). Takes precedence over the Claude key. |
| `MICRO_API=responses` | Stream OpenAI Responses with medium reasoning effort, automatic summaries and `store: false`. The default remains Chat Completions. |
| `MICRO_BACKEND` | `llama-cpp` or `vllm-cpp`: an engine in the harness process, no server. Takes precedence over both. See [In-process engines](#in-process-engines). |
| `MICRO_MODE` | For that server or engine: `thinking` (default; temperature 1.0, top_p 0.95, top_k 20) or `instruct` (temperature 0.7, top_p 0.8, presence_penalty 1.5, thinking off). |
| `MICRO_MAX_TOKENS` | Reply cap, default 16000. |
| `MICRO_THINKING_REPLAY` | `on` (default), `off`, or `text` (OpenAI-compatible server only: reasoning as `;;` lines in the text). |
| `MICRO_THEME` | `plain` turns colour off. `NO_COLOR` does too. |

### In-process engines

`MICRO_BACKEND` runs the model inside the harness's own Lisp through [llm-backend-llama-cpp](https://github.com/egao1980/llm-backend-llama-cpp) or [llm-backend-vllm-cpp](https://github.com/egao1980/llm-backend-vllm-cpp). Each comes in a secondary system, `cl-stack-micro/llama-cpp` or `cl-stack-micro/vllm-cpp`. `cl-repo sync` in a checkout and `cl-repo install cl-stack-micro` both install both engines. Only the one `MICRO_BACKEND` names is loaded, so no other run loads a native library. The engine loads on the first model call and is freed when the session ends. The image that runs the code is a separate process, as always.

| Variable | What |
|----------|------|
| `MICRO_MODEL_PATH` | A GGUF file (llama-cpp) or a model directory (vllm-cpp). `LLAMA_MODEL_PATH` / `VLLM_MODEL_PATH` work too. |
| `MICRO_MODEL` | The id shown and logged. Default: the file or directory name. |
| `MICRO_CTX` | Context in tokens. llama.cpp `n_ctx`, default 32768 (the backend's own 2048 is too small). vllm.cpp `max_model_len`, default the engine's. |
| `MICRO_KV_CACHE_BYTES` | vllm.cpp KV pool. Needed when `MICRO_CTX` is over 8192: the default pool holds 8192 tokens. |
| `MICRO_REASONING_PARSER` | vllm.cpp reasoning parser. Default `qwen3` in thinking mode, none in instruct; `none` turns it off. |

`MICRO_MODE`, `MICRO_MAX_TOKENS` and `MICRO_THINKING_REPLAY` work as for a server. Without `MICRO_MAX_TOKENS` a reply may run to the end of the context. vllm.cpp runs with prefix caching on, and `VLLM_DEVICE` picks its device. llama.cpp reads only temperature and max tokens from the preset; top-p, top-k and the penalties are ignored. Its chat template is the GGUF's own. A Qwen-style template that opens `<think>` gives thinking parts, and `chat_template_kwargs` (instruct mode's `enable_thinking: false`) reaches it.

```
MICRO_BACKEND=llama-cpp MICRO_MODEL_PATH=~/models/Qwen3-8B-Q4_K_M.gguf MICRO_CTX=32768 bin/micro
```

A small model gets the loop running but not the protocol. A 2B Qwen answers in prose and markdown, and every reply is a reader error.

The meter shows the context size for llama.cpp, and for vllm.cpp when `MICRO_CTX` is set. It shows no cost for either.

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

The prompt is below the cacheable minimum, so the first call shows 0% cached.

Libraries: the model runs `cl-repo install`, then pushes the install directory onto `asdf:*central-registry*` before `asdf:load-system`.

## Interactive frontends

After `cl-repo sync`, use the same model configuration as for the line prompt.

For a streaming session with an OpenAI reasoning model, export `MICRO_API_KEY` and run

```sh
MICRO_BASE_URL=https://api.openai.com/v1 MICRO_API=responses MICRO_MODEL=gpt-5.4-mini bin/micro --ui tui
```

Open **Thinking summary** to read the provider's summary when available. Each view can expand it independently. The answer grows as text arrives. Only a completed reply is evaluated. [See two views of one session on Miser](https://github.com/egao1980/cl-stack-demos/tree/main/harness/micro/live).

| Command | Where it runs |
| --- | --- |
| `bin/micro` | The original line prompt. Ctrl-D exits. |
| `bin/micro --ui tui` | Full-screen terminal using the TTY backend |
| `bin/micro --ui web` | System browser on a local WebView server |
| `bin/micro --ui iup` | Native IUP window. Use a graphical session. |

Type a prompt and press Enter or choose **Send**. Prefix code with `!` to run it directly, for example `!(* 6 7)`. Read messages from top to bottom above the prompt. The last two exchanges stay in view. Expand **Earlier messages** to see more. The footer shows the model, language and latest meter. When the program asks for input, **Answer** passes the whole line through, including spaces. **Quit** waits for the active turn to finish and releases a pending read. In a browser use **Quit** before closing the tab. Keep the local browser session private. Anyone controlling it can run code in your image.

Use `--wat`, `--save`, `--resume` and `--replay` as with the line prompt. One-shot `-p` keeps its plain output and cannot be combined with `--ui`.

The three choices load their backend on demand. From Lisp, load `cl-stack-micro/ui` for the shared [ui-protocol](https://github.com/egao1980/ui-protocol) program (0.29.0 or later).

```lisp
(asdf:load-system "cl-stack-micro/ui")
(micro:run-ui :backend :tui :model (micro:make-scripted-model '("(* 6 7)" "")))
```

The first prompt in this example evaluates `(* 6 7)` without an API key. `:backend` also accepts `:web`, `:iup` or a backend object. To host a started session yourself, pass `(micro:make-ui-program session)` to `stack-ui:run-ui`. Give the program exclusive use of the session until it exits, then close the session.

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

Thinking is shown dim, tag lines included.

## Thinking

The model's reasoning stays in the session and goes back to it on later turns.

- A `code` record opens with one block per reasoning item: a tag line `;;@think 3`, the readable summary as `;;` lines, a blank line, then the code. Ids are unique in a session.
- The provider's own item sits in `*thinking*` under the same id: `(3 :provider "anthropic" :model "claude-opus-5-5" :item (:type :thinking :text "…" :signature "…"))`. It is opaque: Claude's real reasoning is encrypted in the signature, and the block only works when sent back unchanged. It is saved with the image (`--save`).
- Each request is rebuilt from `*history*` and `*thinking*`:
  - OpenAI Responses (`:provider :openai-responses` with `make-model`) sends the `;;@think` block and Lisp comments as part of the code text. The disclosure in the UI only changes what you see.
  - Claude: the stored blocks go before the code text, and the tagged lines are left out of the text. Plain `;` comments stay. A tag with no stored item, or an item from another provider or model, sends the code without thinking.
  - An OpenAI-compatible server: the stored reasoning goes in the assistant message's `reasoning_content`, without the tagged lines. `MICRO_THINKING_REPLAY=text` sends the tagged lines as part of the text instead, for a server that ignores `reasoning_content`.
  - `MICRO_THINKING_REPLAY=off`: no reasoning goes back, and the tagged lines are left out.
- `*thinking*` is checked like `*history*`: a bad shape is put back to the last good value, with a note.
- Claude never gets a tagged block as text, in any record: a `*history*` value the model printed loses its blocks too. Words about its reasoning in a user turn (a summary, a note about dropped thinking, even a system prompt line explaining the tags) got calls refused as `reasoning_extraction` in testing, so the prompt only says that editing earlier records costs context. Printing `*thinking*` itself still shows the summaries; avoid it on Claude.

What editing history costs, on Claude: a thinking block is bound to everything before it, `system` and every earlier message, byte for byte. Appending is free. Editing or deleting an earlier record, or changing `*system*`, makes the API drop every stored block after the change. Deleting `*thinking*` entries is fine when it is the oldest ones first, the newest ones, or all of them; one in the middle drops the ones after it. Micro asks for `drop_block` (beta `thinking-binding-controls-2026-08-01`), so a drop is never an error: you get one harness note and your meter shows `thinking dropped N`. Neither goes into `*history*`. Trimming `*history*` to save context is still allowed; the model just loses its older reasoning.

Why: replaying Claude's summaries as plain assistant text got calls refused (`reasoning_extraction`); signed blocks avoid that. A refusal is its own error, with its category.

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
- Thinking replay for api.openai.com through the Responses API ([#6](https://github.com/egao1980/cl-stack-micro/issues/6)).
- A comparison against bash-only and a full toolset.

## License

MIT
