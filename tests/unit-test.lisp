(in-package #:cl-stack-micro/tests)

;;; Parts that need no image.

(deftest strip-fence
  (ok (equal (micro:strip-fence (format nil "```lisp~%(+ 1 2)~%```")) "(+ 1 2)"))
  (ok (equal (micro:strip-fence (format nil "```~%(a)~%(b)~%```")) (format nil "(a)~%(b)")))
  (ok (equal (micro:strip-fence "(+ 1 2)") "(+ 1 2)"))
  (testing "two blocks are left alone"
    (let ((s (format nil "```~%(a)~%```~%```~%(b)~%```")))
      (ok (equal (micro:strip-fence s) s)))))

(deftest reply-code-thinking
  (ok (equal (micro:reply-code "(+ 1 2)" (format nil "add~%~%them"))
             (format nil ";; add~%;;~%;; them~%(+ 1 2)")))
  (ok (equal (micro:reply-code "" "only thinking") ";; only thinking"))
  (ok (equal (micro:reply-code "(x)" nil) "(x)")))

(deftest split-forms
  (multiple-value-bind (forms problems) (micro:split-forms "; note
(defun f () 1) (f)
#+(or) (never)")
    (ok (null problems))
    (ok (equal (mapcar #'micro::form-text forms) '("(defun f () 1)" "(f)"))))
  (multiple-value-bind (forms problems) (micro:split-forms ";; only comments")
    (ok (null forms))
    (ok (null problems)))
  (multiple-value-bind (forms problems) (micro:split-forms "(defun f (x) (+ x 1)")
    (declare (ignore forms))
    (ok problems)))

(deftest debugger-commands
  (flet ((cmd (text)
           (multiple-value-list (micro::debugger-command (first (micro:split-forms text))))))
    (ok (equal (cmd "2") '(:restart (2))))
    (ok (equal (cmd "(backtrace 0 5)") '(:backtrace (0 5))))
    (ok (equal (cmd "(frame-locals 1)") '(:frame-locals (1))))
    (ok (equal (cmd "(eval-in-frame 1 \"x\")") '(:eval-in-frame (1 "x"))))
    (ok (equal (cmd "(restart-frame 3)") '(:restart-frame (3))))
    (ok (equal (cmd "(return-from-frame 1 \"42\")") '(:return-from-frame (1 "42"))))
    (ok (equal (cmd "(foo:restart-frame 3)") '(nil)))
    (ok (equal (cmd "(+ 1 2)") '(nil)))))

(deftest lookup-commands
  (flet ((cmd (text)
           (multiple-value-list (micro::lookup-command (first (micro:split-forms text))))))
    (ok (equal (cmd "(arglist 'foo)") '(:arglist ("FOO"))))
    (ok (equal (cmd "(arglist \"foo\")") '(:arglist ("foo"))))
    (ok (equal (cmd "(arglist 'cl:mapcar)") '(:arglist ("CL::MAPCAR"))))
    (ok (equal (cmd "(find-definitions 'foo)") '(:find-definitions ("FOO"))))
    (ok (equal (cmd "(xref :calls 'foo)") '(:xref (:calls "FOO"))))
    (ok (equal (cmd "(xref :specializes \"foo\")") '(:xref (:specializes "foo"))))
    (ok (equal (cmd "(xref :who 'foo)") '(:xref ("WHO" "FOO"))) "an unknown type is answered")
    (testing "any other shape is ordinary code"
      (ok (equal (cmd "(arglist #'foo)") '(nil)))
      (ok (equal (cmd "(arglist foo)") '(nil)))
      (ok (equal (cmd "(arglist 'foo 'bar)") '(nil)))
      (ok (equal (cmd "(xref 'foo)") '(nil)))
      (ok (equal (cmd "(xref calls 'foo)") '(nil)))
      (ok (equal (cmd "(foo:arglist 'x)") '(nil)))
      (ok (equal (cmd "(describe 'x)") '(nil))))))

(deftest lookup-not-supported
  ;; a connection with no backend: every operation refuses
  (let ((conn (make-instance 'repl-protocol:repl-connection)))
    (ok (search "; arglist is not supported on" (micro::lookup-text conn :arglist '("FOO"))))
    (ok (search "; xref is not supported on" (micro::lookup-text conn :xref '(:calls "FOO"))))
    (ok (search "; xref type :WHO is not one of" (micro::lookup-text conn :xref '("WHO" "FOO"))))))

(defclass gap-connection (repl-protocol:repl-connection) ()
  (:documentation "A connection with fixed gaps and a look-up that fails in the image."))

(defmethod repl-protocol:repl-capability-gaps ((c gap-connection))
  '((:restart-frame . "this backend has no RESTART-FRAME")))

(defmethod repl-protocol:repl-find-definitions ((c gap-connection) name &key package)
  (declare (ignore name package))
  (error 'repl-protocol:repl-remote-debugger-error :reason "The function FOO is undefined."))

(deftest lookup-debugger-error
  ;; repl-protocol 0.14.0 aborts the level a look-up opens and signals (cl-stack-micro#29)
  (ok (equal (micro::lookup-text (make-instance 'gap-connection) :find-definitions '("FOO"))
             "; find-definitions failed in the image: The function FOO is undefined.")))

(deftest frame-op-gap-reason
  ;; the refusal carries the gap's reason (cl-stack-micro#28)
  (let ((conn (make-instance 'gap-connection)))
    (ok (search "restart-frame is not supported in this image: this backend has no RESTART-FRAME."
                (micro::frame-op-unsupported conn :restart-frame)))
    (ok (search "return-from-frame is not supported in this image"
                (micro::frame-op-unsupported conn :return-from-frame))
        "no gap listed: still refused")))

(deftest records-to-turns
  (let ((turns (micro:records-to-turns
                "sys"
                (list (micro:make-record :input "hi")
                      (micro:make-record :code "(a)")
                      (micro:make-record :output "=> 1")
                      (micro:make-record :input "more")))))
    (ok (equal (mapcar #'llm:llm-turn-role turns) '(:system :user :assistant :user)))
    (ok (equal (llm:turn-text (fourth turns)) (format nil "=> 1~%~%more"))))
  (testing "the list starts with a user turn"
    (let ((turns (micro:records-to-turns "sys" (list (micro:make-record :code "(a)")))))
      (ok (equal (mapcar #'llm:llm-turn-role turns) '(:system :user :assistant))))
    (ok (equal (mapcar #'llm:llm-turn-role (micro:records-to-turns "sys" '()))
               '(:system :user)))))

(deftest meter-line
  (let ((line (micro::meter-line :usage (llm:make-llm-usage :input-tokens 1000 :cache-read-tokens 9000
                                                            :output-tokens 10)
                                 :window 200000 :cost 0.04 :seconds 41 :heap (* 180 1024 1024)
                                 :depth 1)))
    (ok (equal line "meter: ctx 10k/200k · cached 90% · $0.04 · 41s · heap 180M · debugger 1"))))

(deftest cap-text
  (ok (equal (micro::cap-text "abc" 10) "abc"))
  (ok (search "7 more characters cut" (micro::cap-text "abcdefghij" 3))))

(deftest cap-middle
  (ok (equal (micro::cap-middle "abc" 10) "abc"))
  (let* ((text (format nil "~{~d~%~}" (loop for i below 1000 collect i)))
         (cut (micro::cap-middle text 300)))
    (ok (< (length cut) 400))
    (ok (eql 0 (search (format nil "0~%1~%") cut)) "the head")
    (ok (search (format nil "~%999~%") cut) "the tail")
    (ok (search "characters cut" cut))))

(deftest system-prompt-limits-and-lookups
  (ok (search "*value-cap*" micro:+system-prompt+))
  (ok (search "apropos" micro:+system-prompt+))
  (ok (search "(with-output-to-string (*standard-output*) (describe" micro:+system-prompt+))
  (ok (search "(arglist 'f), (xref :calls 'f) and (find-definitions 'f)" micro:+system-prompt+)))

(defun escape-free-p (text) (not (find (code-char 27) text)))

(deftest display-plain
  (let* ((out (make-string-output-stream))
         (display (micro::display-writer out nil))
         (printed (micro::printed-writer out nil)))
    (funcall display :rule "turn 3")
    (funcall display :input "do it")
    (funcall display :step "· step 1")
    (funcall display :code (format nil ";; thinking~%(+ 1 2) ; add"))
    (funcall printed "hello")
    (funcall printed (format nil " world~%second~%"))
    (funcall display :output (format nil "; caught STYLE-WARNING~%=> 3~%DEBUGGER 1  ERROR: x~%restarts: 0 ABORT~%meter: ctx 1k"))
    (funcall display :note "; the turn ended with the debugger open (level 1)")
    (let ((s (get-output-stream-string out)))
      (ok (escape-free-p s) "no escape codes")
      (ok (search "── turn 3 ──" s))
      (ok (search "> do it" s))
      (ok (search "· step 1" s))
      (ok (search ";; thinking" s))
      (ok (search "│ hello world" s) "gutter once per line, chunks joined")
      (ok (search "│ second" s))
      (ok (search "=> 3" s))
      (ok (search "DEBUGGER 1" s))
      (ok (search "meter: ctx 1k" s))
      (ok (search "; the turn ended" s)))))

(deftest display-colour
  (let* ((out (make-string-output-stream))
         (display (micro::display-writer out t))
         (esc (string (code-char 27))))
    (funcall display :output (format nil "=> 3~%DEBUGGER 1  ERROR: x~%meter: m"))
    (funcall (micro::printed-writer out t) (format nil "hi~%"))
    (let ((s (get-output-stream-string out)))
      (ok (search (format nil "~a[36m=> 3~a[0m" esc esc) s) "values cyan")
      (ok (search (format nil "~a[1;31mDEBUGGER 1" esc) s) "debugger bold red")
      (ok (search (format nil "~a[2mmeter: m" esc) s) "meter dim")
      (ok (search (format nil "~a[32m│ ~a[0m~a[1mhi" esc esc esc) s) "green gutter, bright text"))))
