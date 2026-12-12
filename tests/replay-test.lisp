(in-package #:cl-stack-micro/tests)

;;; Replay (cl-stack-micro#17): rebuild a session from its session.lisp in
;;; a fresh image, after the old image was killed. README "After a crash".

(defparameter +scene-replies+
  (list "(defun f (x) (* x 2))
(defvar *count* 0)"
        "(defun f (x) (+ x 100))
(defun g (x)
  (restart-case (if (minusp x) (error \"negative ~a\" x) x)
    (use-zero () :report \"Use 0\" 0)))"
        "(g -1)"
        "0"
        "(incf *count*)"
        "(defparameter *answer* (read-line))"
        "(format t \"side effect~%\")")
  "A turn with a redefinition, an error answered by restart number, a side
effect, a (read-line) answer and printed output.")

(defun record-scene (dir)
  "Run the scene and one ! line in a session in DIR, then kill its image.
→ the history just before the kill."
  (micro:with-session (s :model (micro:make-scripted-model +scene-replies+) :directory dir
                         :input-hook (lambda (prompt) (declare (ignore prompt)) "forty-two"))
    (micro:run-prompt s "build it")
    (micro:run-user-code s "(f 1)")
    (prog1 (micro:image-history s)
      (repl-protocol:repl-disconnect (micro:session-connection s) :kill t))))

(defun log-lines (dir)
  (uiop:split-string (uiop:read-file-string (merge-pathnames "session.lisp" dir))
                     :separator '(#\Newline)))

(deftest log-format
  (let* ((dir (test-directory))
         (history (record-scene dir))
         (lines (log-lines dir)))
    (ok (equal (first lines) ";;;; cl-stack-micro session log, format 1") "the header line")
    (ok (member "(cl:defpackage \"WORK\" (:use \"COMMON-LISP\"))" lines :test #'equal))
    (ok (member "(cl:in-package \"WORK\")" lines :test #'equal))
    (ok (member ";;@input" lines :test #'equal) "a prompt")
    (ok (member ";;@code" lines :test #'equal))
    (ok (member ";;@output" lines :test #'equal))
    (ok (member ";;@output :debugger 1" lines :test #'equal) "(g -1) left the debugger open")
    (ok (member ";;@code :debugger 1" lines :test #'equal) "the restart number is a debugger reply")
    (ok (member ";;@input :answer t" lines :test #'equal) "the (read-line) answer")
    (ok (member ";; > forty-two" lines :test #'equal))
    (ok (= (count-if (lambda (r) (eq (micro:record-kind r) :code)) history)
           (count-if (lambda (l) (and (>= (length l) 7) (string= ";;@code" l :end2 7))) lines))
        "one code tag per code record")))

(deftest replay-rebuilds-a-killed-session
  (let* ((dir (test-directory))
         (before (record-scene dir))
         (asked '())
         (printed (make-string-output-stream))
         (model (micro:make-scripted-model '())))
    (micro:with-session (s :model model :directory dir
                           :input-hook (lambda (prompt) (push prompt asked) nil)
                           :output-hook (lambda (text) (write-string text printed)))
      (let ((r (micro:replay-session s)))
        (ok (eq :full (getf r :mode)) "full is the default")
        (ok (eql 8 (getf r :records)) "seven model replies and one ! line")
        (ok (eql 0 (getf r :divergences)))
        (ok (equal before (micro:image-history s)) "*history* is what it was")
        (ok (= 0 (micro:session-debug-depth s)) "the restart reply was fed back")
        (ok (null asked) "the user was not asked")
        (ok (null (micro:scripted-model-calls model)) "the model was not called")
        (ok (not (search "side effect" (get-output-stream-string printed)))
            "printed output of replayed code is dropped")
        (ok (member ";;@note" (log-lines dir) :test #'equal) "the replay left a note")
        (ok (has (micro:run-user-code s "(f 1)") "=> 101") "the redefinition wins")
        (ok (has (micro:run-user-code s "(g 5)") "=> 5"))
        (ok (has (micro:run-user-code s "*count*") "=> 1") "full mode repeats side effects")
        (ok (has (micro:run-user-code s "*answer*") "=> \"forty-two\"") "the recorded answer")))))

(deftest replay-after-a-second-crash
  (let* ((dir (test-directory))
         (before '()))
    (record-scene dir)
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :replay :full)
      (micro:run-user-code s "(defun k () 7)")
      (setf before (micro:image-history s))
      (repl-protocol:repl-disconnect (micro:session-connection s) :kill t))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :replay :full)
      (ok (equal before (micro:image-history s)) "the first replay added no records")
      (ok (has (micro:run-user-code s "(k)") "=> 7"))
      (ok (has (micro:run-user-code s "(f 1)") "=> 101")))))

(deftest replay-definitions-only
  (let* ((dir (test-directory))
         (before (record-scene dir)))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
      (let ((r (micro:replay-session s :mode :definitions)))
        (ok (eq :definitions (getf r :mode)))
        (ok (eql 0 (getf r :divergences)))
        (ok (plusp (getf r :skipped)) "(g -1), 0, (incf ...) and format were skipped")
        (ok (equal before (micro:image-history s)) "*history* is rebuilt in this mode too")
        (ok (= 0 (micro:session-debug-depth s)))
        (ok (has (micro:run-user-code s "(f 1)") "=> 101") "the last definition wins")
        (ok (has (micro:run-user-code s "(g 5)") "=> 5"))
        (ok (has (micro:run-user-code s "*count*") "=> 0") "(incf *count*) did not run again")
        (ok (has (micro:run-user-code s "*answer*") "=> \"forty-two\"")
            "a definition gets its recorded answer")))))

(deftest replay-lookups
  ;; look-ups (cl-stack-micro#21) replay as look-ups, in and out of the
  ;; debugger, and never land in it as undefined functions
  (let ((dir (test-directory)))
    (micro:with-session (s :model (micro:make-scripted-model
                                   (list "(defun h (x) (* 2 x)) (arglist 'h) (xref :calls 'h)"
                                         "(error \"stop\")"
                                         "(find-definitions 'h)"))
                           :directory dir)
      (micro:run-prompt s "go")
      (repl-protocol:repl-disconnect (micro:session-connection s) :kill t))
    (dolist (mode '(:full :definitions))
      (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
        (let ((r (micro:replay-session s :mode mode)))
          (ok (eql 0 (getf r :divergences)) (format nil "~(~a~): no divergence" mode))
          (ok (has (micro:run-user-code s "(h 4)") "=> 8")))))))

(deftest replay-restart-replies
  ;; 0.6.0: a reply that gives a restart its value, or answers the restart's
  ;; own prompt, is marked in the log and goes back to that restart
  (loop for (scene mark) in (list* (list +parse-scene+ ";;@code :debugger 1 :restart-value t")
                                   (list +reading-restart-scene+ ";;@code :debugger 1 :restart-answer t")
                                   ;; cl-stack-micro#25: an :interactive reader asks itself, where the
                                   ;; Lisp tells (repl-protocol#49)
                                   #+sbcl (list (list +interactive-scene+ ";;@code :debugger 1 :restart-answer t"))
                                   #-sbcl '())
        do (let ((dir (test-directory))
                 (before '()))
             (micro:with-session (s :model (micro:make-scripted-model
                                            (list scene "0" "(+ 40 2)" "(defun after-restart () :ok)"))
                                    :directory dir)
               (micro:run-prompt s "go")
               (setf before (micro:image-history s))
               (repl-protocol:repl-disconnect (micro:session-connection s) :kill t))
             (ok (member mark (log-lines dir) :test #'equal) mark)
             (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
               (let ((r (micro:replay-session s)))
                 (ok (eql 0 (getf r :divergences)) "the restart got its reply")
                 (ok (equal before (micro:image-history s)))
                 (ok (= 0 (micro:session-debug-depth s)))
                 (ok (has (micro:run-user-code s "(after-restart)") "=> :OK")))))))

(defparameter +fixture-log+
  (format nil "~{~a~%~}"
          '(";;;; cl-stack-micro session log, format 1"
            "(cl:defpackage \"WORK\" (:use \"COMMON-LISP\"))"
            "(cl:in-package \"WORK\")"
            ""
            ";;@input"
            ";; > go"
            ""
            ";;@code"
            "(defun twice (x) (* 2 x))"
            ""
            ";;@output"
            ";; => TWICE"
            ""
            ";;@code"
            "(gone-after-crash 5)"
            ""
            ";;@output"
            ";; => 5"
            ""
            ";;@code"
            "(values 1)"
            ""
            ";;@output :debugger 1"
            ";; DEBUGGER 1  SIMPLE-ERROR: it failed back then"
            ""
            ";;@code :debugger 1"
            "(frame-locals 0)"
            ""
            ";;@output :debugger 1"
            ";; X = 1"
            ""
            ";;@code :debugger 1"
            "0"
            ""
            ";;@output"
            ";; => 0"
            ""
            ";;@code"
            "(defparameter *name* (read-line))"
            ""
            ";;@input :answer t"
            ";; > Ada"
            ""
            ";;@output"
            ";; => *NAME*"
            ""
            ";;@note"
            ";; ; a harness note"
            ""
            ";;@code :later-key 3"
            "(defun thrice (x) (* 3 x))"
            ""
            ";;@output"
            ";; => THRICE"
            ""))
  "A hand-written format 1 log: one form that now fails where it did not
(gone-after-crash), one that now works where it failed (values 1), two
debugger replies with no debugger to answer, a (read-line) answer, a note
and a key replay does not know.")

(defun fixture-directory (&optional (text +fixture-log+))
  (let ((dir (test-directory)))
    (with-open-file (out (merge-pathnames "session.lisp" dir) :direction :output
                                                              :if-exists :supersede
                                                              :external-format :utf-8)
      (write-string text out))
    dir))

(deftest replay-handles-divergence-and-orphan-replies
  (let ((dir (fixture-directory))
        (asked '())
        (divergences '()))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir
                           :input-hook (lambda (prompt) (push prompt asked) nil))
      (let ((r (handler-bind ((micro:replay-divergence
                                (lambda (c)
                                  (push (list (micro:replay-divergence-code c)
                                              (micro:replay-divergence-logged-depth c)
                                              (micro:replay-divergence-depth c))
                                        divergences)
                                  (muffle-warning c))))
                 (micro:replay-session s :mode :full))))
        (ok (eql 7 (getf r :records)))
        (ok (eql 2 (getf r :divergences)))
        (setf divergences (reverse divergences))
        (ok (has (first (first divergences)) "gone-after-crash"))
        (ok (equal (rest (first divergences)) '(0 1)) "logged level 0, replay level 1")
        (ok (has (first (second divergences)) "(values 1)"))
        (ok (equal (rest (second divergences)) '(1 0)) "logged level 1, replay level 0")
        (ok (= 0 (micro:session-debug-depth s)) "the extra level was aborted")
        (ok (null asked) "the recorded answer was used")
        (ok (equal (mapcar #'micro:record-kind (micro:image-history s))
                   '(:input :code :output :code :output :code :output :code :output
                     :code :output :code :input :output :code :output))
            "the note is not a record")
        (ok (has (micro:run-user-code s "(twice 4)") "=> 8"))
        (ok (has (micro:run-user-code s "(thrice 2)") "=> 6") "replay went on past both")
        (ok (has (micro:run-user-code s "*name*") "=> \"Ada\""))))))

(deftest replay-definitions-skip-failures
  (let ((dir (fixture-directory)))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
      (let ((r (micro:replay-session s :mode :definitions)))
        (ok (eql 0 (getf r :divergences)) "(gone-after-crash 5) is not a definition")
        (ok (= 0 (micro:session-debug-depth s)))
        (ok (has (micro:run-user-code s "(thrice 2)") "=> 6"))
        (ok (has (micro:run-user-code s "*name*") "=> \"Ada\""))))))

(deftest stop-replay-restart
  (let ((dir (fixture-directory)))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
      (handler-bind ((micro:replay-divergence
                       (lambda (c)
                         (declare (ignore c))
                         (invoke-restart 'micro:stop-replay))))
        (micro:replay-session s))
      (ok (has (micro:run-user-code s "(and (fboundp 'twice) t)") "=> T"))
      (ok (has (micro:run-user-code s "(and (fboundp 'thrice) t)") "=> NIL")
          "nothing after the first divergence ran"))))

(deftest replay-without-an-answer-does-not-wait
  (let ((dir (fixture-directory
              (format nil "~{~a~%~}"
                      '(";;;; cl-stack-micro session log, format 1"
                        "(cl:defpackage \"WORK\" (:use \"COMMON-LISP\"))"
                        "(cl:in-package \"WORK\")"
                        ""
                        ";;@code"
                        "(defparameter *line* (read-line))"
                        ""
                        ";;@output"
                        ";; => *LINE*"
                        ""
                        ";;@code"
                        "(defun after () :ok)"
                        ""))))
        (asked '()))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir
                           :input-hook (lambda (prompt) (push prompt asked) "typed"))
      (handler-bind ((micro:replay-divergence #'muffle-warning))
        (micro:replay-session s))
      (ok (null asked) "the input hook is not called")
      (ok (= 0 (micro:session-debug-depth s)))
      (ok (has (micro:run-user-code s "(after)") "=> :OK")))))

(deftest replay-refuses-a-bad-log
  (testing "no log"
    (ok (signals (micro:with-session (s :model (micro:make-scripted-model '())
                                        :directory (test-directory) :replay :full)
                   s)
                 'micro:replay-error)))
  (testing "no format header"
    (let ((dir (fixture-directory (format nil "(+ 1 2)~%"))))
      (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir)
        (ok (signals (micro:replay-session s) 'micro:replay-error))
        (ok (signals (micro:replay-session s) 'micro:micro-error))))))
