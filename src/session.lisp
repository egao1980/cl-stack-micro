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
   (replaying :initform nil :accessor session-replaying
              :documentation "True while REPLAY-SESSION runs: (read-line) answers come from REPLAY-ANSWERS.")
   (replay-answers :initform '() :accessor session-replay-answers
                   :documentation "Recorded answers for the code record being replayed, in order.")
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

(defgeneric session-language (session)
  (:documentation "The language of SESSION's replies: :LISP or :WAT.")
  (:method ((session session)) :lisp))

(defgeneric session-log-path (session)
  (:documentation "The session log: session.lisp (Lisp mode) or session.wat in the session
directory.")
  (:method ((session session))
    (merge-pathnames "session.lisp" (session-directory session))))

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

;;; The text log: one .lisp file per session, format 1 (README "After a
;;; crash"). A header, then each record behind a tag line, ;;@ and its kind
;;; and a keyword plist of marks; the text is written losslessly so the
;;; replay (src/replay.lisp) reads every record back as it was.

(defparameter +log-header+
  '(";;;; cl-stack-micro session log, format 1"
    "(cl:defpackage \"WORK\" (:use \"COMMON-LISP\"))"
    "(cl:in-package \"WORK\")")
  "First lines of a format 1 log, written with the first record.")

(defgeneric log-header (session)
  (:documentation "First lines of SESSION's log, written with the first record.")
  (:method ((session session)) +log-header+))

(defparameter +log-kinds+
  '((:input ";; > ") (:code nil) (:output ";; ") (:note ";; "))
  "Tag kind → prefix of its body lines (NIL: written as is). Shared by the
writer and the reader. A code line that starts with a tag of one of these
kinds would split its record: a format 1 limit.")

(defun write-log-entry (session kind text marks)
  "Append one tagged record to SESSION's log; the header first when the file
is new or empty. TEXT is kept as it is: n newlines give n+1 body lines."
  (let ((path (session-log-path session))
        (prefix (second (assoc kind +log-kinds+))))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :append
                              :if-does-not-exist :create :external-format :utf-8)
      (when (zerop (file-length out))
        (format out "~{~a~%~}~%" (log-header session)))
      (with-standard-io-syntax
          ;; marks are keywords, integers and T. ABCL prints :|DEBUGGER| and
          ;; COMMON-LISP::|T| when *PRINT-READABLY* is on, and ignores *PRINT-CASE*.
          (let ((*print-readably* nil))
            (format out ";;@~(~a~)~{ ~(~s~)~}~%" kind marks)))
      (if prefix
          (dolist (line (uiop:split-string text :separator '(#\Newline)))
            (write-line (if (string= line "")
                            (string-right-trim " " prefix)
                            (concatenate 'string prefix line))
                        out))
          (write-line text out))
      (terpri out))))

(defun log-record (session record &optional marks)
  "Append RECORD to the log, its tag carrying MARKS (a keyword plist)."
  (write-log-entry session (record-kind record) (record-value record) marks))

(defun log-comment (session text)
  "Write TEXT to the session log as a ;;@note record, outside *HISTORY*."
  (write-log-entry session :note (string-right-trim '(#\Newline) text) '()))
