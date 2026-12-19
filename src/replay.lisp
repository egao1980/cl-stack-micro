(in-package #:cl-stack-micro)

;;; Replay (README "After a crash"): rebuild a session's image from its
;;; format 1 log. All of it runs on the harness side: the image only gets the
;;; logged code, form by form, through the blocks EVAL-REPLY uses. The model,
;;; the input hook and the output hook are never called.

;;; Reading the log

(defstruct (log-entry (:constructor make-log-entry (kind text marks)))
  "One tagged record of a format 1 log: KIND, its text, the tag's plist."
  kind text marks)

(defun log-tag (line)
  "→ (values kind rest) when LINE is the tag line of a known kind, else NIL.
Other ;;@ lines (;;@think 3) are part of the record."
  (loop for (kind) in +log-kinds+
        for tag = (format nil ";;@~(~a~)" kind)
        when (and (alexandria:starts-with-subseq tag line)
                  (or (= (length line) (length tag))
                      (char= #\Space (char line (length tag)))))
          return (values kind (subseq line (length tag)))))

(defun read-marks (text)
  "The keyword plist after a tag. One that does not read, or is not a
keyword plist, gives no marks: it never fails a replay. Unknown keys stay
in the plist; the replay only looks up the keys it knows."
  (handler-case
      (with-standard-io-syntax
        (let* ((*read-eval* nil)
               (*package* (find-package "KEYWORD"))
               (plist (read-from-string (format nil "(~a)" text))))
          (if (and (evenp (length plist))
                   (loop for k in plist by #'cddr always (keywordp k)))
              plist
              '())))
    (reader-error () '())
    (end-of-file () '())
    (arithmetic-error () '())))

(defun body-text (kind lines)
  "The record text of KIND's body LINES: their prefix taken off, joined."
  (let ((prefix (second (assoc kind +log-kinds+))))
    (format nil "~{~a~^~%~}"
            (if prefix
                (let ((bare (string-right-trim " " prefix)))
                  (mapcar (lambda (l)
                            (cond ((string= l bare) "")
                                  ((alexandria:starts-with-subseq prefix l)
                                   (subseq l (length prefix)))
                                  (t l)))
                          lines))
                lines))))

(defun read-session-log (path &optional (header +log-header+))
  "The LOG-ENTRYs of the log at PATH, in order. HEADER is the session's
LOG-HEADER: its first line must open the file. A missing log, or one without
that header, signals REPLAY-ERROR."
  (unless (probe-file path)
    (error 'replay-error :message (format nil "no session log at ~a" (uiop:native-namestring path))))
  (let ((lines (uiop:read-file-lines path :external-format :utf-8))
        (entries '())
        (kind nil)
        (marks '())
        (body '()))
    (unless (equal (first lines) (first header))
      (error 'replay-error :message (format nil "~a is not a format 1 session log"
                                            (uiop:native-namestring path))))
    (flet ((flush ()
             (when kind
               ;; the blank line after a record; a crash may have cut it
               (when (equal (first body) "") (pop body))
               (push (make-log-entry kind (body-text kind (reverse body)) marks) entries))))
      (dolist (line (rest lines))
        (multiple-value-bind (k rest) (log-tag line)
          (cond (k (flush)
                   (setf kind k marks (read-marks rest) body '()))
                ;; lines before the first tag are the header
                (kind (push line body)))))
      (flush))
    (nreverse entries)))

;;; Replaying

(defparameter +definition-operators+
  '("DEFUN" "DEFMACRO" "DEFGENERIC" "DEFMETHOD" "DEFVAR" "DEFPARAMETER" "DEFCONSTANT"
    "DEFCLASS" "DEFSTRUCT" "DEFTYPE" "DEFINE-CONDITION" "DEFPACKAGE" "DEFSETF"
    "DEFINE-COMPILER-MACRO" "DEFINE-MODIFY-MACRO" "DEFINE-SETF-EXPANDER"
    "DEFINE-SYMBOL-MACRO" "DEFINE-METHOD-COMBINATION" "IN-PACKAGE" "LOAD")
  "Operators whose forms :DEFINITIONS replays, by name in any package.")

(defun definition-form-p (form)
  "True when FORM (a REPLY-FORM) is a call of one of +DEFINITION-OPERATORS+."
  (let ((v (form-value form)))
    (and (consp v)
         (src:symbol-token-p (first v))
         (member (string-upcase (src:symbol-token-name (first v))) +definition-operators+
                 :test #'string=)
         t)))

(defgeneric definition-unit-p (session unit)
  (:documentation "True when :DEFINITIONS replays UNIT, one of SESSION's REPLY-UNITS.")
  (:method ((session session) unit)
    (definition-form-p unit)))

(defun debugger-mark (marks)
  "The :DEBUGGER level in MARKS when it is a positive integer, else NIL."
  (let ((n (getf marks :debugger)))
    (and (typep n '(integer 1)) n)))

(defun record-context (more)
  "For the entries MORE after a code entry, up to the next code entry →
(values answers logged-depth): the (read-line) answers in order, and the
level of the first output entry (none: 0)."
  (let ((answers '())
        (logged nil))
    (loop for e in more
          until (eq (log-entry-kind e) :code)
          do (case (log-entry-kind e)
               (:input (when (getf (log-entry-marks e) :answer)
                         (push (log-entry-text e) answers)))
               (:output (unless logged
                          (setf logged (or (debugger-mark (log-entry-marks e)) 0))))))
    (values (nreverse answers) (or logged 0))))

(defgeneric replay-session (session &key mode)
  (:documentation "Rebuild SESSION's image from the log in its directory (README \"After a
crash\", WAT mode \"Log, save, replay\"). Returns the plist (:mode :records
:forms :skipped :aborted :divergences)."))

(defmethod replay-session ((session session) &key (mode :full))
  "Rebuild SESSION's image from the log in its directory (README \"After a
crash\"). MODE :FULL evaluates every code record; :DEFINITIONS only the
definition forms. *HISTORY* gets the logged records in their order, each code
record before it runs. Printed output is dropped, (read-line) gets the
recorded answers. In :FULL a record that leaves another debugger level than
the log signals REPLAY-DIVERGENCE (a warning) inside restart STOP-REPLAY, then
the levels above the logged one are aborted. Writes one ;;@note to the log.
→ plist (:mode :records :forms :skipped :aborted :divergences)."
  (unless (member mode '(:full :definitions))
    (error 'replay-error :message (format nil "unknown replay mode ~s" mode)))
  (let* ((entries (read-session-log (session-log-path session) (log-header session)))
         (records (count :code entries :key #'log-entry-kind))
         (timeout (nth-value 2 (read-state session)))
         (forms 0) (skipped 0) (aborted 0) (divergences 0)
         (hook (session-output-hook session)))
    (labels ((add (entry)
               (append-records session (list (make-record (log-entry-kind entry)
                                                          (log-entry-text entry)))
                               :log nil))
             (run-forms (list deadline)
               ;; EVAL-REPLY's per-form rule, without notes, display or caps
               (loop for (form . rest) on list
                     do (if (and (eq mode :definitions) (not (definition-unit-p session form)))
                            (incf skipped)
                            (multiple-value-bind (kind data)
                                (progn
                                  (start-capture session)
                                  (multiple-value-bind (name args) (unit-command session form list)
                                    (if name
                                        (debugger-command-result session name args deadline)
                                        (eval-unit session form deadline))))
                              (take-capture session) ; printed output is dropped
                              (incf forms)
                              (when (and (eq kind :aborted) (abort-stops-reply-p session))
                                ;; a refused run (WAT): nothing after it ran live either
                                (incf skipped (length rest))
                                (return))
                              (when (eq kind :read)
                                ;; a restart reads: the next logged record answers it
                                (incf skipped (length rest))
                                (return))
                              (when (eq kind :debugger)
                                ;; as EVAL-REPLY: the level shown keeps its restarts' arguments
                                (setf (session-last-debugger session) data)
                                (if (eq mode :definitions)
                                    (incf aborted (abort-debugger-levels session))
                                    (progn (incf skipped (length rest))
                                      (return))))))))
             (replay-code (entry more)
               (multiple-value-bind (answers logged) (record-context more)
                 (multiple-value-bind (list problems) (reply-units session (log-entry-text entry))
                   (let* ((marks (log-entry-marks entry))
                          ;; a reply that gives a waiting restart its value or answers
                          ;; its own prompt (0.6.0): it goes to that restart, never to
                          ;; top level
                          (wants (cond ((getf marks :restart-value) :arguments)
                                       ((getf marks :restart-answer) :read)))
                          (pending (session-pending-value session)))
                     (when (and pending (not (eq wants (first pending))))
                       ;; the log goes on without the answer: the restart is left, as
                       ;; an empty reply leaves it
                       (leave-restart-value session)
                       (setf pending nil))
                     (cond ((or problems ; the session did not run it either
                                (and wants (or (eq mode :definitions) (null pending)))
                                (and (not wants)
                                     (debugger-mark marks)
                                     (or (eq mode :definitions)
                                         (zerop (session-debug-depth session)))))
                            (incf skipped (length list)))
                           (t
                            (bt:with-lock-held ((session-lock session))
                              (setf (session-replay-answers session) answers))
                            (let ((deadline (+ (get-internal-real-time)
                                               (* timeout internal-time-units-per-second))))
                              (with-evaluation (session)
                                (if wants
                                    (progn
                                      (start-capture session)
                                      (supply-restart-value session pending list (log-entry-text entry) deadline)
                                      (take-capture session) ; printed output is dropped
                                      (incf forms (length list)))
                                    (run-forms list deadline))))
                            (bt:with-lock-held ((session-lock session))
                              (setf (session-replay-answers session) '()))
                            (when (eq mode :full)
                              (let ((now (session-debug-depth session)))
                                (unless (= now logged)
                                  (incf divergences)
                                  (warn 'replay-divergence :code (log-entry-text entry)
                                                           :logged-depth logged :depth now)
                                  (incf aborted (abort-debugger-levels session :to logged))))))))))))
      (setf (session-output-hook session) nil
            (session-replaying session) t)
      (unwind-protect
           (restart-case
               (progn
                 (loop for (entry . more) on entries
                       do (ecase (log-entry-kind entry)
                            (:note)
                            ((:input :output) (add entry))
                            ;; appended before it runs: code that reads *history* sees it
                            (:code (add entry)
                                   (replay-code entry more))))
                 ;; a restart still waiting at the end of the log is left
                 (when (session-pending-value session)
                   (leave-restart-value session)))
             (stop-replay ()
               :report "Stop the replay here, with the image as it is."
               nil))
        (setf (session-output-hook session) hook
              (session-replaying session) nil
              (session-replay-answers session) '()))
      (let ((line (format nil "; replayed ~d code record~:p (~(~a~)): ~d form~:p evaluated, ~d skipped, ~d aborted, ~d divergence~:p"
                          records mode forms skipped aborted divergences)))
        (log-comment session line)
        (show session :note line))
      (list :mode mode :records records :forms forms :skipped skipped
            :aborted aborted :divergences divergences))))
