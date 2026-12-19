(in-package #:cl-stack-micro/tests)

;;; WAT mode (cl-stack-micro#33, README "WAT mode"): the same loop on a live
;;; wasm session through repl-backend-wasm, with a scripted model.

(defmacro with-wat-session ((s replies &key (model (gensym "MODEL")) input host-imports save-p)
                            &body body)
  `(let ((,model (micro:make-scripted-model ,replies)))
     (declare (ignorable ,model))
     (micro:with-session (,s :model ,model :directory (test-directory) :language :wat
                             :host-imports ,host-imports :save-p ,save-p
                             :input-hook ,(or input '(lambda (prompt) (declare (ignore prompt)) nil)))
       ,@body)))

(defun all-output (session)
  (format nil "~{~a~%~}" (output-records session)))

(defparameter +avg+
  "(func $avg (param $sum i32) (param $n i32) (result i32)
  (i32.div_s (local.get $sum) (local.get $n)))")

(deftest wat-session-language
  (with-wat-session (s '())
    (ok (eq :wat (micro:session-language s)))
    (ok (equal micro:+wat-system-prompt+ (micro:image-system s))
        "the session starts with the WAT prompt")
    (ok (null (micro:image-history s))))
  (ok (signals (micro:make-session :model (micro:make-scripted-model '()) :directory (test-directory)
                                   :language :cobol)
               'micro:micro-error)
      "an unknown language is refused")
  (testing "the start module and the prompt"
    (ok (has micro:+wat-start-module+ "(import \"micro\" \"print\""))
    (ok (has micro:+wat-start-module+ "(memory $memory (export \"memory\") 1)"))
    (ok (has micro:+wat-start-module+ "(global $timeout (export \"timeout\")"))
    (dolist (part '("$print" "$read_line" "$system_write" "$history_delete" "memory"
                    "(restart-frame 0)" "(frame-locals 0)" "(describe $f)" "value_cap"))
      (ok (has micro:+wat-system-prompt+ part) part))))

(deftest wat-plain-turn
  (with-wat-session (s (list (format nil ";; add two numbers~%(func $add (param i32 i32) (result i32)~%  (i32.add (local.get 0) (local.get 1)))~%(call $add (i32.const 2) (i32.const 3))"))
                    :model m)
    (ok (eq :done (micro:run-prompt s "add")))
    (ok (= 2 (length (micro:scripted-model-calls m))) "the empty reply ends the turn")
    (let ((history (micro:image-history s)))
      (ok (equal '(:input :code :output) (mapcar #'micro:record-kind history)))
      (ok (has (micro:record-value (second history)) ";; add two numbers"))
      (let ((out (micro:record-value (third history))))
        (ok (has out "=> added func 12 $add"))
        (ok (has out "=> (i32.const 5)"))
        (ok (has out "meter: ctx"))
        (ok (not (has out "heap")) "no heap part")))
    (testing "the model saw input, code and output"
      (ok (equal '(:system :user :assistant :user)
                 (mapcar #'llm:llm-turn-role (second (micro:scripted-model-calls m))))))
    (testing "the log is session.wat"
      (let ((path (micro:session-log-path s)))
        (ok (equal "wat" (pathname-type path)))
        (let ((log (uiop:read-file-string path)))
          (ok (eql 0 (search ";;;; cl-stack-micro session log, format 1, wat" log)))
          (ok (not (has log "defpackage")))
          (ok (has log ";;@code"))
          (ok (has log ";; => (i32.const 5)")))))))

(deftest wat-runs-in-order
  (with-wat-session (s (list (format nil "(global $g (mut i32) (i32.const 1))~%(global.set $g (i32.const 5))~%(func $get (result i32) (global.get $g))~%(call $get)~%(call $get) (i32.const 9)")))
    (micro:run-prompt s "go")
    (let ((out (last-output s)))
      (ok (has out "=> added global 3 $g"))
      (ok (has out "$get"))
      (ok (has out (format nil "=> (i32.const 5)~%=> (i32.const 9)"))
          "consecutive instructions are one run, one line per result")
      (ok (< (search "added global" out) (search "added func" out) (search "(i32.const 9)" out))))))

(deftest wat-printed-output
  (let ((seen (make-string-output-stream)))
    (with-wat-session (s (list (format nil "(data (i32.const 16) \"hello\\n\")~%(call $print (i32.const 16) (i32.const 6))~%(call $print_i32 (i32.const -42))~%(i32.const 7)")))
      (setf (micro:session-output-hook s) (lambda (text) (write-string text seen)))
      (micro:run-prompt s "go")
      (let ((shown (get-output-stream-string seen)))
        (ok (has shown "hello") "the user saw it")
        (ok (has shown "-42")))
      (ok (has (last-output s) "hello") "the model got a copy")
      (ok (has (last-output s) "-42"))
      (ok (has (last-output s) "=> (i32.const 7)")))))

(deftest wat-thinking-and-fence
  (with-wat-session (s (list (list (format nil "```wat~%(i32.add (i32.const 2) (i32.const 3))~%```")
                                   :thinking "sum it")))
    (micro:run-prompt s "go")
    (ok (equal (format nil ";;@think 1~%;; sum it~%~%(i32.add (i32.const 2) (i32.const 3))")
               (micro:record-value (second (micro:image-history s))))
        "thinking is a tagged block in the code record")
    (ok (has (last-output s) "=> (i32.const 5)") "the tagged block is a WAT comment")))

(deftest wat-comments-only-ends-turn
  (with-wat-session (s (list (format nil ";; nothing left to do~%(; done ;)")) :model m)
    (ok (eq :done (micro:run-prompt s "go")))
    (ok (= 1 (length (micro:scripted-model-calls m))))
    (ok (null (output-records s)) "nothing ran")))

(deftest wat-reader-error
  (with-wat-session (s (list "(func $f (result i32)" "(describe $f)"))
    (micro:run-prompt s "go")
    (let ((out (all-output s)))
      (ok (has out "; reader error at line 1, column 1"))
      (ok (has out "; the reply was not run"))
      (ok (has out "; no field named $f") "nothing was added"))))

(deftest wat-refused-run
  (with-wat-session (s (list (format nil "(call $nope)~%(func $g (result i32) (i32.const 1))~%(call $g)")
                             "(describe $g)"))
    (micro:run-prompt s "go")
    (let ((first-out (first (output-records s))))
      (ok (has first-out "; aborted: "))
      (ok (has first-out "; 2 forms after it not run"))
      (ok (not (has first-out "added func"))))
    (ok (has (last-output s) "; no field named $g"))
    (ok (zerop (micro:session-debug-depth s)) "a refusal opens no debugger level")))

(deftest wat-trap-fix-and-restart-frame
  (with-wat-session (s (list (format nil "~a~%(call $avg (i32.const 10) (i32.const 0))~%(i32.const 99)" +avg+)
                             (format nil ";; guard n = 0~%(func $avg (param $sum i32) (param $n i32) (result i32)~%  (if (result i32) (i32.eqz (local.get $n))~%    (then (i32.const 0))~%    (else (i32.div_s (local.get $sum) (local.get $n)))))")
                             "(restart-frame 0)"))
    (ok (eq :done (micro:run-prompt s "average")))
    (destructuring-bind (trap fix resumed) (output-records s)
      (ok (has trap "DEBUGGER 1  WASM-INTEGER-DIVIDE-BY-ZERO: integer divide by zero"))
      (ok (has trap "restarts: 0 RETRY-INSTRUCTION"))
      (ok (has trap "1 USE-VALUE"))
      (ok (has trap "[value]"))
      (ok (has trap "ABORT"))
      (ok (has trap "frames:   0 func 12 $avg, i32.div_s") "frames come from the backtrace")
      (ok (has trap "$repl:i32"))
      (ok (not (has trap "(i32.const 99)")) "the run after the trap did not run")
      (ok (has fix "=> redefined func 12 $avg"))
      (ok (has fix "debugger 1") "the meter shows the open level")
      (ok (has resumed "=> (i32.const 0)")))
    (ok (zerop (micro:session-debug-depth s)))))

(deftest wat-use-value
  (with-wat-session (s (list (format nil "~a~%(call $avg (i32.const 10) (i32.const 0))" +avg+)
                             "1"
                             "(i32.const 7)"))
    (micro:run-prompt s "go")
    (destructuring-bind (trap ask resumed) (output-records s)
      (ok (has trap "DEBUGGER 1"))
      (ok (has ask "; restart 1 USE-VALUE takes a value: reply with WAT instructions"))
      (ok (has resumed "=> (i32.const 7)") "the instruction's value is the restart's"))
    (ok (zerop (micro:session-debug-depth s)))
    (ok (has (uiop:read-file-string (micro:session-log-path s)) ";;@code :debugger 1 :restart-value t"))))

(deftest wat-empty-reply-leaves-restart
  (with-wat-session (s (list (format nil "~a~%(call $avg (i32.const 10) (i32.const 0))" +avg+)
                             "1"))
    (ok (eq :debugger (micro:run-prompt s "go")))
    (ok (= 1 (micro:session-debug-depth s)))))

(deftest wat-frame-operations
  (with-wat-session (s (list (format nil "~a~%(call $avg (i32.const 10) (i32.const 0))" +avg+)
                             "(frame-locals 0)"
                             "(eval-in-frame 0 \"(local.get $sum)\")"
                             "(backtrace 0 5)"
                             "(return-from-frame 0 \"(i32.const -1)\")"))
    (micro:run-prompt s "go")
    (destructuring-bind (trap locals in-frame backtrace returned) (output-records s)
      (declare (ignore trap))
      (ok (has locals "$sum = (i32.const 10)"))
      (ok (has locals "$n = (i32.const 0)"))
      (ok (has in-frame "=> (i32.const 10)"))
      (ok (has backtrace "0 func 12 $avg"))
      (ok (has backtrace "$repl:i32"))
      (ok (has returned "=> (i32.const -1)")))
    (ok (zerop (micro:session-debug-depth s)))))

(deftest wat-system-and-history-imports
  (with-wat-session (s (list "(call $history_length)"
                             "(call $history_kind (i32.const 0)) (call $history_kind (i32.const 1)) (call $history_kind (i32.const 2))"
                             "(call $history_read (i32.const 0) (i32.const 100) (i32.const 1)) (i32.load8_u (i32.const 100))"
                             (format nil "(data (i32.const 0) \"be brief\")~%(call $system_write (i32.const 0) (i32.const 8))~%(call $system_length)")
                             "(call $history_delete (i32.const 0))"
                             "(call $history_kind (i32.const 999))")
                    :model m)
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (first outs) "=> (i32.const 2)") "input and this code record")
      (ok (has (second outs) (format nil "=> (i32.const 0)~%=> (i32.const 1)~%=> (i32.const 2)"))
          "input, code, output")
      (ok (has (third outs) (format nil "=> (i32.const 2)~%=> (i32.const 103)"))
          "the full length comes back, at most cap bytes are written"))
    (ok (equal "be brief" (micro:image-system s)))
    (ok (has (fourth (output-records s)) "=> (i32.const 8)"))
    (ok (equal "be brief" (llm:turn-text (first (nth 4 (micro:scripted-model-calls m)))))
        "the next call sends the new system prompt")
    (ok (not (equal "go" (micro:record-value (first (micro:image-history s)))))
        "record 0 was deleted")
    (ok (has (last-output s) "DEBUGGER 1") "an index out of range is a host error")))

(deftest wat-read-line
  (with-wat-session (s (list "(call $read_line (i32.const 64) (i32.const 32)) (i32.load8_u (i32.const 65))")
                    :input (lambda (prompt) (declare (ignore prompt)) "42"))
    (micro:run-prompt s "ask me")
    (ok (has (last-output s) (format nil "=> (i32.const 2)~%=> (i32.const 50)")))
    (ok (find-if (lambda (r) (and (eq :input (micro:record-kind r))
                                  (equal "42" (micro:record-value r))))
                 (micro:image-history s))
        "the answer is an input record")
    (ok (has (uiop:read-file-string (micro:session-log-path s)) ";;@input :answer t")))
  (with-wat-session (s (list "(call $read_line (i32.const 64) (i32.const 32))"))
    (micro:run-prompt s "ask me")
    (ok (has (last-output s) "=> (i32.const -1)") "end of file")))

(deftest wat-globals-and-timeout
  (with-wat-session (s (list "(global.set $timeout (i32.const 0))"
                             "(global.get $timeout)"
                             "(global.set $timeout (i32.const 1))"
                             "(loop $spin (br $spin))"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (second outs) "; timeout had a bad shape: put back 60"))
      (ok (has (second outs) "=> (i32.const 60)") "put back before the reply runs")
      (ok (has (fourth outs) "DEBUGGER 1  WASM-INTERRUPTED") "the timeout interrupts the call"))
    (ok (= 1 (micro:session-debug-depth s)))))

(deftest wat-value-cap
  (with-wat-session (s (list "(global.set $value_cap (i32.const 5))"
                             "(i32.const 123456)"))
    (micro:run-prompt s "go")
    (ok (has (last-output s) "more characters cut"))))

(deftest wat-lookups
  (with-wat-session (s (list (format nil ";; mean of two numbers~%~a" +avg+)
                             "(arglist $avg)"
                             "(describe $avg)"
                             "(documentation $avg)"
                             "(apropos \"av\")"
                             "(arglist $nope)"))
    (micro:run-prompt s "go")
    (destructuring-bind (def arglist describe doc apropos none) (output-records s)
      (declare (ignore def))
      (ok (has arglist "(param $sum i32) (param $n i32) (result i32)"))
      (ok (has describe "(func $avg"))
      (ok (has describe "mean of two numbers"))
      (ok (has doc "mean of two numbers"))
      (ok (has apropos "func $avg"))
      (ok (has none "; no field named $nope")))))

(deftest wat-user-code
  (with-wat-session (s '())
    (ok (has (micro:run-user-code s "(i32.const 1) (i64.const -1)")
             (format nil "=> (i32.const 1)~%=> (i64.const -1)")))
    (ok (equal '(:code :output) (mapcar #'micro:record-kind (micro:image-history s))))))

(deftest wat-host-imports
  (with-wat-session (s (list "(call $square (i32.const 7))")
                    :host-imports (list (cons "square"
                                              (stack-wasm:make-host-function
                                               '((:i32) (:i32)) (lambda (x) (* x x))))))
    (micro:run-prompt s "go")
    (ok (has (last-output s) "=> (i32.const 49)"))))

(deftest wat-module-replaces-instance
  (with-wat-session (s (list (format nil "(module~%  (import \"micro\" \"print_i32\" (func $p (param i32)))~%  (func $one (result i32) (call $p (i32.const 3)) (i32.const 1)))")
                             "(call $one)"
                             "(i32.const 2)"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (first outs) "=> added func"))
      (ok (has (second outs) "3"))
      (ok (has (second outs) "=> (i32.const 1)"))
      (ok (has (third outs) "=> (i32.const 2)") "no globals: the last good values stay"))))

(deftest wat-save-and-resume
  (let ((dir (test-directory))
        (before nil))
    (micro:with-session (s :model (micro:make-scripted-model
                                   (list (format nil ";; a counter~%(global $n (mut i32) (i32.const 0))~%(global.set $n (i32.const 41))~%;; the next number~%(func $next (result i32)~%  (global.set $n (i32.add (global.get $n) (i32.const 1)))~%  (global.get $n))~%(data (i32.const 0) \"saved\")~%(call $system_write (i32.const 0) (i32.const 5))")))
                           :directory dir :language :wat :save-p t)
      (ok (eq :done (micro:run-prompt s "count")) "--save goes on")
      (setf before (micro:image-history s))
      (let ((wasm (merge-pathnames "session.wasm" dir)))
        (ok (probe-file wasm) "session.wasm after the idle turn")
        (ok (typep (stack-wasm:read-wasm wasm) 'stack-wasm:wasm-module) "a standard module"))
      (ok (probe-file (micro:session-log-path s)) "session.wat, which --replay reads (#34: tests/wat-replay-test.lisp)"))
    (testing "--resume starts from session.wasm"
      (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat :resume t)
        (ok (has (micro:run-user-code s "(call $next)") "=> (i32.const 42)") "the global kept its value")
        (ok (has (micro:run-user-code s "(describe $next)") ";; the next number") "comments came back")
        (ok (equal "saved" (micro:image-system s)) "the system prompt")
        (let ((history (micro:image-history s)))
          (ok (equal before (subseq history 0 (length before))) "the history"))))
    (testing "no save in the directory"
      (ok (signals (micro:with-session (s :model (micro:make-scripted-model '()) :directory (test-directory)
                                          :language :wat :resume t)
                     s)
                   'micro:image-start-error)))))
