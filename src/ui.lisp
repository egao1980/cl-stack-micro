(in-package #:cl-stack-micro)

(defclass micro-program ()
  ((session :initarg :session :reader program-session)))

(defun make-ui-program (session)
  "A STACK-UI program for a started SESSION. Give it exclusive use of SESSION
until the run ends. The caller owns the session and closes it afterwards."
  (make-instance 'micro-program :session session))

(defstruct question
  prompt answer (ready (bt:make-semaphore)))

(defstruct screen
  (draft "") (turn 0) (blocks nil) busy question closing)

(defun prompt-focus ()
  (stack-ui:focus '("micro" "line")))

(defmethod stack-ui:ui-init ((program micro-program))
  (values (make-screen) (prompt-focus)))

(defun ask-on-screen (run prompt)
  ;; The image asks on its listener thread. Only that thread waits.
  (let ((question (make-question :prompt prompt)))
    (stack-ui:ui-send (list :ask question) run)
    (loop while (stack-ui:ui-run-live-p run)
          when (bt:wait-on-semaphore (question-ready question) :timeout 0.25)
            return (question-answer question))))

(defun answer-on-screen (screen text)
  (let ((question (screen-question screen)))
    (setf (screen-question screen) nil
          (question-answer question) text)
    (bt:signal-semaphore (question-ready question))))

(defun ui-turn (session run line code-p)
  "Run one line on a worker. Forward live output to the UI thread in order."
  (let ((display (session-display-hook session))
        (output (session-output-hook session))
        (input (session-input-hook session)))
    (unwind-protect
         (progn
           (setf (session-display-hook session)
                 (lambda (kind text) (stack-ui:ui-send (list kind text) run))
                 (session-output-hook session)
                 (lambda (text) (stack-ui:ui-send (list :print text) run))
                 (session-input-hook session)
                 (lambda (prompt) (ask-on-screen run prompt)))
           (run-line session line code-p))
      (setf (session-display-hook session) display
            (session-output-hook session) output
            (session-input-hook session) input)))
  :finished)

(defun submit-line (session screen text)
  (cond ((screen-question screen)
         ;; Preserve whitespace and the empty string for READ-LINE.
         (answer-on-screen screen text)
         (setf (screen-draft screen) "")
         nil)
        ((or (screen-busy screen) (blank-string-p text)) nil)
        (t
         (let* ((line (trim-blank text))
                (code-p (char= #\! (char line 0)))
                (run stack-ui:*ui*)
                (label (if code-p "You · code" (format nil "Turn ~d" (incf (screen-turn screen))))))
           (setf (screen-busy screen) t (screen-draft screen) "")
           (push (format nil "~a   > ~a~%" label line) (screen-blocks screen))
           (stack-ui:task (lambda () (ui-turn session run line code-p))
                          :error-message :failed)))))

(defun add-to-transcript (screen kind text)
  ;; Newest step first. Within a step keep the program's line and chunk order.
  (if (eq kind :step)
      (push text (screen-blocks screen))
      (let ((block (first (screen-blocks screen))))
        (setf (screen-blocks screen)
              (cons (with-output-to-string (out)
                      (write-string block out)
                      (if (eq kind :print)
                          (write-string text out)
                          (progn (fresh-line out) (write-line text out))))
                    (rest (screen-blocks screen)))))))

(defmethod stack-ui:ui-update ((program micro-program) model message)
  (let* ((screen (copy-screen model))
         (kind (if (consp message) (first message) message))
         (value (when (consp message) (second message))))
    (values
     screen
     (case kind
       (:edit (setf (screen-draft screen) value) nil)
       ((:send :submit)
        (submit-line (program-session program) screen (or value (screen-draft screen))))
       (:ask
        (setf (screen-question screen) value)
        (if (screen-closing screen)
            (progn (answer-on-screen screen nil) nil)
            (prompt-focus)))
       ((:step :code :print :output :note)
        (add-to-transcript screen kind value) nil)
       ((:finished :failed)
        (setf (screen-busy screen) nil)
        (when (eq kind :failed)
          (add-to-transcript screen :note (format nil "; ~a" value)))
        (if (screen-closing screen) :quit (prompt-focus)))
       (:quit
        (if (screen-busy screen)
            (progn
              (setf (screen-closing screen) t)
              (when (screen-question screen) (answer-on-screen screen nil))
              nil)
            :quit))))))

(defmethod stack-ui:ui-view ((program micro-program) screen)
  (let* ((session (program-session program))
         (question (screen-question screen))
         (enabled (or (not (screen-busy screen)) (not (null question))))
         (status (cond ((screen-closing screen) "Closing after this turn")
                       (question "Waiting for input")
                       ((screen-busy screen) "Running")
                       (t "Ready"))))
    (stack-ui:window
     (list
      (stack-ui:text status :key "status")
      (stack-ui:text-input "line" :key "line"
                           :label (if question
                                      (let ((prompt (question-prompt question)))
                                        (if (blank-string-p prompt) "Input" prompt))
                                      "Prompt or !code")
                           :value (screen-draft screen) :enabled enabled
                           :on-change :edit :on-submit :submit)
      (stack-ui:stack
       (list (stack-ui:button (if question "Answer" "Send") :key "send"
                              :enabled enabled :on-click :send)
             (stack-ui:button "Quit" :key "quit" :on-click :quit))
       :direction :horizontal :key "actions")
      (stack-ui:scroll
       (loop for block in (screen-blocks screen)
             for n downfrom (length (screen-blocks screen))
             collect (stack-ui:code-block block :key (princ-to-string n)))
       :key "history" :label "Session, newest step first"))
     :key "micro" :on-close :quit :width 900 :height 640
     :title (format nil "Micro · ~a · ~a" (session-language session)
                    (model-id (session-model session))))))

(defun frontend-backend (backend)
  (cond ((typep backend 'stack-ui:ui-backend) backend)
        ((string-equal backend "tui")
         (asdf:load-system "cl-stack-micro/tui")
         (uiop:symbol-call :ui-backend-tui :make-ui-tui-backend
                           :terminal (uiop:symbol-call :tui-backend-tty :make-tty-backend)))
        ((string-equal backend "web")
         (asdf:load-system "cl-stack-micro/web")
         (uiop:symbol-call :stack-ui-webview :make-webview-backend :mode :browser))
        ((string-equal backend "iup")
         (asdf:load-system "cl-stack-micro/iup")
         (uiop:symbol-call :ui-backend-iup :make-iup-backend))
        (t (error 'micro-error :message "Use --ui tui, web or iup"))))

(defun run-ui (&key (backend :tui) model directory resume replay save-p (language :lisp))
  "Run a Micro session on :TUI, :WEB, :IUP or a supplied UI-PROTOCOL backend."
  (let ((backend (frontend-backend backend)))
    (with-session (session :model (or model (model-from-env)) :directory directory
                           :resume resume :replay replay :save-p save-p :language language)
      (stack-ui:run-ui (make-ui-program session) :backend backend
                                                 :on-main-thread (stack-ui:backend-requires-main-thread-p backend)))))
