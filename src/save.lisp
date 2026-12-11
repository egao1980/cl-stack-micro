(in-package #:cl-stack-micro)

;;; Save and resume: the session is the image, so a saved core is the whole
;;; session (history, prompt, definitions).

(defun save-form (core)
  "Code for the image: hand the save to the main thread and return at once.
The pause lets this request's reply out before the threads end."
  (format nil "(cl:let ((main (cl:find \"main thread\" (sb-thread:list-all-threads)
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
  :saving)" core))

(defun save-session (session &key (timeout 120))
  "Save SESSION's image as image.core in the session directory, then start
the saved core and reconnect. Only when idle: never in the debugger, and not
on Windows (the main thread cannot be interrupted out of its stdin read).
SBCL saves only with one thread, and Slynk has several, so the image's main
thread stops the servers, ends every other thread and calls
SAVE-LISP-AND-DIE; the harness waits for the process to exit."
  (when (plusp (session-debug-depth session))
    (error 'image-save-error :message "the image is in the debugger"))
  (when (image-call session "(cl:and (cl:member :win32 cl:*features*) cl:t)")
    (error 'image-save-error :message "saving is not supported on Windows yet"))
  (let* ((dir (session-directory session))
         (core (merge-pathnames "image.core" dir))
         (tmp (merge-pathnames "image.core.tmp" dir))
         (runtime (image-call session "(cl:namestring sb-ext:*runtime-pathname*)"))
         (conn (session-connection session))
         (process (repl:connection-process conn)))
    (unless (stringp runtime)
      (error 'image-save-error :message "could not read the image's runtime path"))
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
      (write-line runtime out))
    (resume-session session)
    core))

(defun save-when-idle (session)
  "Save after a turn that ended idle. A failed save is a note, not an error."
  (when (zerop (session-debug-depth session))
    (handler-case (save-session session)
      (micro-error (e)
        (log-comment session (format nil "; save failed: ~a" e))
        (show session :note (format nil "; save failed: ~a" e))
        (unless (session-connection session)
          (start-image session))))))

(defun resume-session (session)
  "Start the core saved in SESSION's directory and reconnect. The core keeps
WORK, *history*, *system*, *thinking* and every definition, so there is no
bootstrap."
  (let* ((dir (session-directory session))
         (core (merge-pathnames "image.core" dir))
         (runtime-file (merge-pathnames "runtime" dir)))
    (unless (and (probe-file core) (probe-file runtime-file))
      (error 'image-start-error :message (format nil "no saved core in ~a" (uiop:native-namestring dir))))
    (let ((runtime (string-trim '(#\Space #\Newline #\Return) (uiop:read-file-string runtime-file))))
      (connect-image session (spawn-image session :command (list runtime "--core" (uiop:native-namestring core))))
      (setf (session-last-system session) (session-system-prompt session)
            (session-last-history session) '()
            (session-last-thinking session) '()
            (session-last-timeout session) +default-timeout+)
      (read-state session)
      session)))
