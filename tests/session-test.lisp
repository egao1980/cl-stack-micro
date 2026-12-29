(in-package #:cl-stack-micro/tests)

;;; The loop against a real spawned Slynk image, with a scripted model.

(defun test-directory ()
  (let ((dir (merge-pathnames (format nil "cl-stack-micro-tests/~36r/" (random (expt 36 8) (make-random-state t)))
                              (uiop:temporary-directory))))
    (ensure-directories-exist dir)
    dir))

(defmacro with-test-session ((s replies &key (model (gensym "MODEL")) input) &body body)
  `(let ((,model (micro:make-scripted-model ,replies)))
     (declare (ignorable ,model))
     (micro:with-session (,s :model ,model :directory (test-directory)
                             :input-hook ,(or input '(lambda (prompt) (declare (ignore prompt)) nil)))
       ,@body)))

(defun output-records (session)
  "Output record values from the image's history."
  (loop for r in (micro:image-history session)
        when (eq (micro:record-kind r) :output) collect (micro:record-value r)))

(defun last-output (session) (car (last (output-records session))))

(defun has (text part) (and (stringp text) (search part text) t))

(defun call-texts (model n)
  "Texts of the turns of model call N (0-based)."
  (mapcar #'llm:turn-text (nth n (micro:scripted-model-calls model))))

(deftest image-is-this-lisp
  (with-test-session (s '())
    (ok (has (micro:run-user-code s "(lisp-implementation-type)")
             (format nil "=> ~s" (lisp-implementation-type)))
        "the spawned image is the harness's own Lisp")))

(deftest plain-turn
  (with-test-session (s '("(+ 1 2)") :model m)
    (ok (eq (micro:run-prompt s "add") :done))
    (ok (= 2 (length (micro:scripted-model-calls m))) "the empty reply ends the turn")
    (let ((history (micro:image-history s)))
      (ok (equal (mapcar #'micro:record-kind history) '(:input :code :output)))
      (ok (equal (micro:record-value (second history)) "(+ 1 2)"))
      (ok (has (micro:record-value (third history)) "=> 3"))
      (ok (has (micro:record-value (third history)) "meter: ctx")))
    (testing "the model saw input, code and output as user / assistant / user"
      (ok (equal (mapcar #'llm:llm-turn-role (second (micro:scripted-model-calls m)))
                 '(:system :user :assistant :user))))
    (testing "the log"
      (let ((log (uiop:read-file-string (micro:session-log-path s))))
        (ok (has log ";; > add"))
        (ok (has log "(+ 1 2)"))
        (ok (has log ";; => 3"))))))

(deftest forms-and-star
  (with-test-session (s '("(defun sq (x) (* x x)) (sq 4) (sq 5) (list * ** ***)"))
    (micro:run-prompt s "go")
    (let ((out (last-output s)))
      (ok (has out "=> SQ"))
      (ok (has out "=> 16"))
      (ok (has out "=> (25 16 SQ)")))))

(deftest printed-output
  (let ((seen (make-string-output-stream)))
    (with-test-session (s '("(progn (format t \"hello~%\") 7)"))
      (setf (micro:session-output-hook s) (lambda (text) (write-string text seen)))
      (micro:run-prompt s "go")
      (ok (has (get-output-stream-string seen) "hello") "the user saw it")
      (ok (has (last-output s) "hello") "the model got a copy")
      (ok (has (last-output s) "=> 7")))))

(deftest thinking-and-fence
  (with-test-session (s (list (list (format nil "```lisp~%(+ 2 3)~%```") :thinking "sum it")) :model m)
    (micro:run-prompt s "go")
    (let ((code (micro:record-value (second (micro:image-history s)))))
      (ok (equal code (format nil ";;@think 1~%;; sum it~%~%(+ 2 3)"))
          "thinking is a tagged block in the code record"))
    (ok (has (last-output s) "=> 5"))
    (ok (notany (lambda (text) (has text "sum it")) (call-texts m 1))
        "the next call does not send the summary as text")
    (ok (has (uiop:read-file-string (micro:session-log-path s)) ";; sum it")
        "the log keeps it")))

(deftest thinking-only-reply
  (let ((shown '()))
    (with-test-session (s (list (list "" :thinking "nothing left to do")))
      (setf (micro:session-display-hook s) (lambda (kind text) (push (cons kind text) shown)))
      (ok (eq (micro:run-prompt s "go") :done))
      (ok (has (uiop:read-file-string (micro:session-log-path s)) ";; nothing left to do"))
      (ok (find-if (lambda (e) (has (cdr e) ";; nothing left to do")) shown) "the user sees it"))))

(deftest refusal-is-an-error
  (with-test-session (s (list (llm:make-llm-response :parts '() :finish-reason :stop)))
    (ok (signals (micro:run-prompt s "go") 'micro:model-reply-error))
    (ok (has (uiop:read-file-string (micro:session-log-path s)) "model call failed"))))

(deftest turn-ends-in-debugger
  (with-test-session (s '("(error \"left open\")"))
    (ok (eq (micro:run-prompt s "go") :debugger))
    (ok (has (uiop:read-file-string (micro:session-log-path s)) "debugger open"))))

(deftest compiler-chatter-is-feedback
  ;; An undefined call need not warn. Signal during macro expansion on every Lisp.
  (let ((seen (make-string-output-stream)))
    (with-test-session (s '("(defmacro noisy () (warn \"compiler ~A\" :feedback) nil)
                             (compile nil '(lambda () (noisy)))"))
      (setf (micro:session-output-hook s) (lambda (text) (write-string text seen)))
      (micro:run-prompt s "go")
      (ok (not (has (string-upcase (get-output-stream-string seen)) "COMPILER FEEDBACK"))
          "not printed output")
      (ok (has (string-upcase (last-output s)) "COMPILER FEEDBACK") "the model sees it"))))

(deftest unreadable-reply
  (with-test-session (s '("(defun broken (x) (+ x 1)"))
    (micro:run-prompt s "go")
    (let ((out (last-output s)))
      (ok (has out "unbalanced parens"))
      (ok (has out "not run")))))

(deftest history-trim-honoured
  (with-test-session (s '("(setf *history* (last *history* 1))" "1") :model m)
    (micro:run-prompt s "first prompt")
    (let ((texts (call-texts m 1)))
      (ok (notany (lambda (text) (has text "first prompt")) texts)
          "the trimmed input is gone from the next call"))))

(deftest bad-history-recovered
  (with-test-session (s '("(setf *history* 42)" "(+ 1 1)"))
    (micro:run-prompt s "go")
    (ok (listp (micro:image-history s)))
    (ok (some (lambda (o) (has o "*history* had a bad shape")) (output-records s)))))

(deftest system-edit-sent
  (with-test-session (s '("(setf *system* \"NEW SYSTEM\")") :model m)
    (micro:run-prompt s "go")
    (ok (equal (first (call-texts m 0)) micro:+system-prompt+))
    (ok (equal (first (call-texts m 1)) "NEW SYSTEM"))))

(defparameter +batch-scene+
  "(defun parse-record (r) (if (eq r :bad) (error \"bad record ~s\" r) r))
(defun load-batch (records)
  (declare (optimize (debug 3)))
  (mapcar #'parse-record records))
(load-batch '(1 :bad 3))
(+ 5 5)")

(defun frame-gap (session capability)
  "The image's reason it lacks CAPABILITY (repl-capability-gaps), or NIL."
  (cdr (assoc capability (repl-protocol:repl-capability-gaps (micro:session-connection session)))))

(deftest debugger-restart-frame
  (let ((gaps (with-test-session (s '())
                (cons (frame-gap s :restart-frame) (frame-gap s :return-from-frame)))))
    (if (car gaps)
        ;; Slynk can't restart or return from a frame here (cl-stack-micro#9):
        ;; the harness gives the gap's reason and the level stays open.
        (with-test-session (s (list +batch-scene+ "(restart-frame 1)" "(return-from-frame 1 \"nil\")" "0"))
          (micro:run-prompt s "load the batch")
          (let ((outs (output-records s)))
            (ok (has (second outs) "restart-frame is not supported in this image: "))
            (ok (has (second outs) (car gaps)) "the gap's reason")
            (ok (has (second outs) "debugger 1") "the level stays open")
            (ok (has (third outs) "return-from-frame is not supported in this image: "))
            (ok (has (third outs) (cdr gaps))))
          (ok (= 0 (micro:session-debug-depth s))))
        (with-test-session (s (list +batch-scene+
                                    "(defun parse-record (r) (if (eq r :bad) :fixed r))"
                                    "(restart-frame 1)"))
          (micro:run-prompt s "load the batch")
          (let ((outs (output-records s)))
            (ok (has (first outs) "DEBUGGER 1  SIMPLE-ERROR: bad record :BAD"))
            (ok (has (first outs) "restarts: 0 ABORT"))
            (ok (has (first outs) "(LOAD-BATCH (1 :BAD 3))"))
            (ok (has (first outs) "; 1 form after it not run"))
            (ok (has (second outs) "debugger 1") "a redefinition leaves the level open")
            (ok (has (third outs) "=> (1 :FIXED 3)")))
          (ok (= 0 (micro:session-debug-depth s)))))))

(deftest debugger-integer-restart
  (with-test-session (s (list "(restart-case (error \"boom\") (use-zero () :report \"Use 0\" 0))"
                              "0"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (first outs) "0 USE-ZERO (Use 0)"))
      (ok (has (second outs) "=> 0")))
    (ok (= 0 (micro:session-debug-depth s)))))

;;; Restarts that take a value (cl-stack-micro#15): the model picks one by
;;; number and supplies the value in its next reply.

(defparameter +parse-scene+
  "(defun parse (x)
  (restart-case (parse-integer x)
    (use-value (v) :report \"Return a value instead\" v)
    (skip () :report \"Return NIL\" nil)))
(list (parse \"abc\") :ok)"
  "A restart-case USE-VALUE with a required argument and no :interactive reader.")

(defparameter +interactive-scene+
  "(defun parse2 (x)
  (restart-case (parse-integer x)
    (use-value (v) :report \"Return a value instead\"
      :interactive (lambda () (format *query-io* \"Value for ~a: \" x) (finish-output *query-io*)
                     (list (eval (read *query-io*))))
      v)))
(list (parse2 \"abc\") :ok)"
  "A USE-VALUE with its own :interactive reader.")

(defparameter +reading-restart-scene+
  "(defun ask-scene ()
  (block b
    (restart-bind ((ask-me (lambda ()
                             (format *query-io* \"Number please: \") (finish-output *query-io*)
                             (return-from b (list (eval (read *query-io*)) :ok)))
                           :report-function (lambda (s) (write-string \"Ask for a number\" s))))
      (error \"need a number\"))))
(ask-scene)"
  "A restart that takes no arguments and reads from *QUERY-IO* itself.")

(defun asking-input (box)
  "An input hook that records each prompt in (car BOX) and answers 7."
  (lambda (prompt) (push prompt (car box)) "7"))

(deftest restart-value-by-number
  (let ((asked (list nil)))
    (with-test-session (s (list +parse-scene+ "0" "(+ 40 2)") :model m :input (asking-input asked))
      (ok (eq (micro:run-prompt s "go") :done))
      (let ((outs (output-records s)))
        (ok (has (first outs) "0 USE-VALUE (Return a value instead) [value]")
            "the restart line says it takes a value")
        (ok (has (first outs) "1 SKIP (Return NIL) ") "SKIP takes none")
        (ng (has (first outs) "(Return to SLY's top level.) [value]") "ABORT takes none")
        (ok (has (second outs) "; restart 0 USE-VALUE takes a value: reply with one Lisp form")
            "the harness asks for the value")
        (ok (has (third outs) "=> (42 :OK)") "the resumed call's value comes back"))
      (ok (null (car asked)) "the user was not asked")
      (ok (= 0 (micro:session-debug-depth s))))))

(deftest restart-value-interactive
  ;; cl-stack-micro#25: a restart with its own :interactive reader is invoked
  ;; plainly: the model gets the restart's own prompt, its next reply answers it
  (let ((asked (list nil)))
    (with-test-session (s (list +interactive-scene+ "0" "(+ 40 2)") :input (asking-input asked))
      (ok (eq (micro:run-prompt s "go") :done))
      (let ((outs (output-records s)))
        (ok (has (first outs) "0 USE-VALUE (Return a value instead) [value]") "it takes a value")
        #+sbcl ; elsewhere the reader is not known: the harness asks (repl-protocol#49)
        (ok (has (second outs) "; restart 0 USE-VALUE asks: Value for abc:")
            "the restart's own prompt")
        #+sbcl
        (ng (has (second outs) "takes a value: reply with one Lisp form") "the harness does not ask")
        (ok (has (third outs) "=> (42 :OK)") "the value goes to the restart"))
      (ok (null (car asked)) "the restart's reader does not ask the user")
      (ok (= 0 (micro:session-debug-depth s))))))

(deftest restart-value-standard-reader
  ;; cl-stack-micro#25: SBCL's own USE-VALUE on an unbound variable reads its value
  #-sbcl (skip "which restarts have a reader is known on SBCL only (repl-protocol#43)")
  #+sbcl
  (with-test-session (s (list "(list (+ 1 (symbol-value (intern \"NO-SUCH-VARIABLE\"))) :ok)"
                              "1" "41"))
    (ok (eq (micro:run-prompt s "go") :done))
    (let ((outs (output-records s)))
      (ok (has (first outs) "1 USE-VALUE"))
      (ok (has (second outs) "; restart 1 USE-VALUE asks: Enter a form to be evaluated:")
          "SBCL's own prompt")
      (ok (has (third outs) "=> (42 :OK)")))
    (ok (= 0 (micro:session-debug-depth s)))))

(deftest restart-read-answered-by-model
  (let ((asked (list nil)))
    (with-test-session (s (list +reading-restart-scene+ "0" "(+ 40 2)") :input (asking-input asked))
      (ok (eq (micro:run-prompt s "go") :done))
      (let ((outs (output-records s)))
        (ok (has (first outs) "0 ASK-ME (Ask for a number) "))
        (ok (has (second outs) "; restart 0 ASK-ME asks: Number please:")
            "the restart's own prompt")
        (ok (has (third outs) "=> (42 :OK)") "the reply was the answer"))
      (ok (null (car asked)) "the user was not asked")
      (ok (= 0 (micro:session-debug-depth s))))))

(deftest restart-then-read-line-asks-user
  (let ((asked (list nil)))
    (with-test-session (s (list "(restart-case (error \"boom\") (ask () :report \"Ask the user\" (list (read-line) :ok)))"
                                "0")
                          :input (asking-input asked))
      (micro:run-prompt s "go")
      (ok (has (second (output-records s)) "=> (\"7\" :OK)"))
      (ok (= 1 (length (car asked))) "a (read-line) in the resumed code asks the user"))))

(deftest restart-value-empty-reply
  (testing "harness-asked value"
    (with-test-session (s (list +parse-scene+ "0" "" "1") :model m)
      (ok (eq (micro:run-prompt s "go") :debugger) "the empty reply ends the turn")
      (ok (= 1 (micro:session-debug-depth s)) "same debugger level")
      (ok (eq (micro:run-prompt s "skip it") :done))
      (ok (has (last-output s) "restart 0 USE-VALUE not invoked")
          "the next output record says the restart was left")
      (ok (has (last-output s) "=> (NIL :OK)") "the level was still there")))
  (testing "restart's own read"
    (with-test-session (s (list +reading-restart-scene+ "0" ""))
      (ok (eq (micro:run-prompt s "go") :debugger))
      (ok (= 1 (micro:session-debug-depth s)) "back to the same level")
      (ok (has (micro:run-user-code s "(+ 1 1)") "=> 2") "the image still answers"))))

(deftest restart-value-error
  (with-test-session (s (list +parse-scene+ "0" "(error \"bad value\")" "1" "(+ 40 2)"))
    (ok (eq (micro:run-prompt s "go") :done))
    (let ((outs (output-records s)))
      (ok (has (third outs) "bad value") "the error is shown")
      (ok (has (third outs) "DEBUGGER 2") "one level deeper; USE-VALUE not invoked")
      (ok (has (third outs) "1 USE-VALUE (Return a value instead) [value]") "still there")
      (ok (has (fourth outs) "takes a value") "picked again from level 2")
      (ok (has (fifth outs) "=> (42 :OK)") "the call resumes"))
    (ok (= 0 (micro:session-debug-depth s)))))

(deftest restart-value-after-abort
  ;; cl-stack-micro#25 (repl-protocol#45): an ABORT back to level 1, then a
  ;; value given there: the resumed call's value comes back
  (with-test-session (s (list +parse-scene+ "0" "(error \"bad value\")" "0" "0" "(+ 40 2)"))
    (ok (eq (micro:run-prompt s "go") :done))
    (let ((outs (output-records s)))
      (ok (has (third outs) "DEBUGGER 2"))
      (ok (has (fourth outs) "DEBUGGER 1") "back to level 1")
      (ok (has (fourth outs) "0 USE-VALUE (Return a value instead) [value]") "its restarts keep their classes")
      (ok (has (fifth outs) "takes a value"))
      (ok (has (sixth outs) "=> (42 :OK)") "the value comes back"))
    (ok (= 0 (micro:session-debug-depth s)))))

(deftest eval-in-frame-resumes
  (let ((gap (with-test-session (s '()) (frame-gap s :eval-in-frame))))
    (if gap
        (skip (format nil "eval-in-frame runs a copy of the locals here: ~a" gap))
        (with-test-session (s (list +parse-scene+ "(eval-in-frame 0 \"(invoke-restart 'use-value 42)\")"))
          (micro:run-prompt s "go")
          (ok (has (second (output-records s)) "=> (42 :OK)")
              "the resumed call's value comes back (cl-stack-micro#15)")
          (ok (= 0 (micro:session-debug-depth s)))))))

(deftest debugger-lookups
  ;; ABCL can include the debugger hook's own frames before INVOKE-DEBUGGER.
  ;; Ask for the frame number in this stop, as a model would.
  (let* ((session nil)
         (frame nil)
         (target #+ecl "#<bytecompiled-function LOAD-BATCH"
                 #+abcl "(WORK::LOAD-BATCH (1 :BAD 3))"
                 #-(or ecl abcl) "(LOAD-BATCH (1 :BAD 3))")
         (replies
           (list +batch-scene+ "(backtrace 0 12)"
                 (lambda (turns)
                   (declare (ignore turns))
                   (let ((trace (second (output-records session))))
                     (setf frame (loop for i downfrom 11 to 0
                                       when (has trace (format nil "~d ~a" i target))
                                         return i)))
                   (format nil "(frame-locals ~d)" (or frame 0)))
                 (lambda (turns)
                   (declare (ignore turns))
                   (format nil "(eval-in-frame ~d \"(length records)\")" (or frame 0)))
                 "0")))
    (with-test-session (s replies)
      (setf session s)
      (micro:run-prompt s "go")
      (let ((outs (output-records s)))
        (ok (has (first outs) #+abcl "(WORK::PARSE-RECORD :BAD)" #-abcl target)
            "the block shows the user's frames")
        (ok frame "the backtrace identifies LOAD-BATCH")
        #+ecl (ok (has (second outs) "0 DEBUG-IN-EMACS"))
        #+abcl (ok (has (second outs) "(INVOKE-DEBUGGER "))
        (ok (has (third outs) "RECORDS = (1 :BAD 3)"))
        (ok (has (fourth outs) "=> 3"))))))

;;; Look-ups as plain forms (cl-stack-micro#21): arglist, xref and
;;; find-definitions go to repl-protocol, at any time; the answer is for the
;;; model alone.

(defparameter +lookup-scene+
  "(defun helper (x) (* 2 x)) (defun user-fn (y) (helper (1+ y)))")

(deftest lookups-as-forms
  (let ((shown '()))
    (with-test-session (s (list +lookup-scene+
                                "(arglist 'helper) (xref :calls 'helper) (find-definitions 'user-fn) (arglist 'no-such-function)"))
      (setf (micro:session-display-hook s) (lambda (kind text) (push (cons kind text) shown)))
      (micro:run-prompt s "go")
      (let ((out (last-output s)))
        (ok (search "(helper x)" out :test #'char-equal) "arglist")
        (ok (or (has out (format nil "~%USER-FN  ")) #-sbcl (has out "; no :calls entries for HELPER")) "who calls helper (not recorded for eval'd code off SBCL)")
        (ok (or (has out "(DEFUN USER-FN)")
                #-sbcl (has out "; no definitions of USER-FN")
                #-sbcl (has out "; find-definitions failed in the image:"))
            "find-definitions (no source for eval'd code off SBCL)")
        (ok (has out "; no function or macro named NO-SUCH-FUNCTION") "an unknown name"))
      (ok (notany (lambda (e) (search "(helper x)" (cdr e) :test #'char-equal)) shown) "not on the user's screen")
      (ok (= 0 (micro:session-debug-depth s)) "a look-up leaves no debugger level (ECL's Slynk errors in find-definitions)"))))

(deftest lookups-in-the-debugger
  (with-test-session (s (list +batch-scene+ "(arglist 'load-batch)" "(xref :calls 'nobody-calls-this)"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (search "(load-batch records)" (second outs) :test #'char-equal))
      (ok (has (third outs) "; no :calls entries for NOBODY-CALLS-THIS"))
      (ok (has (third outs) "debugger 1") "the level stays open"))))

(deftest lookup-defined-in-work-wins
  (with-test-session (s (list "(defun arglist (x) (list :mine x)) (arglist 'car)"))
    (micro:run-prompt s "go")
    (ok (has (last-output s) "=> (:MINE CAR)"))))

(deftest lookup-bounded-by-value-cap
  (with-test-session (s '())
    (micro:run-user-code s "(setf *value-cap* 20)")
    (micro:run-user-code s "(defun long-arglist (alpha beta gamma delta epsilon zeta eta theta) (list alpha beta gamma delta epsilon zeta eta theta))")
    (ok (has (micro:run-user-code s "(arglist 'long-arglist)") "more characters cut"))))

(deftest debugger-depth-cap
  (let ((micro:*max-debug-depth* 2))
    (with-test-session (s '("(error \"one\")" "(error \"two\")" "(error \"three\")"))
      (micro:run-prompt s "go")
      (ok (has (third (output-records s)) "over the cap of 2"))
      (ok (= 0 (micro:session-debug-depth s))))))

(deftest timeout-lands-in-debugger
  (with-test-session (s '("(setf *timeout* 2)" "(loop (sleep 0.1))" "1"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (second outs) "DEBUGGER 1"))
      (ok (has (second outs) "Interrupt")))
    (ok (= 0 (micro:session-debug-depth s)))))

(deftest user-code-line
  (with-test-session (s '() :model m)
    (let ((out (micro:run-user-code s "(* 6 7)")))
      (ok (has out "=> 42")))
    (ok (null (micro:scripted-model-calls m)) "no model turn")
    (ok (equal (mapcar #'micro:record-kind (micro:image-history s)) '(:code :output)))
    (testing "in the debugger"
      (micro:run-user-code s "(error \"stop\")")
      (ok (= 1 (micro:session-debug-depth s)))
      (ok (has (micro:run-user-code s "(+ 1 1)") "=> 2"))
      (micro:run-user-code s "0")
      (ok (= 0 (micro:session-debug-depth s))))))

(deftest read-line-asks-the-user
  (with-test-session (s '("(list (read-line) 1)")
                      :input (lambda (prompt) (declare (ignore prompt)) "hello there"))
    (micro:run-prompt s "go")
    (ok (has (last-output s) "=> (\"hello there\" 1)"))
    (ok (member "hello there" (micro:image-history s) :key #'micro:record-value :test #'equal)
        "the answer is an input record")))

;;; Output bounds (#16): limits are WORK variables, read each reply.

(deftest limits-are-image-variables
  (with-test-session (s '())
    (ok (has (micro:run-user-code s "(list *value-cap* *output-cap* *print-length* *print-level* *print-circle*)")
             "=> (2000 6000 100 8 T)")
        "caps in WORK, CL print variables set at bootstrap")
    (ok (has (micro:run-user-code s "(format nil \"~a\" (make-list 300 :initial-element 1))")
             "1 1 ...")
        "the model's own printing is bounded in a worker thread")
    (ok (has (micro:run-user-code s "(let ((c (list 1 2))) (setf (cdr (last c)) c) c)")
             "=> #1=(1 2 . #1#)"))))

(deftest value-cap-raised
  (with-test-session (s '())
    (let ((big "(make-string 5000 :initial-element #\\a)"))
      (ok (has (micro:run-user-code s big) "; … 3002 more characters cut") "cut at 2000 (the string and its quotes)")
      (micro:run-user-code s "(setf *value-cap* 10000)")
      (let ((out (micro:run-user-code s big)))
        (ok (not (has out "cut")) "a raised cap shows it whole")
        (ok (> (length out) 5000))))))

(deftest cap-bad-shape-put-back
  (with-test-session (s '())
    (micro:run-user-code s "(setf *output-cap* :lots)")
    (ok (has (micro:run-user-code s "*output-cap*") "*output-cap* had a bad shape: put back 6000"))
    (ok (has (micro:run-user-code s "*output-cap*") "=> 6000"))))

(deftest printed-output-head-and-tail
  (let ((seen (make-string-output-stream))
        (notes '()))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory (test-directory)
                           :display-cap 3000
                           :output-hook (lambda (text) (write-string text seen))
                           :display-hook (lambda (kind text) (when (eq kind :note) (push text notes))))
      (let ((out (micro:run-user-code s "(dotimes (i 5000) (print i))"))
            (screen (get-output-stream-string seen)))
        (testing "the model gets a head and a tail"
          (ok (has out (format nil "~%0 ~%1 ")))
          (ok (has out (format nil "~%4999 ")) "the last line")
          (ok (has out "characters cut"))
          (ok (< (length out) 7000)))
        (testing "the screen is capped per form, with a note and the tail"
          (ok (< (length screen) 4000))
          (ok (has screen (format nil "~%4999 ")))
          (ok (some (lambda (n) (has n "not shown")) notes)))))))

(deftest eval-in-frame-bounded
  #+(or ecl abcl) (skip "eval-in-frame runs on copies of the locals here")
  #-(or ecl abcl)
  (with-test-session (s (list "(defun g (x y) (declare (optimize (debug 3))) (error \"boom ~a ~a\" (car x) (length y)))
(let ((c (list 1 2 3))) (setf (cdr (last c)) c) (g c (make-list 100000 :initial-element 7)))"
                              "(eval-in-frame 0 \"x\")"
                              "(eval-in-frame 0 \"y\")"
                              "(eval-in-frame 0 \"(make-string 50000 :initial-element #\\\\b)\")"
                              "0"))
    (micro:run-prompt s "go")
    (let ((outs (output-records s)))
      (ok (has (second outs) "=> #1=(1 2 3 . #1#)") "circular: the image's *print-circle*")
      (ok (has (third outs) "7 7 ...)") "long: the image's *print-length*")
      (ok (< (length (third outs)) 600))
      (ok (has (fourth outs) "more characters cut") "a long string: the harness's value cap")
      (ok (< (length (fourth outs)) 2200)))))

(deftest save-and-resume
  #+win32 (skip "saving is not supported on Windows yet")
  #-(or sbcl ccl) (skip "saving needs SBCL or CCL")
  #+(and (or sbcl ccl) (not win32))
  (let ((dir (test-directory)))
    (micro:with-session (s :model (micro:make-scripted-model '("(defun keep-me () 42)"))
                           :directory dir :save-p t)
      (micro:run-prompt s "go")
      (ok (probe-file (merge-pathnames "image.core" dir)) "a core after the idle turn")
      (ok (has (micro:run-user-code s "(keep-me)") "=> 42") "the session goes on in the saved core"))
    (micro:with-session (s :model (micro:make-scripted-model '()) :directory dir :resume t)
      (ok (has (micro:run-user-code s "(keep-me)") "=> 42") "--resume starts from it")
      (ok (member "go" (micro:image-history s) :key #'micro:record-value :test #'equal)
          "with the history"))))

#-(or sbcl ccl)
(deftest save-reports-and-goes-on
  (let ((dir (test-directory)))
    (micro:with-session (s :model (micro:make-scripted-model '("(defun keep-me () 42)"))
                           :directory dir :save-p t)
      (micro:run-prompt s "go")
      (ok (not (probe-file (merge-pathnames "image.core" dir))) "no core")
      (ok (has (micro:run-user-code s "(keep-me)") "=> 42") "the session goes on"))))
