(in-package #:cl-stack-micro/tests)

(deftest frontend-option
  (ok (null (getf (micro::parse-cli nil) :ui)))
  (ok (equal "tui" (getf (micro::parse-cli '("--ui" "tui")) :ui))))

(defun wait-for-screen (run name)
  ;; The virtual clock cannot advance a real session worker.
  (loop repeat 200
        when (stack-ui:ui-find :run run :name name) return t
        do (stack-ui:ui-run-wait run 0.05)
           (stack-ui:ui-run-step run)))

(deftest ui-session
  (with-test-session (s '("(list (read-line) 7)" "") :model model)
    (let ((run (stack-ui-headless:make-headless-ui
                (micro:make-ui-program s) :agent-access :act)))
      (unwind-protect
           (flet ((send (text)
                    (stack-ui:ui-act '("micro" "workspace" "line") :change :value text :run run)
                    (stack-ui:ui-act '("micro" "workspace" "send") :click :run run)))
             (send "  ")
             (ok (null (micro:scripted-model-calls model)))
             (send "Ask for a name")
             (ok (wait-for-screen run "Answer"))
             (send " Ada ")
             (ok (wait-for-screen run "Ready"))
             (let ((tree (stack-ui:ui-tree-text (stack-ui:ui-tree :run run))))
               (ok (< (search "Ask for a name" tree) (search "(list (read-line)" tree)
                      (search "=> " tree) (search "textbox" tree)))
               (ok (search " Ada " tree))
               (ng (search "· step" tree))
               (ng (search "Turn 1" tree)))
             (ok (= 2 (length (micro:scripted-model-calls model))))
             (stack-ui:ui-act '("micro" "workspace" "quit") :click :run run)
             (ng (stack-ui:ui-run-live-p run)))
        (when (stack-ui:ui-run-live-p run) (stack-ui:ui-stop run))))))

(deftest ui-terminal-enter
  (with-test-session (s '() :model model)
    (let* ((backend (ui-backend-tui:make-ui-tui-backend :cols 80 :rows 24 :clock :virtual))
           (run (stack-ui:make-ui-run (micro:make-ui-program s) backend :agent-access :act)))
      (unwind-protect
           (progn
             (stack-ui:ui-run-start run)
             (stack-ui:ui-run-step run)
             (loop for ch across "!(* 6 7)"
                   do (ui-backend-tui:ui-tui-input
                       run (tui-protocol:make-key-message :key :unidentified :text (string ch)))
                      (stack-ui:ui-run-step run))
             (ui-backend-tui:ui-tui-input run (tui-protocol:make-key-message :key :enter))
             (stack-ui:ui-run-step run)
             (ok (wait-for-screen run "Ready"))
             (ok (some (lambda (row) (search "=> 42" row)) (ui-backend-tui:ui-tui-screen run)))
             (ok (null (micro:scripted-model-calls model))))
        (stack-ui:ui-stop run)))))
