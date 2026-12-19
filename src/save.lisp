(in-package #:cl-stack-micro)

;;; Save and resume: the session is the image, so a saved core is the whole
;;; session (history, prompt, definitions).

(defun save-form (core)
  "Code for the image: hand the save to another thread and return at once.
The pause lets this request's reply out before the threads end. SBCL: the
main thread stops the servers, ends every other thread and calls
SAVE-LISP-AND-DIE (it saves only with one thread). CCL: SAVE-APPLICATION,
which runs the save in the initial thread and ends the others itself."
  (format nil "#+sbcl
(cl:let ((main (cl:find \"main thread\" (sb-thread:list-all-threads)
                         :key (cl:function sb-thread:thread-name) :test (cl:function cl:equal))))
  (sb-thread:interrupt-thread main
    (cl:lambda ()
      (cl:sleep 0.3)
      (cl:ignore-errors (cl:dolist (s slynk::*servers*) (slynk:stop-server (cl:second s))))
      (cl:dolist (th (sb-thread:list-all-threads))
        (cl:unless (cl:eq th sb-thread:*current-thread*)
          (cl:ignore-errors (sb-thread:terminate-thread th))))
      (cl:dolist (th (sb-thread:list-all-threads))
        (cl:unless (cl:eq th sb-thread:*current-thread*)
          (cl:ignore-errors (sb-thread:join-thread th :default cl:nil :timeout 3))))
      (cl:setf slynk::*connections* cl:nil slynk::*servers* cl:nil)
      (sb-ext:save-lisp-and-die ~s)))
  :saving)
#+ccl
(cl:progn
  (ccl:process-run-function \"micro save\"
    (cl:lambda ()
      (cl:sleep 0.3)
      (cl:ignore-errors (cl:dolist (s slynk::*servers*) (slynk:stop-server (cl:second s))))
      (cl:setf slynk::*connections* cl:nil slynk::*servers* cl:nil)
      (ccl:save-application ~s)))
  :saving)" core core))

(defparameter +save-support-form+
  "(cl:cond ((cl:intersection '(:win32 :windows) cl:*features*) cl:nil)
         #+sbcl (cl:t (cl:list (cl:namestring sb-ext:*runtime-pathname*) \"--core\"))
         #+ccl (cl:t (cl:list (cl:namestring (ccl::kernel-path)) \"--image-name\"))
         (cl:t cl:nil))"
  "Harness form: (runtime core-option) the image restarts a saved core with,
or NIL where saving does not work (Windows, ECL, ABCL).")

(defun save-session (session &key (timeout 120))
  "Save SESSION's image as image.core in the session directory, then start
the saved core and reconnect. Only when idle: never in the debugger, and only
on SBCL and CCL, not on Windows (the main thread cannot be interrupted out of
its stdin read). SAVE-FORM hands the save to the image; the harness waits for
the process to exit."
  (when (plusp (session-debug-depth session))
    (error 'image-save-error :message "the image is in the debugger"))
  (let ((support (image-call session +save-support-form+)))
    (unless (and (consp support) (every #'stringp support))
      (error 'image-save-error
             :message (format nil "saving is not supported on ~a~@[ (~a)~]"
                              (image-call session "(cl:lisp-implementation-type)")
                              (and (image-call session "(cl:and (cl:intersection '(:win32 :windows) cl:*features*) cl:t)")
                                   "Windows"))))
    (let* ((dir (session-directory session))
           (core (merge-pathnames "image.core" dir))
           (tmp (merge-pathnames "image.core.tmp" dir))
           (conn (session-connection session))
           (process (repl:connection-process conn)))
      (when (probe-file tmp) (delete-file tmp))
      (image-call session (save-form (uiop:native-namestring tmp)))
      (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second))))
        (loop while (and process (process-protocol:process-alive-p process))
              do (when (> (get-internal-real-time) deadline)
                   (error 'image-save-error :message "the image did not exit after the save"))
                 (sleep 0.2)))
      (ignore-errors (repl:repl-disconnect conn :kill t))
      (setf (session-connection session) nil)
      (unless (probe-file tmp)
        (error 'image-save-error :message "the image exited without writing a core"))
      (rename-file tmp core)
      (with-open-file (out (merge-pathnames "runtime" dir) :direction :output :if-exists :supersede)
        (format out "~{~a~%~}" support))
      (resume-session session)
      core)))

(defgeneric save-when-idle (session)
  (:documentation "Save after a turn that ended idle. A failed save is a note, not an error.")
  (:method ((session session))
    (when (zerop (session-debug-depth session))
      (handler-case (save-session session)
        (micro-error (e)
          (log-comment session (format nil "; save failed: ~a" e))
          (show session :note (format nil "; save failed: ~a" e))
          (unless (session-connection session)
            (start-image session)))))))

(defgeneric resume-session (session)
  (:documentation "Start the core saved in SESSION's directory and reconnect. The core keeps
WORK, *history*, *system*, *thinking* and every definition, so there is no
bootstrap. The runtime file holds the runtime and its core option (--core
when it has one line: SBCL)."))

(defmethod resume-session ((session session))
  (let* ((dir (session-directory session))
         (core (merge-pathnames "image.core" dir))
         (runtime-file (merge-pathnames "runtime" dir)))
    (unless (and (probe-file core) (probe-file runtime-file))
      (error 'image-start-error :message (format nil "no saved core in ~a" (uiop:native-namestring dir))))
    (destructuring-bind (runtime &optional (option "--core") &rest more)
        (remove "" (mapcar (lambda (l) (string-trim '(#\Space #\Return) l))
                           (uiop:split-string (uiop:read-file-string runtime-file) :separator '(#\Newline)))
                :test #'equal)
      (declare (ignore more))
      (connect-image session (spawn-image session :command (list runtime option (uiop:native-namestring core))))
      (setf (session-last-system session) (session-system-prompt session)
            (session-last-history session) '()
            (session-last-thinking session) '()
            (session-last-timeout session) +default-timeout+
            (session-last-value-cap session) +default-value-cap+
            (session-last-output-cap session) +default-output-cap+)
      (read-state session)
      session)))
