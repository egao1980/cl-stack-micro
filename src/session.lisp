(in-package #:cl-stack-micro)

;;; A session: one image, one model, a session directory with the text log
;;; (and the saved core, when saving is on).

(defvar *max-steps* 50
  "Model calls in one turn before the harness stops it with a note.")

(defvar *max-debug-depth* 5
  "Pending debugger levels before the harness aborts them all.")

(defparameter +default-timeout+ 60
  "*TIMEOUT* in a new image: seconds one reply may run.")

(defparameter +default-value-cap+ 2000
  "WORK::*VALUE-CAP* in a new image: characters of one printed value the model
gets.")

(defparameter +default-output-cap+ 6000
  "WORK::*OUTPUT-CAP* in a new image: characters of printed output the model
gets per form, head and tail.")

(defvar *display-cap* 20000
  "Characters of one form's printed output shown live to the user; the rest
is a note and the last part. NIL shows all. A new session's default.")

(defclass session ()
  ((directory :initarg :directory :reader session-directory)
   (cwd :initarg :cwd :reader session-cwd
        :documentation "Working directory of the image.")
   (command :initarg :command :reader session-command
            :documentation "Command prefix that starts the image, or NIL for repl-protocol's default.")
   (connection :initform nil :accessor session-connection)
   (model :initarg :model :accessor session-model)
   (system-prompt :initarg :system-prompt :reader session-system-prompt
                  :documentation "Text of +SYSTEM+ in a new image.")
   ;; last good image state
   (last-system :initform nil :accessor session-last-system)
   (last-history :initform '() :accessor session-last-history)
   (last-timeout :initform +default-timeout+ :accessor session-last-timeout)
   (last-value-cap :initform +default-value-cap+ :accessor session-last-value-cap)
   (last-output-cap :initform +default-output-cap+ :accessor session-last-output-cap)
   (last-thinking :initform '() :accessor session-last-thinking
                  :documentation "*THINKING* entries: (id :provider p :model m :item part-state).")
   (think-counter :initform 0 :accessor session-think-counter
                  :documentation "Highest ;;@think id handed out in this process.")
   (dropped :initform 0 :accessor session-dropped
            :documentation "Replayed thinking blocks the API dropped on the last call.")
   (dropped-noted :initform 0 :accessor session-dropped-noted
                  :documentation "Drop count the last harness note reported.")
   (notes :initform '() :accessor session-notes
          :documentation "Notes for the next output record, newest first.")
   ;; live output
   (lock :initform (bt:make-lock "micro session") :reader session-lock)
   (capture :initform nil :accessor session-capture
     :documentation "String stream collecting printed output during an evaluation.")
   (inputs :initform '() :accessor session-inputs
           :documentation "Answers the user gave to (read-line) during an evaluation, newest first.")
   (evaluating :initform nil :accessor session-evaluating)
   (restart-call :initform nil :accessor session-restart-call
                 :documentation "The RESTART-CALL running in a worker thread, or NIL.")
   (pending-value :initform nil :accessor session-pending-value
                  :documentation "What the model's next reply answers: (:ARGUMENTS label index),
(:READ label call) or NIL.")
   (last-debugger :initform nil :accessor session-last-debugger
                  :documentation "The last debugger state shown to the model.")
   (display-cap :initarg :display-cap :initform *display-cap* :accessor session-display-cap
                :documentation "Characters of one form's printed output the output hook gets, or NIL.")
   (display-shown :initform 0 :accessor session-display-shown
                  :documentation "Characters of this form's output the output hook got.")
   (display-hidden :initform 0 :accessor session-display-hidden
                   :documentation "Characters of this form's output held back from it.")
   (display-tail :initform "" :accessor session-display-tail
                 :documentation "The last of the held-back output, shown when the form ends.")
   (display-open-line :initform nil :accessor session-display-open-line
                      :documentation "True when the shown output ends mid-line.")
   ;; hooks
   (output-hook :initarg :output-hook :initform nil :accessor session-output-hook
                :documentation "(lambda (text)): printed output from the image, as it arrives.")
   (display-hook :initarg :display-hook :initform nil :accessor session-display-hook
                 :documentation "(lambda (kind text)): what the harness shows the user.
KIND is :INPUT, :CODE, :OUTPUT or :NOTE.")
   (input-hook :initarg :input-hook :initform nil :accessor session-input-hook
               :documentation "(lambda (prompt)) → a line from the user, or NIL.")
   ;; accounting
   (cost :initform 0 :accessor session-cost
         :documentation "USD spent on model calls with a known price.")
   (cost-known :initform nil :accessor session-cost-known)
   (core :initform nil :accessor session-core
         :documentation "The last saved core, when there is one.")
   (save-p :initarg :save-p :initform nil :accessor session-save-p
           :documentation "Save the image after each turn that ends idle.")))

(defun session-log-path (session)
  (merge-pathnames "session.lisp" (session-directory session)))

(defun default-sessions-root ()
  (let ((home (uiop:getenv "MICRO_HOME")))
    (uiop:ensure-directory-pathname
     (if (and home (plusp (length home)))
         (merge-pathnames "sessions/" (uiop:ensure-directory-pathname home))
         (merge-pathnames ".cl-stack-micro/sessions/" (user-homedir-pathname))))))

(defun new-session-directory (&optional (root (default-sessions-root)))
  (multiple-value-bind (s mi h d mo y) (decode-universal-time (get-universal-time))
    (let ((dir (merge-pathnames
                (format nil "~4,'0d~2,'0d~2,'0d-~2,'0d~2,'0d~2,'0d-~36r/"
                        y mo d h mi s (random (expt 36 4) (make-random-state t)))
                root)))
      (ensure-directories-exist dir)
      dir)))

(defun note (session control &rest args)
  "Queue a note for the next output record."
  (push (apply #'format nil control args) (session-notes session)))

(defun take-notes (session)
  (prog1 (reverse (session-notes session))
    (setf (session-notes session) '())))

(defun show (session kind text)
  (let ((hook (session-display-hook session)))
    (when hook (funcall hook kind text))))

;;; The text log: a .lisp file per session. Code is code; input and output
;;; are comments.

(defun log-record (session record)
  (let ((path (session-log-path session)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :append
                              :if-does-not-exist :create :external-format :utf-8)
      (ecase (record-kind record)
        (:input (write-string (comment-lines (record-value record) :prefix ";; > ") out))
        (:code (write-line (record-value record) out))
        (:output (write-string (comment-lines (record-value record) :prefix ";; ") out)))
      (terpri out))))

(defun log-comment (session text)
  "Write TEXT (already ; lines) to the session log, outside *HISTORY*."
  (let ((path (session-log-path session)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :append
                              :if-does-not-exist :create :external-format :utf-8)
      (write-string text out)
      (fresh-line out))))
