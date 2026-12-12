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
  (let ((seen (make-string-output-stream)))
    (with-test-session (s '("(defun calls-missing () (no-such-function-xyz)) (compile 'calls-missing)"))
      (setf (micro:session-output-hook s) (lambda (text) (write-string text seen)))
      (micro:run-prompt s "go")
      (ok (not (has (get-output-stream-string seen) "NO-SUCH-FUNCTION-XYZ"))
          "not printed output")
      #+ecl (skip "ECL's COMPILE does not warn about an undefined function")
      #-ecl (ok (has (string-upcase (last-output s)) "NO-SUCH-FUNCTION-XYZ") "the model sees it"))))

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

(deftest debugger-restart-frame
  (cond ((member :ecl *features*)
         (skip "ECL: Slynk's ECL backend has no restart-frame"))
        ((member :abcl *features*)
         (skip "ABCL: Slynk's ABCL backend has no restart-frame"))
        ((and (member :ccl *features*) (search "ARM" (string-upcase (machine-type))))
         (skip "CCL on ARM64: APPLY-IN-FRAME isn't implemented, so no restart-frame"))
        (t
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

(deftest debugger-lookups
  ;; ECL: Slynk's own debugger frames come first (5 of them; the block hides
  ;; them, the indices stay), frames show no arguments, and EVAL-IN-FRAME on
  ;; a bytecode frame dies with a segmentation violation in Slynk's ECL
  ;; backend. ABCL: INVOKE-DEBUGGER, ERROR and MAPCAR frames come first, and
  ;; Slynk's ABCL backend has no EVAL-IN-FRAME. Skipped there.
  (let* ((frame #+ecl 6 #+abcl 4 #-(or ecl abcl) 1)
         (replies (list +batch-scene+ "(backtrace 0 3)"
                        (format nil "(frame-locals ~d)" frame)
                        #-(or ecl abcl) "(eval-in-frame 1 \"(length records)\")"
                        "0")))
    (with-test-session (s replies)
      (micro:run-prompt s "go")
      (let ((outs (output-records s)))
        (ok (has (first outs) (format nil "~d ~a" frame #+ecl "#<bytecompiled-function LOAD-BATCH"
                                      #+abcl "(WORK::LOAD-BATCH (1 :BAD 3))"
                                      #-(or ecl abcl) "(LOAD-BATCH (1 :BAD 3))"))
            "the block shows the user's frames")
        (ok (has (second outs) #+ecl "0 DEBUG-IN-EMACS" #+abcl "0 (INVOKE-DEBUGGER "
                 #-(or ecl abcl) "(LOAD-BATCH (1 :BAD 3))"))
        (ok (has (third outs) "RECORDS = (1 :BAD 3)"))
        #+(or ecl abcl) (skip "eval-in-frame: crashes in Slynk's ECL backend, missing in its ABCL backend")
        #-(or ecl abcl) (ok (has (fourth outs) "=> 3"))))))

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
