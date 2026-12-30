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
  (draft "") blocks meter busy question closing)

(defun prompt-focus ()
  (stack-ui:focus '("micro" "workspace" "line")))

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
           (let ((*response-hook* (session-display-hook session)))
             (run-line session line code-p)))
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
                (run stack-ui:*ui*))
           (setf (screen-busy screen) t (screen-draft screen) "")
           (push (cons :input line) (screen-blocks screen))
           (stack-ui:task (lambda () (ui-turn session run line code-p))
                          :error-message :failed)))))

(defun add-to-transcript (screen kind text)
  ;; The complete, normalized reply supersedes the streaming preview.
  (when (and (eq kind :code) (eq (caar (screen-blocks screen)) :partial))
    (pop (screen-blocks screen)))
  (when (and (eq kind :code) (uiop:string-prefix-p +think-tag+ text))
    ;; Replace the provisional summary at the same UI key. Leave the full
    ;; tagged record in history so a follow-up sees the Lisp comments.
    (when (eq (caar (screen-blocks screen)) :summary)
      (pop (screen-blocks screen)))
    (let ((body (nth-value 1 (split-think-tags text))))
      (when (uiop:string-suffix-p text body)
        (let ((comments (loop for line in (text-lines (subseq text 0 (- (length text) (length body))))
                              unless (or (think-tag-id line) (blank-string-p line)) collect line)))
          (when comments
            (push (cons :summary (join-lines comments)) (screen-blocks screen)))
          (setf text body)))))
  ;; The final line of an evaluation is the meter. Keep it in the footer.
  (when (eq kind :output)
    (let ((start (1+ (or (position #\Newline text :from-end t) -1))))
      (when (uiop:string-prefix-p "meter: " (subseq text start))
        (setf (screen-meter screen) (subseq text (+ start 7))
              text (subseq text 0 (max 0 (1- start)))))))
  (unless (zerop (length text))
    (let ((last (first (screen-blocks screen))))
      (when (and (member kind '(:print :partial :summary)) (eq (car last) kind))
        (setf text (concatenate 'string (cdr last) text))
        (pop (screen-blocks screen)))
      (push (cons kind text) (screen-blocks screen)))))

(defun summary-comments (text &optional (width 68))
  "Lay out raw streaming deltas and completed comment blocks identically."
  (let (lines)
    (dolist (line (text-lines (string-right-trim '(#\Newline #\Return) text)))
      (let ((rest (cond ((uiop:string-prefix-p ";; " line) (subseq line 3))
                        ((equal line ";;") "")
                        (t line))))
        (loop while (> (length rest) width)
              do (let* ((space (position #\Space rest :end (1+ width) :from-end t))
                        (split (if (and space (plusp space)) space width)))
                   (push (subseq rest 0 split) lines)
                   (setf rest (string-left-trim " " (subseq rest split)))))
        (push rest lines)))
    (join-lines (loop for line in (nreverse lines)
                      collect (if (zerop (length line)) ";;" (concatenate 'string ";; " line))))))

(defun message-node (entry key)
  (let ((text (cdr entry)))
    (case (car entry)
      (:input (stack-ui:stack
               (list (stack-ui:badge "You" :status :info :key "author")
                     (stack-ui:text text :key "message"))
               :key key :direction :horizontal :gap :s))
      (:summary (stack-ui:details "Thinking summary"
                                  (list (stack-ui:code-block (summary-comments text) :key "summary"))
                                  :initial-open nil :key key))
      ((:code :partial) (stack-ui:stack
                         (list (stack-ui:heading "Micro" :level 3 :key "author")
                               (stack-ui:code-block text :key "source"))
                         :key key :gap :s))
      (:note (stack-ui:text (format nil "⚠ ~a" text) :key key))
      (:print (stack-ui:text text :key key))
      (:output (if (find #\Newline text)
                   (stack-ui:code-block text :key key)
                   (stack-ui:text text :key key))))))

(defun conversation-nodes (screen)
  ;; Keep recent exchanges in view as the session grows. The disclosure
  ;; belongs to the view, so opening it on one display leaves others alone.
  (if (screen-blocks screen)
      (loop with recent and older and prompts = 0
            for entry in (screen-blocks screen)
            for index downfrom (length (screen-blocks screen))
            for node = (message-node entry (princ-to-string index))
            do (if (< prompts 2) (push node recent) (push node older))
               (when (eq (car entry) :input) (incf prompts))
            finally (return (if older
                                (cons (stack-ui:details "Earlier messages" older
                                                        :initial-open nil :key "older")
                                      recent)
                                recent)))
      (list (stack-ui:heading "What would you like to work on?" :key "welcome")
            (stack-ui:text "Ask a question, or start with ! to run code in this session."
                           :key "hint"))))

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
       ((:code :print :output :note :partial :summary)
        (add-to-transcript screen kind value) nil)
       ((:finished :failed)
        (setf (screen-busy screen) nil)
        (when (eq (caar (screen-blocks screen)) :partial)
          (pop (screen-blocks screen)))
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
         (status (cond ((screen-closing screen) "Closing")
                       (question "Waiting for input")
                       ((screen-busy screen) "Working…")
                       (t "Ready")))
         (folder (car (last (pathname-directory (session-cwd session))))))
    (stack-ui:window
     (list
      (ui-layout:constrained
       (list
        (stack-ui:scroll (list (stack-ui:stack (conversation-nodes screen) :key "thread" :gap :m)) :key "history"
                                                                                                   :a11y '(:label "Conversation"))
        (stack-ui:separator :key "divider")
        (stack-ui:text-input "line" :key "line"
                                    :label (when question
                                             (let ((prompt (question-prompt question)))
                                               (if (blank-string-p prompt) "Input" prompt)))
                                    :a11y '(:label "Message")
                                    :placeholder (if question "Your answer" "Message Micro or run !code")
                                    :value (screen-draft screen) :enabled enabled
                                    :on-change :edit :on-submit :submit)
        (stack-ui:button (if question "Answer" "Send") :key "send"
                                                       :enabled enabled :on-click :send)
        (stack-ui:stack
         (list (stack-ui:badge status :status (if enabled :ok :info) :key "status")
               (stack-ui:text (format nil "~a  ·  ~a~@[  ·  ~a~]"
                                      (model-id (session-model session))
                                      (session-language session) (screen-meter screen))
                              :key "model"))
         :direction :horizontal :gap :s :key "footer")
        (stack-ui:button "Quit" :key "quit" :on-click :quit))
       :key "workspace"
       :constraints '((= (top "history") 0) (= (left "history") 0)
                      (= (right "history") (width :self))
                      (= (bottom "history") (- (top "divider") 8))
                      (= (left "divider") 0) (= (right "divider") (width :self))
                      (= (bottom "divider") (- (top "line") 8))
                      (= (left "line") 0) (= (right "line") (- (left "send") 8))
                      (= (bottom "line") (- (top "quit") 8))
                      (= (bottom "send") (bottom "line"))
                      (= (right "send") (width :self))
                      (= (left "footer") 0) (= (right "footer") (- (left "quit") 8))
                      (= (center-y "footer") (center-y "quit"))
                      (= (right "quit") (width :self)) (= (bottom "quit") (height :self)))))
     :key "micro" :on-close :quit :width 900 :height 640
     :title (if (stringp folder) (format nil "Micro   /   ~a" folder) "Micro"))))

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
