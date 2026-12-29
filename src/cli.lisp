(in-package #:cl-stack-micro)

;;; Sessions and the front end: an interactive terminal, or -p for one
;;; headless prompt.

(defgeneric language-session (language &key host-imports)
  (:documentation "Returns (values class system-prompt initargs) for a session in
LANGUAGE. An unknown language signals MICRO-ERROR.")
  (:method ((language (eql :lisp)) &key host-imports)
    (when host-imports
      (error 'micro-error :message "host imports need a WAT session (:language :wat)"))
    (values 'session +system-prompt+ '()))
  (:method (language &key host-imports)
    (declare (ignore host-imports))
    (error 'micro-error :message (format nil "unknown language ~s: :lisp or :wat" language))))

(defun make-session (&key model directory (cwd (uiop:getcwd)) command (language :lisp) host-imports
                       system-prompt save-p
                       output-hook display-hook input-hook (display-cap *display-cap*))
  "A session that has not started its image yet (START-SESSION). LANGUAGE:
:LISP (the default) or :WAT, anything else signals MICRO-ERROR. HOST-IMPORTS
(WAT mode): an alist (name . host-function) imported from module \"host\".
SYSTEM-PROMPT defaults to the language's starting prompt. DISPLAY-CAP:
characters of one form's printed output the output hook gets (NIL: all)."
  (multiple-value-bind (class prompt initargs) (language-session language :host-imports host-imports)
    (let ((dir (uiop:ensure-directory-pathname (or directory (new-session-directory)))))
      (ensure-directories-exist dir)
      (apply #'make-instance class :directory dir :cwd cwd :command command
                                   :model model :system-prompt (or system-prompt prompt) :save-p save-p
                                   :output-hook output-hook :display-hook display-hook
                                   :input-hook input-hook :display-cap display-cap
             initargs))))

(defun start-session (session &key resume replay)
  "Start SESSION's image: a fresh one, or with RESUME the core saved in the
session directory. REPLAY (:FULL, T for :FULL, or :DEFINITIONS) then rebuilds
the fresh image from the session log (REPLAY-SESSION); it does not go with
RESUME."
  (let ((mode (case replay
                ((nil) nil)
                ((t :full) :full)
                (:definitions :definitions)
                (t (error 'replay-error :message (format nil "unknown replay mode ~s" replay))))))
    (when (and resume mode)
      (error 'replay-error :message "a replay starts a fresh image: it does not go with resume"))
    (if resume
        (resume-session session)
        (start-image session))
    (when mode
      (replay-session session :mode mode)))
  session)

(defun close-session (session)
  (unwind-protect (stop-image session)
    (close-model (session-model session))))

(defmacro with-session ((var &rest args &key resume replay &allow-other-keys) &body body)
  "Bind VAR to a started session (MAKE-SESSION ARGS) and close it after BODY.
RESUME and REPLAY go to START-SESSION."
  (let ((make-args (alexandria:remove-from-plist args :resume :replay)))
    `(let ((,var (make-session ,@make-args)))
       (unwind-protect
            (progn (start-session ,var :resume ,resume :replay ,replay)
              ,@body)
         (close-session ,var)))))

;;; Terminal display

(defun terminal-hooks (out err &key headless)
  "→ (values output-hook display-hook input-hook colour). Interactive: all on
OUT, printed output with the │ gutter. Headless: printed output plain on OUT
(the result), the rest on ERR."
  (let* ((show (if headless err out))
         (colour (colour-wanted-p show)))
    (values
     (if headless
         (lambda (text) (write-string text out) (finish-output out))
         (printed-writer out colour))
     (display-writer show colour)
     (lambda (prompt)
       (fresh-line out)
       (write-string (paint :question (if (blank-string-p prompt) "? " prompt) colour) out)
       (finish-output out)
       (read-line *standard-input* nil nil))
     colour)))

;;; Runs

(defun run-headless (prompt &key model directory resume replay save-p (language :lisp))
  "Run PROMPT to the empty reply. Printed output goes to standard output;
code, values and meters to standard error. → :DONE, :DEBUGGER or :MAX-STEPS."
  (multiple-value-bind (output display input)
      (terminal-hooks *standard-output* *error-output* :headless t)
    (with-session (s :model (or model (model-from-env)) :directory directory :resume resume :replay replay
                     :language language
                     :save-p save-p :output-hook output :display-hook display :input-hook input
                     ;; stdout is the result: printed output goes there whole
                     :display-cap nil)
      (funcall display :rule "turn 1")
      (funcall display :input prompt)
      (run-prompt s prompt))))

(defun run-line (s line code-p)
  "Execute one trimmed interactive line, reporting recoverable errors through S."
  (let ((display (session-display-hook s)))
    (handler-case
        (handler-bind ((interactive-interrupt
                         (lambda (c)
                           (declare (ignore c))
                           (unless (session-evaluating s)
                             (throw 'interrupted nil)))))
          (catch 'interrupted
            (if code-p
                (run-user-code s (subseq line 1))
                (run-prompt s line))))
      (micro-error (e) (funcall display :note (format nil "; ~a" e)))
      (llm:llm-error (e) (funcall display :note (format nil "; model error: ~a" e)))
      (repl:repl-error (e) (funcall display :note (format nil "; image error: ~a" e))))))

(defun run-interactive (&key model directory resume replay save-p (language :lisp))
  "The terminal session: a line is a prompt, !code goes to the image, end of
input quits. Each line gets a rule (── turn n ── or ── you, code ──) and is
shown again under it; on a terminal the typed line is replaced."
  (multiple-value-bind (output display input colour)
      (terminal-hooks *standard-output* *error-output*)
    (with-session (s :model (or model (model-from-env)) :directory directory :resume resume :replay replay
                     :language language
                     :save-p save-p :output-hook output :display-hook display :input-hook input)
      (format t "~&cl-stack-micro ~a · ~a · session ~a~%~a~%"
              (asdf:component-version (asdf:find-system "cl-stack-micro"))
              (model-id (session-model s))
              (uiop:native-namestring (session-directory s))
              (paint :note "; a line is a prompt, !code goes to the image, Ctrl-D quits" colour))
      (let ((turn 0)
            (tty (terminal-stream-p *standard-output*)))
        (loop
          (fresh-line)
          (write-string (paint :prompt "> " colour))
          (finish-output)
          (let ((line (handler-case (read-line *standard-input* nil nil)
                        (interactive-interrupt () ""))))
            (unless line (terpri) (return))
            (let* ((line (trim-blank line))
                   (code-p (and (plusp (length line)) (char= (char line 0) #\!))))
              (unless (string= line "")
                (when tty (format t "~c[1A~c[2K~c" #\Esc #\Esc #\Return))
                (funcall display :rule (if code-p "you, code" (format nil "turn ~d" (incf turn))))
                (funcall display :input line)
                (run-line s line code-p)))))))))

(defun make-cli-command (backend)
  (flet ((opt (name help &rest keys)
           (apply #'stack-cli:make-option :backend backend :name name :long name :help help
                                          :key (intern (string-upcase name) :keyword) keys)))
    (stack-cli:make-command
     :backend backend
     :name "micro"
     :description "Micro agent harness on a live Lisp image."
     :options (list (opt "print" "Run this prompt headless and exit" :short #\p)
                    (opt "ui" "Interactive frontend (tui, web, iup)")
                    (opt "cwd" "Working directory of the image (default: the current one)")
                    (opt "resume" "Resume the session in this directory from its saved core")
                    (opt "session-dir" "Directory for the session log (and core)")
                    (opt "save" "Save the image after each turn that ends idle" :kind :flag)
                    (opt "replay" "Rebuild the session in this directory from its log, then go on")
                    (opt "definitions" "With --replay: replay only the definitions" :kind :flag)
                    (opt "wat" "WAT mode: replies are WebAssembly text, run in a live wasm session" :kind :flag)))))

(defun parse-cli (argv)
  "→ plist (:print :ui :cwd :resume :replay :definitions :session-dir :save :help :usage)."
  (let* ((backend (cli-backend-clingon:make-clingon-backend))
         (command (make-cli-command backend)))
    (multiple-value-bind (options free) (stack-cli:parse command argv :backend backend)
      (declare (ignore free))
      (flet ((get-opt (k) (stack-cli:get-option options k)))
        (list :print (get-opt :print) :ui (get-opt :ui) :cwd (get-opt :cwd) :resume (get-opt :resume)
              :replay (get-opt :replay) :definitions (get-opt :definitions)
              :session-dir (get-opt :session-dir) :save (get-opt :save)
              :wat (get-opt :wat)
              :help (get-opt :help)
              :usage (with-output-to-string (s)
                       (stack-cli:format-usage command :stream s :backend backend)))))))

(defun main (&optional (argv (uiop:command-line-arguments)))
  "Entry point: micro [-p PROMPT | --ui FRONTEND] [--cwd DIR] [--resume DIR | --replay DIR [--definitions]]
[--session-dir DIR] [--save]."
  (let ((code 0))
    (handler-case
        (let ((args (parse-cli argv)))
          (cond ((getf args :help) (write-string (getf args :usage)))
                (t (when (and (getf args :print) (getf args :ui))
                     (error 'micro-error :message "--ui and --print do not go together"))
                   (when (and (getf args :definitions) (not (getf args :replay)))
                     (error 'replay-error :message "--definitions goes with --replay DIR"))
                   (when (and (getf args :replay) (getf args :resume))
                     (error 'replay-error :message "--replay and --resume do not go together"))
                   (when (getf args :cwd)
                     (let ((dir (uiop:ensure-directory-pathname (getf args :cwd))))
                       (unless (uiop:directory-exists-p dir)
                         (error 'micro-error :message (format nil "no directory ~a" (getf args :cwd))))
                       (uiop:chdir dir)
                       (setf *default-pathname-defaults* dir)))
                   (let ((dir (or (getf args :replay) (getf args :resume) (getf args :session-dir)))
                         (replay (and (getf args :replay)
                                      (if (getf args :definitions) :definitions :full))))
                     (let ((options (list :directory dir :resume (and (getf args :resume) t)
                                          :replay replay :save-p (getf args :save)
                                          :language (if (getf args :wat) :wat :lisp))))
                       (cond ((getf args :print)
                              (unless (eq :done (apply #'run-headless (getf args :print) options))
                                (setf code 2)))
                             ((getf args :ui)
                              (asdf:load-system "cl-stack-micro/ui")
                              (apply #'uiop:symbol-call :micro :run-ui
                                                        :backend (getf args :ui) options))
                             (t (apply #'run-interactive options))))))))
      (stack-cli:cli-error (e) (format *error-output* "~&micro: ~a~%" e) (setf code 64))
      (micro-error (e) (format *error-output* "~&micro: ~a~%" e) (setf code 1))
      (llm:llm-error (e) (format *error-output* "~&micro: model error: ~a~%" e) (setf code 1)))
    (finish-output *standard-output*)
    (finish-output *error-output*)
    (uiop:quit code)))
