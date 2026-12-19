(in-package #:cl-stack-micro/tests)

;;; WAT replay (cl-stack-micro#34, README "Log, save, replay" under WAT mode):
;;; rebuild a WAT session from session.wat in a fresh start module.

(defparameter +wat-scene-replies+
  (list (format nil ";; a counter and a square~%(global $n (mut i32) (i32.const 0))~%(func $sq (param $x i32) (result i32)~%  (i32.mul (local.get $x) (local.get $x)))")
        (format nil "(global.set $n (i32.const 5))~%(call $print_i32 (i32.const 987654))")
        (format nil "~a~%(call $avg (i32.const 10) (i32.const 0))" +avg+)
        (format nil "(func $avg (param $sum i32) (param $n i32) (result i32)~%  (if (result i32) (i32.eqz (local.get $n)) (then (i32.const 0))~%    (else (i32.div_s (local.get $sum) (local.get $n)))))")
        "(restart-frame 0)"
        (format nil "(global $len (mut i32) (i32.const 0))~%(global.set $len (call $read_line (i32.const 100) (i32.const 50)))"))
  "A WAT turn with a definition, a side effect and printed output, a trap fixed
by redefinition and (restart-frame 0) in the debugger, and a read_line answer.")

(defun record-wat-scene (dir)
  "Run the scene and one ! line in a WAT session in DIR, then close it.
-> the history at the end."
  (micro:with-session (s :model (micro:make-scripted-model +wat-scene-replies+) :directory dir
                         :language :wat
                         :input-hook (lambda (prompt) (declare (ignore prompt)) "forty-two"))
    (micro:run-prompt s "build it")
    (micro:run-user-code s "(call $sq (i32.const 3))")
    (micro:image-history s)))

(defun wat-log-lines (dir)
  (uiop:split-string (uiop:read-file-string (merge-pathnames "session.wat" dir))
                     :separator '(#\Newline)))

(defun write-wat-log (dir records)
  "Write session.wat in DIR: the format 1 WAT header, then RECORDS, each a list
(tag-line body-line ...), followed by a blank line."
  (with-open-file (out (merge-pathnames "session.wat" dir) :direction :output
                                                          :if-exists :supersede :external-format :utf-8)
    (format out ";;;; cl-stack-micro session log, format 1, wat~%~%")
    (dolist (record records)
      (format out "~{~a~%~}~%" record))))

(deftest wat-log-marks-the-scene
  (let* ((dir (test-directory))
         (history (record-wat-scene dir))
         (lines (wat-log-lines dir)))
    (ok (member ";;@output :debugger 1" lines :test #'equal) "the trap left the debugger open")
    (ok (member ";;@code :debugger 1" lines :test #'equal) "the fix and the restart are debugger replies")
    (ok (member ";;@input :answer t" lines :test #'equal) "the read_line answer")
    (ok (= (count :code history :key #'micro:record-kind)
           (count-if (lambda (l) (and (>= (length l) 7) (string= ";;@code" l :end2 7))) lines))
        "one code tag per code record")))

(deftest wat-replay-rebuilds-the-session
  (let* ((dir (test-directory))
         (before (record-wat-scene dir))
         (asked '())
         (printed (make-string-output-stream))
         (model (micro:make-scripted-model '())))
    (micro:with-session (s :model model :directory dir :language :wat
                           :input-hook (lambda (prompt) (push prompt asked) nil)
                           :output-hook (lambda (text) (write-string text printed)))
      (let ((r (micro:replay-session s)))
        (ok (eq :full (getf r :mode)) "full is the default")
        (ok (eql 7 (getf r :records)) "six model replies and one ! line")
        (ok (eql 0 (getf r :divergences)))
        (ok (eql 0 (getf r :aborted)))
        (ok (plusp (getf r :forms)))
        (ok (equal before (micro:image-history s)) "the history is what it was")
        (ok (= 0 (micro:session-debug-depth s)) "the fix and (restart-frame 0) were fed back")
        (ok (null asked) "the user was not asked")
        (ok (null (micro:scripted-model-calls model)) "the model was not called")
        (ok (not (search "987654" (get-output-stream-string printed)))
            "printed output of replayed code is dropped")
        (ok (member ";;@note" (wat-log-lines dir) :test #'equal) "the replay left a note")
        (ok (has (micro:run-user-code s "(call $sq (global.get $n))") "=> (i32.const 25)")
            "definitions and the global's value came back")
        (ok (has (micro:run-user-code s "(call $avg (i32.const 1) (i32.const 0))") "=> (i32.const 0)")
            "the fix wins")
        (ok (has (micro:run-user-code s "(global.get $len)") "=> (i32.const 9)")
            "read_line got the recorded answer")))))

(deftest wat-replay-through-with-session-and-again
  (let ((dir (test-directory))
        (before '()))
    (record-wat-scene dir)
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat
                           :replay :full)
      (micro:run-user-code s "(func $k (result i32) (i32.const 7))")
      (setf before (micro:image-history s)))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat
                           :replay :full)
      (ok (equal before (micro:image-history s)) "the first replay added no records")
      (ok (has (micro:run-user-code s "(call $k)") "=> (i32.const 7)"))
      (ok (has (micro:run-user-code s "(call $sq (i32.const 4))") "=> (i32.const 16)")))))

(deftest wat-replay-definitions-only
  (let ((dir (test-directory)))
    (record-wat-scene dir)
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat
                           :input-hook (lambda (prompt) (declare (ignore prompt)) "unused"))
      (let ((r (micro:replay-session s :mode :definitions)))
        (ok (eq :definitions (getf r :mode)))
        (ok (eql 0 (getf r :divergences)))
        (ok (plusp (getf r :skipped)) "instruction runs and debugger replies are skipped")
        (ok (= 0 (micro:session-debug-depth s)))
        (ok (has (micro:run-user-code s "(call $sq (i32.const 3))") "=> (i32.const 9)") "fields ran")
        (ok (has (micro:run-user-code s "(global.get $n)") "=> (i32.const 0)")
            "the global.set instruction run was skipped")
        (ok (has (micro:run-user-code s "(global.get $len)") "=> (i32.const 0)")
            "read_line did not run")
        (ok (has (micro:run-user-code s "(call $avg (i32.const 10) (i32.const 2))") "=> (i32.const 5)")
            "the first $avg: the fix was a debugger reply, skipped")))))

(deftest wat-replay-divergence-and-stop
  (let ((dir (test-directory))
        (log '((";;@code" "(func $f (result i32) (unreachable))")
               (";;@output" ";; => added func 12 $f")
               (";;@code" "(call $f)")
               (";;@output" ";; => (i32.const 1)")
               (";;@code" "(func $g (result i32) (i32.const 2))")
               (";;@output" ";; => added func 13 $g"))))
    (write-wat-log dir log)
    (testing "a divergence warns and aborts the extra level"
      (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat)
        (let* ((seen '())
               (r (handler-bind ((micro:replay-divergence
                                   (lambda (w)
                                     (push (list (micro:replay-divergence-code w)
                                                 (micro:replay-divergence-logged-depth w)
                                                 (micro:replay-divergence-depth w))
                                           seen)
                                     (muffle-warning w))))
                    (micro:replay-session s))))
          (ok (equal '(("(call $f)" 0 1)) seen))
          (ok (eql 1 (getf r :divergences)))
          (ok (eql 1 (getf r :aborted)))
          (ok (= 0 (micro:session-debug-depth s)))
          (ok (has (micro:run-user-code s "(call $g)") "=> (i32.const 2)") "the replay went on"))))
    (write-wat-log dir log)
    (testing "stop-replay stops there"
      (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :language :wat)
        (handler-bind ((micro:replay-divergence
                         (lambda (w) (declare (ignore w)) (invoke-restart 'micro:stop-replay))))
          (micro:replay-session s))
        (ok (not (has (micro:run-user-code s "(call $g)") "=> (i32.const 2)"))
            "records after the stop did not run")))))

(deftest wat-replay-refuses-a-missing-log
  (micro:with-session (s :model (micro:make-scripted-model '()) :directory (test-directory) :language :wat)
    (ok (signals (micro:replay-session s) 'micro:replay-error))))

(deftest wat-prompt-describes-printed-values
  (ok (has micro:+wat-system-prompt+ "(struct.new")
      "a value wasm can build again comes back as the WAT that builds it")
  (ok (has micro:+wat-system-prompt+ "as a ;; comment")
      "one it cannot comes back as a ;; comment"))
