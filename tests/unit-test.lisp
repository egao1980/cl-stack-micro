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
