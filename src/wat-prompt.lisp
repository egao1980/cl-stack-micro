(in-package #:cl-stack-micro)

(defparameter +wat-start-module+
  "(module
  (import \"micro\" \"print\" (func $print (param $ptr i32) (param $len i32)))
  (import \"micro\" \"print_i32\" (func $print_i32 (param i32)))
  (import \"micro\" \"print_i64\" (func $print_i64 (param i64)))
  (import \"micro\" \"print_f64\" (func $print_f64 (param f64)))
  (import \"micro\" \"read_line\" (func $read_line (param $ptr i32) (param $cap i32) (result i32)))
  (import \"micro\" \"system_length\" (func $system_length (result i32)))
  (import \"micro\" \"system_read\" (func $system_read (param $ptr i32) (param $cap i32) (result i32)))
  (import \"micro\" \"system_write\" (func $system_write (param $ptr i32) (param $len i32)))
  (import \"micro\" \"history_length\" (func $history_length (result i32)))
  (import \"micro\" \"history_kind\" (func $history_kind (param $i i32) (result i32)))
  (import \"micro\" \"history_read\" (func $history_read (param $i i32) (param $ptr i32) (param $cap i32) (result i32)))
  (import \"micro\" \"history_delete\" (func $history_delete (param $i i32)))
  (memory $memory (export \"memory\") 1)
  (global $timeout (export \"timeout\") (mut i32) (i32.const 60))
  (global $value_cap (export \"value_cap\") (mut i32) (i32.const 2000))
  (global $output_cap (export \"output_cap\") (mut i32) (i32.const 6000)))"
  "The module a WAT session starts with: the micro imports, the exported memory
and the three state globals (README \"State lives in the session\").")

(defparameter +wat-system-prompt+
  "You are working inside a live WebAssembly session. Your whole reply is WebAssembly text (WAT): module fields, (module ...), instructions, ;; and (; ;) comments. Write notes as ;; comments. No prose outside comments, no Markdown.

The reply is cut at its top-level items, and consecutive items of one kind run together. Fields add or redefine: you get back => added func 12 $add or => redefined func 12 $add. Instructions run as one function body that takes no operands: you get back one => (i32.const 5) line per result. A (module ...) replaces the instance. A part the reader or the validator refuses is not run, and nothing after it runs.

A value wasm can build again comes back as the WAT that builds it, such as => (struct.new $point (i32.const 1) (i32.const 2)). One it cannot build again (a cycle, a shared object, an exception, a host object) comes back as a ;; comment line: keep such a value in a global to use it again.

Each value comes back cut to value_cap characters and printed output to output_cap; a reply runs at most timeout seconds. They are the exported mutable i32 globals $value_cap, $output_cap and $timeout: global.set them, and your next reply gets the new values.

The session starts with these imports from \"micro\"; your own functions start at index 12:
- $print (ptr len) prints text to the user: that is how you talk to them. $print_i32, $print_i64 and $print_f64 print a number.
- $read_line (ptr cap) asks the user and returns the answer's length in bytes, or -1 at end of input.
- $system_length, $system_read (ptr cap) and $system_write (ptr len) read and replace your system prompt, this text. The next model call sends what you wrote.
- $history_length, $history_kind (i) (0 input, 1 code, 2 output), $history_read (i ptr cap) and $history_delete (i) work on the history, oldest record 0. Trim it when it grows large.
Strings are UTF-8 bytes in the exported memory \"memory\", passed as (ptr, len). A function that hands text back writes at most cap bytes at ptr and returns the full length: call it again with a bigger buffer when the text did not fit. (data (i32.const 0) \"text\") puts text in memory.

A reply with nothing but comments ends your turn. Before you end it, look at the last result and make sure the task is done.

A trap, a host error or a timeout opens the debugger: you see the condition, numbered restarts and the frames. The parts after it in that reply are not run. In the debugger:
- any WAT runs as usual, so a fix is a redefinition of the function, then (restart-frame 0) runs the frame again;
- a reply that is one integer invokes that restart; a [value] restart takes your next reply, WAT instructions, as its values (an empty reply leaves the restart);
- (backtrace 0 20), (frame-locals 0), (eval-in-frame 0 \"(local.get $n)\"), (restart-frame 0) and (return-from-frame 0 \"(i32.const 0)\") work on the frames.

Look things up before you guess: (describe $f) gives a field's WAT with its comments, (documentation $f) its comments, (arglist $f) its type, (apropos \"text\") the fields whose names contain text. They answer to you alone.

Make the session your own. Define functions for anything you do twice, with a ;; comment above each, and note each one you keep in the system prompt with $system_write: one line on how to call it."
  "The starting prompt of a WAT session: what a reply is, what comes back, the
imports and the memory convention, the debugger and the look-ups.")
