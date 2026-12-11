(in-package #:cl-stack-micro)

;;; Sessions and the front end: an interactive terminal, or -p for one
;;; headless prompt.

(defun make-session (&key model directory (cwd (uiop:getcwd)) command
                          (system-prompt +system-prompt+) save-p
                          output-hook display-hook input-hook)
  "A session that has not started its image yet (START-SESSION)."
  (let ((dir (uiop:ensure-directory-pathname (or directory (new-session-directory)))))
    (ensure-directories-exist dir)
    (make-instance 'session :directory dir :cwd cwd :command command
                            :model model :system-prompt system-prompt :save-p save-p
                            :output-hook output-hook :display-hook display-hook
                            :input-hook input-hook)))

(defun start-session (session &key resume)
  "Start SESSION's image: a fresh one, or with RESUME the core saved in the
session directory."
  (if resume
      (resume-session session)
      (start-image session))
  session)

(defun close-session (session)
  (stop-image session))

(defmacro with-session ((var &rest args &key resume &allow-other-keys) &body body)
  "Bind VAR to a started session (MAKE-SESSION ARGS) and close it after BODY."
  (let ((make-args (alexandria:remove-from-plist args :resume)))
    `(let ((,var (make-session ,@make-args)))
       (unwind-protect
            (progn (start-session ,var :resume ,resume)
                   ,@body)
         (close-session ,var)))))

;;; Terminal display

(defun colour-p (stream)
  (and (not (uiop:getenv "NO_COLOR"))
       (not (equal (uiop:getenv "TERM") "dumb"))
       #+sbcl (ignore-errors
               (let ((fd (sb-sys:fd-stream-fd (sb-impl::stream-output-stream stream))))
                 (= 1 (sb-unix:unix-isatty fd))))
       #-sbcl nil))

(defun write-code (code stream colour)
  "CODE with comment lines dimmed when COLOUR."
  (dolist (line (split-lines code))
    (if (and colour (let ((l (string-left-trim " " line)))
                      (and (plusp (length l)) (char= (char l 0) #\;))))
        (format stream "~c[2m~a~c[0m~%" #\Esc line #\Esc)
        (write-line line stream)))
  (finish-output stream))

(defun terminal-hooks (out err &key headless)
  "→ (values output-hook display-hook input-hook). Printed output goes to OUT;
code and results go to OUT (interactive) or ERR (headless)."
  (let ((show (if headless err out))
        (colour (colour-p (if headless err out))))
    (values
     (lambda (text) (write-string text out) (finish-output out))
     (lambda (kind text)
       (fresh-line show)
       (ecase kind
         (:code (write-code text show colour))
         ((:output :note :input) (write-line text show)))
       (finish-output show))
     (lambda (prompt)
       (fresh-line out)
       (write-string (if (blank-string-p prompt) "? " prompt) out)
       (finish-output out)
       (read-line *standard-input* nil nil)))))

;;; Runs

(defun run-headless (prompt &key model directory resume save-p)
  "Run PROMPT to the empty reply. Printed output goes to standard output;
code, values and meters to standard error. → :DONE or :MAX-STEPS."
  (multiple-value-bind (output display input)
      (terminal-hooks *standard-output* *error-output* :headless t)
    (with-session (s :model (or model (model-from-env)) :directory directory :resume resume
                     :save-p save-p :output-hook output :display-hook display :input-hook input)
      (run-prompt s prompt))))

(defun run-interactive (&key model directory resume save-p)
  "The terminal session: a line is a prompt, !code goes to the image, end of
input quits."
  (multiple-value-bind (output display input)
      (terminal-hooks *standard-output* *error-output*)
    (with-session (s :model (or model (model-from-env)) :directory directory :resume resume
                     :save-p save-p :output-hook output :display-hook display :input-hook input)
      (format t "~&cl-stack-micro ~a · ~a · session ~a~%; a line is a prompt, !code goes to the image, Ctrl-D quits~%"
              (asdf:component-version (asdf:find-system "cl-stack-micro"))
              (model-id (session-model s))
              (uiop:native-namestring (session-directory s)))
      (loop
        (fresh-line)
        (write-string "> ")
        (finish-output)
        (let ((line (handler-case (read-line *standard-input* nil nil)
                      #+sbcl (sb-sys:interactive-interrupt () ""))))
          (unless line (terpri) (return))
          (let ((line (trim-blank line)))
            (unless (string= line "")
              (handler-case
                  (handler-bind (#+sbcl
                                 (sb-sys:interactive-interrupt
                                   (lambda (c)
                                     (declare (ignore c))
                                     (unless (session-evaluating s)
                                       (throw 'interrupted nil)))))
                    (catch 'interrupted
                      (if (char= (char line 0) #\!)
                          (run-user-code s (subseq line 1))
                          (run-prompt s line))))
                (micro-error (e) (format *error-output* "~&; ~a~%" e))
                (llm:llm-error (e) (format *error-output* "~&; model error: ~a~%" e))
                (repl:repl-error (e) (format *error-output* "~&; image error: ~a~%" e))))))))))

(defun make-cli-command (backend)
  (flet ((opt (name help &rest keys)
           (apply #'stack-cli:make-option :backend backend :name name :long name :help help
                                          :key (intern (string-upcase name) :keyword) keys)))
    (stack-cli:make-command
     :backend backend
     :name "micro"
     :description "Micro agent harness on a live Lisp image."
     :options (list (opt "print" "Run this prompt headless and exit" :short #\p)
                    (opt "cwd" "Working directory of the image (default: the current one)")
                    (opt "resume" "Resume the session in this directory from its saved core")
                    (opt "session-dir" "Directory for the session log (and core)")
                    (opt "save" "Save the image after each turn that ends idle" :kind :flag)))))

(defun parse-cli (argv)
  "→ plist (:print :cwd :resume :session-dir :save :help :usage)."
  (let* ((backend (cli-backend-clingon:make-clingon-backend))
         (command (make-cli-command backend)))
    (multiple-value-bind (options free) (stack-cli:parse command argv :backend backend)
      (declare (ignore free))
      (flet ((get-opt (k) (stack-cli:get-option options k)))
        (list :print (get-opt :print) :cwd (get-opt :cwd) :resume (get-opt :resume)
              :session-dir (get-opt :session-dir) :save (get-opt :save)
              :help (get-opt :help)
              :usage (with-output-to-string (s)
                       (stack-cli:format-usage command :stream s :backend backend)))))))

(defun main (&optional (argv (uiop:command-line-arguments)))
  "Entry point: micro [-p PROMPT] [--cwd DIR] [--resume DIR] [--session-dir DIR] [--save]."
  (let ((code 0))
    (handler-case
        (let ((args (parse-cli argv)))
          (cond ((getf args :help) (write-string (getf args :usage)))
                (t (when (getf args :cwd)
                     (let ((dir (uiop:ensure-directory-pathname (getf args :cwd))))
                       (unless (uiop:directory-exists-p dir)
                         (error 'micro-error :message (format nil "no directory ~a" (getf args :cwd))))
                       (uiop:chdir dir)
                       (setf *default-pathname-defaults* dir)))
                   (let ((dir (or (getf args :resume) (getf args :session-dir))))
                     (if (getf args :print)
                         (unless (eq :done (run-headless (getf args :print)
                                                         :directory dir
                                                         :resume (and (getf args :resume) t)
                                                         :save-p (getf args :save)))
                           (setf code 2))
                         (run-interactive :directory dir
                                          :resume (and (getf args :resume) t)
                                          :save-p (getf args :save)))))))
      (stack-cli:cli-error (e) (format *error-output* "~&micro: ~a~%" e) (setf code 64))
      (micro-error (e) (format *error-output* "~&micro: ~a~%" e) (setf code 1))
      (llm:llm-error (e) (format *error-output* "~&micro: model error: ~a~%" e) (setf code 1)))
    (finish-output *standard-output*)
    (finish-output *error-output*)
    (uiop:quit code)))
