(in-package #:cl-stack-micro)

;;; Save and resume: the session is the image, so a saved core is the whole
;;; session (history, prompt, definitions).

(defun save-session (session &key (timeout 120))
  "Save SESSION's image as image.core in the session directory (REPL-SAVE-IMAGE),
then start the saved core and reconnect. Only when idle, and only where the image
has :SAVE-IMAGE: SBCL and CCL, not on Windows. The file runtime there has the
command that starts the core, an argument a line."
  (let* ((dir (session-directory session))
         (core (merge-pathnames "image.core" dir))
         (conn (session-connection session))
         (command (handler-case (repl:repl-save-image conn core :timeout timeout)
                    (repl:repl-not-supported ()
                      (error 'image-save-error
                             :message (cdr (assoc :save-image (repl:repl-capability-gaps conn)))))
                    (repl:repl-save-error (e)
                      (unless (repl:repl-save-error-image-running-p e)
                        (setf (session-connection session) nil))
                      (error 'image-save-error :message (repl:repl-save-error-message e))))))
    (setf (session-connection session) nil)
    (with-open-file (out (merge-pathnames "runtime" dir) :direction :output :if-exists :supersede)
      ;; without the directory, which may move
      (format out "~{~a~%~}" (substitute "image.core" (uiop:native-namestring core) command
                                         :test #'string=)))
    (resume-session session)
    core))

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
    (connect-image session
                   (spawn-image session
                                :command (substitute (uiop:native-namestring core) "image.core"
                                                     (uiop:read-file-lines runtime-file)
                                                     :test #'string=)))
    (setf (session-last-system session) (session-system-prompt session)
          (session-last-history session) '()
          (session-last-thinking session) '()
          (session-last-timeout session) +default-timeout+
          (session-last-value-cap session) +default-value-cap+
          (session-last-output-cap session) +default-output-cap+)
    (read-state session)
    session))
