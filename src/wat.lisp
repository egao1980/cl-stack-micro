(in-package #:cl-stack-micro)

;;; WAT mode (README "WAT mode"): the same loop on a live wasm session of
;;; repl-backend-wasm, in this Lisp. The WAT-SESSION methods of the
;;; per-language generics (image.lisp, session.lisp, loop.lisp, save.lisp,
;;; replay.lisp) are here. *system*, *history* and *thinking* are the
;;; session's LAST-* slots, read and changed under SESSION-LOCK: the host
;;; imports run in the backend's request thread.

(defclass wat-session (session)
  ((host-imports :initarg :host-imports :initform '() :reader session-host-imports
                 :documentation "Alist (name . host-function) imported from module \"host\"."))
  (:documentation "A session whose replies are WAT. The wasm side reaches the harness's
*system* and *history* only through the micro host imports."))

(defmethod language-session ((language (eql :wat)) &key host-imports)
  (values 'wat-session +wat-system-prompt+ (list :host-imports host-imports)))

(defmethod session-language ((session wat-session))
  :wat)

(defmethod session-log-path ((session wat-session))
  (merge-pathnames "session.wat" (session-directory session)))

(defmethod log-header ((session wat-session))
  '(";;;; cl-stack-micro session log, format 1, wat"))

;;; The start module

(defun val-type-text (type)
  "A val-type as WAT: i32, f64, funcref, (ref func)."
  (etypecase type
    (stack-wasm:num-type (string-downcase (symbol-name (stack-wasm:num-type-kind type))))
    (stack-wasm:ref-type
     (let ((heap (string-downcase (princ-to-string (stack-wasm:ref-type-heap-type type)))))
       (if (stack-wasm:ref-type-nullable type)
           (format nil "~aref" heap)
           (format nil "(ref ~a)" heap))))))

(defun host-import-line (name function)
  "The start module's import line for host function FUNCTION named NAME."
  (let ((type (stack-wasm:host-function-type function)))
    (format nil "  (import \"host\" ~s (func $~a~{ (param ~a)~}~@[ (result~{ ~a~})~]))"
            name name
            (mapcar (lambda (p) (val-type-text (cdr p))) (stack-wasm:func-type-params type))
            (mapcar #'val-type-text (stack-wasm:func-type-results type)))))

(defun wat-start-module (host-imports)
  "+WAT-START-MODULE+ with one import line per HOST-IMPORTS entry after the
micro imports."
  (let ((at (search "  (memory $memory" +wat-start-module+)))
    (format nil "~a~{~a~%~}~a"
            (subseq +wat-start-module+ 0 at)
            (loop for (name . function) in host-imports
                  collect (host-import-line name function))
            (subseq +wat-start-module+ at))))

;;; The micro host imports. Strings are UTF-8 in the exported memory
;;; "memory"; a function that hands text back writes at most CAP bytes and
;;; returns the full length. A bad argument is a WAT-HOST-ERROR: the engine
;;; stops there as WASM-HOST-ERROR.

(defun wat-instance (session)
  (repl-backend-wasm:connection-instance (session-connection session)))

(defun wat-memory (session)
  "The live instance's exported memory \"memory\" (after a (module ...) too)."
  (let ((memory (stack-wasm:instance-export (wat-instance session) "memory")))
    (unless (typep memory 'stack-wasm:memory-extern)
      (error 'wat-host-error :message "the instance exports no memory named \"memory\""))
    memory))

(defun read-text (session ptr len)
  "The UTF-8 text of LEN bytes at PTR."
  (stack-encoding:decode-utf-8-lenient
   (stack-wasm:memory-read (wat-memory session)
                           (stack-wasm:wasm-unsigned ptr 32) (stack-wasm:wasm-unsigned len 32))))

(defun put-text (session text ptr cap)
  "Write at most CAP bytes of TEXT's UTF-8 at PTR. Returns its full length in bytes."
  (let* ((memory (wat-memory session))
         (octets (stack-encoding:encode text :encoding :utf-8))
         (n (min (stack-wasm:wasm-unsigned cap 32) (length octets))))
    (when (plusp n)
      (stack-wasm:memory-write memory (stack-wasm:wasm-unsigned ptr 32) (subseq octets 0 n)))
    (length octets)))

(defun history-record (session i)
  "Record I (an i32) of the session's history."
  (let* ((i (stack-wasm:wasm-signed i 32))
         (history (bt:with-lock-held ((session-lock session))
                    (session-last-history session))))
    (if (< -1 i (length history))
        (nth i history)
        (error 'wat-host-error :message (format nil "history index ~d out of range: ~d record~:p"
                                                i (length history))))))

(defun delete-history-record (session i)
  (let ((i (stack-wasm:wasm-signed i 32))
        (count nil))
    (bt:with-lock-held ((session-lock session))
      (let ((history (session-last-history session)))
        (if (< -1 i (length history))
            (setf (session-last-history session)
                  (append (subseq history 0 i) (nthcdr (1+ i) history)))
            (setf count (length history)))))
    (when count
      (error 'wat-host-error :message (format nil "history index ~d out of range: ~d record~:p"
                                              i count)))))

(defun record-kind-code (record)
  (ecase (record-kind record)
    (:input 0)
    (:code 1)
    (:output 2)))

(defun float-text (x)
  "An f64 argument printed as Lisp prints a double."
  (let ((n (if (stack-wasm:wasm-float-p x) (ignore-errors (stack-wasm:wasm-float-number x)) x)))
    (if (realp n)
        (let ((*read-default-float-format* 'double-float))
          (princ-to-string (float n 1d0)))
        "nan")))

(defun wat-print (session text)
  "Printed output, the way Slynk output arrives: live to the output hook with
the display cap, and into the capture the model's copy comes from."
  (handle-event session :output text)
  (values))

(defun micro-imports (session)
  "The micro host functions of SESSION: an alist (name . host-function)."
  (flet ((fn (name type function)
           (cons name (stack-wasm:make-host-function type function :name name))))
    (list
     (fn "print" '((:i32 :i32) ())
         (lambda (ptr len) (wat-print session (read-text session ptr len))))
     (fn "print_i32" '((:i32) ())
         (lambda (x) (wat-print session (princ-to-string (stack-wasm:wasm-signed x 32)))))
     (fn "print_i64" '((:i64) ())
         (lambda (x) (wat-print session (princ-to-string (stack-wasm:wasm-signed x 64)))))
     (fn "print_f64" '((:f64) ())
         (lambda (x) (wat-print session (float-text x))))
     (fn "read_line" '((:i32 :i32) (:i32))
         (lambda (ptr cap)
           (let ((answer (answer-prompt session :read-from-minibuffer "")))
             (if answer (put-text session answer ptr cap) -1))))
     (fn "system_length" '(() (:i32))
         (lambda ()
           (length (stack-encoding:encode (bt:with-lock-held ((session-lock session))
                                            (session-last-system session))
                                          :encoding :utf-8))))
     (fn "system_read" '((:i32 :i32) (:i32))
         (lambda (ptr cap)
           (put-text session (bt:with-lock-held ((session-lock session)) (session-last-system session))
                     ptr cap)))
     (fn "system_write" '((:i32 :i32) ())
         (lambda (ptr len)
           (let ((text (read-text session ptr len)))
             (bt:with-lock-held ((session-lock session))
               (setf (session-last-system session) text))
             (values))))
     (fn "history_length" '(() (:i32))
         (lambda ()
           (bt:with-lock-held ((session-lock session))
             (length (session-last-history session)))))
     (fn "history_kind" '((:i32) (:i32))
         (lambda (i) (record-kind-code (history-record session i))))
     (fn "history_read" '((:i32 :i32 :i32) (:i32))
         (lambda (i ptr cap) (put-text session (record-value (history-record session i)) ptr cap)))
     (fn "history_delete" '((:i32) ())
         (lambda (i) (delete-history-record session i) (values))))))

;;; Start and state

(defun spawn-wat-session (session module)
  "Spawn SESSION's wasm session from MODULE (WAT text or a .wasm pathname) with
the micro and host imports."
  (let ((connection
          (handler-case
              (repl:repl-spawn (repl-backend-wasm:make-wasm-backend
                                :module module
                                :imports (list (cons "micro" (micro-imports session))
                                               (cons "host" (session-host-imports session)))))
            (error (e)
              (error 'image-start-error :message "could not start the wasm session" :cause e)))))
    (setf (session-connection session) connection
          (repl:repl-event-listener connection) (lambda (kind data) (handle-event session kind data)))
    connection))

(defmethod start-image ((session wat-session))
  (spawn-wat-session session (wat-start-module (session-host-imports session)))
  (bt:with-lock-held ((session-lock session))
    (setf (session-last-system session) (session-system-prompt session)
          (session-last-history session) '()
          (session-last-thinking session) '()
          (session-last-timeout session) +default-timeout+
          (session-last-value-cap session) +default-value-cap+
          (session-last-output-cap session) +default-output-cap+))
  session)

(defun wat-save-paths (session)
  "-> (values wasm state): the saved instance and the harness state beside it."
  (let ((dir (session-directory session)))
    (values (merge-pathnames "session.wasm" dir)
            (merge-pathnames "session-state.lisp" dir))))

(defmethod resume-session ((session wat-session))
  "Start from session.wasm in SESSION's directory, with the system prompt,
history and thinking from session-state.lisp beside it."
  (multiple-value-bind (wasm state-path) (wat-save-paths session)
    (unless (and (probe-file wasm) (probe-file state-path))
      (error 'image-start-error
             :message (format nil "no saved WAT session in ~a"
                              (uiop:native-namestring (session-directory session)))))
    (let ((state (with-open-file (in state-path :external-format :utf-8)
                   (with-standard-io-syntax
                       (let ((*read-eval* nil)
                             (*package* (find-package "KEYWORD")))
                         (read in))))))
      (spawn-wat-session session wasm)
      (bt:with-lock-held ((session-lock session))
        (setf (session-last-system session) (getf state :system)
              (session-last-history session)
              (loop for (name value) in (getf state :history)
                    collect (make-record (kind-from-name name) value))
              (session-last-thinking session) (getf state :thinking)))
      session)))

(defmethod replay-session ((session wat-session) &key mode)
  (declare (ignore mode))
  (error 'replay-error :message "replaying a WAT session is not supported yet (cl-stack-micro#34)"))

(defmethod save-when-idle ((session wat-session))
  "Write session.wasm (repl-backend-wasm:save-session) and session-state.lisp
(system prompt, history, thinking). A value with no constant form is saved as
ref.null, with a note; a failed save is a note, not an error."
  (multiple-value-bind (wasm state-path) (wat-save-paths session)
    (flet ((say (line)
             (log-comment session line)
             (show session :note line)))
      (handler-case
          (handler-bind ((stack-wasm:wasm-snapshot-value-error
                           (lambda (c)
                             (say (format nil "; save: ~a, saved as ref.null" c))
                             (stack-wasm:use-null c))))
            (repl-backend-wasm:save-session (session-connection session) wasm)
            (let ((state (bt:with-lock-held ((session-lock session))
                           (list :format 1
                                 :system (session-last-system session)
                                 :history (loop for r in (session-last-history session)
                                                collect (list (symbol-name (record-kind r)) (record-value r)))
                                 :thinking (session-last-thinking session)))))
              (with-open-file (out state-path :direction :output :if-exists :supersede
                                              :if-does-not-exist :create :external-format :utf-8)
                (with-standard-io-syntax
                    (let ((*package* (find-package "KEYWORD")))
                      (prin1 state out)
                      (terpri out))))))
        ((or stack-wasm:wasm-error repl:repl-error file-error) (e)
          (say (format nil "; save failed: ~a" e)))))))

(defun wat-global (session instance name good)
  "The value of INSTANCE's exported global NAME when it is a positive integer.
No such export: GOOD. A bad value: GOOD, put back, with a note."
  (let ((global (stack-wasm:instance-export instance name)))
    (if (typep global 'stack-wasm:global-extern)
        (let ((value (stack-wasm:global-value global)))
          (if (and (integerp value) (plusp value))
              value
              (progn
                (handler-case (setf (stack-wasm:global-value global) good)
                  (stack-wasm:wasm-error () nil))
                (note session "; ~a had a bad shape: put back ~d" name good)
                good)))
        good)))

(defmethod read-state ((session wat-session))
  (let ((instance (wat-instance session)))
    (setf (session-last-timeout session)
          (wat-global session instance "timeout" (session-last-timeout session))
          (session-last-value-cap session)
          (wat-global session instance "value_cap" (session-last-value-cap session))
          (session-last-output-cap session)
          (wat-global session instance "output_cap" (session-last-output-cap session))))
  (bt:with-lock-held ((session-lock session))
    (values (session-last-system session)
            (session-last-history session)
            (session-last-timeout session)
            (session-last-thinking session))))

(defmethod store-records ((session wat-session) records)
  (bt:with-lock-held ((session-lock session))
    (setf (session-last-history session) (append (session-last-history session) records))))

(defmethod append-thinking ((session wat-session) entries)
  (when entries
    (bt:with-lock-held ((session-lock session))
      (setf (session-last-thinking session) (append (session-last-thinking session) entries)))))

(defmethod image-history ((session wat-session))
  (bt:with-lock-held ((session-lock session))
    (copy-list (session-last-history session))))

(defmethod image-system ((session wat-session))
  (bt:with-lock-held ((session-lock session))
    (session-last-system session)))

(defmethod image-heap ((session wat-session))
  nil)

;;; Replies: runs of consecutive items of one kind (one (module ...) per
;;; run); an item that may be a debugger operation or a look-up is a unit of
;;; its own.

(defclass wat-run ()
  ((kind :initarg :kind :reader wat-run-kind
         :documentation ":FIELD, :MODULE or :INSTRUCTION.")
   (text :initarg :text :reader form-text)
   (command :initarg :command :initform nil :reader wat-run-command
            :documentation "The item read as a REPLY-FORM when it has the shape of a debugger
operation or a look-up, else NIL."))
  (:documentation "One unit of a WAT reply: one repl-eval, or one harness command."))

(defun bare-tokens (text)
  "The blank-separated tokens of TEXT inside its outer parens."
  (remove "" (uiop:split-string (string-trim "() " (trim-blank text))
                                :separator '(#\Space #\Tab #\Newline #\Return))
          :test #'string=))

(defun wat-lookup-command (form)
  "When FORM (a REPLY-FORM) is a WAT look-up, returns (values name args):
(describe $f), (documentation $f), (arglist $f) with the name as written, or
(apropos \"text\"). Else NIL."
  (let ((v (form-value form)))
    (when (and (consp v) (alexandria:proper-list-p v) (= 2 (length v)) (token-name (first v)))
      (let ((op (token-name (first v)))
            (arg (second v)))
        (cond ((and (string= op "APROPOS") (stringp arg))
               (values :apropos (list arg)))
              ((src:symbol-token-p arg)
               (let ((name (find op '(:describe :documentation :arglist) :key #'symbol-name :test #'string=))
                     (tokens (bare-tokens (form-text form))))
                 (when (and name (= 2 (length tokens)))
                   (values name (list (second tokens)))))))))))

(defun wat-command-form (text)
  "TEXT (one item) read as a REPLY-FORM when it is a debugger operation or a
look-up by shape, else NIL."
  (multiple-value-bind (forms problems) (split-forms text)
    (when (and (null problems) forms (null (rest forms)))
      (let ((form (first forms)))
        (when (or (debugger-command form) (wat-lookup-command form))
          form)))))

(defmethod reply-units ((session wat-session) code)
  (handler-case
      (let ((units '())
            (run nil))
        (flet ((close-run ()
                 (when run
                   (destructuring-bind (kind start end) run
                     (push (make-instance 'wat-run :kind kind :text (subseq code start end)) units))
                   (setf run nil))))
          (loop for (kind start end) in (stack-wasm:split-wat-input code)
                for command = (and (eq kind :instruction) (wat-command-form (subseq code start end)))
                do (cond ((eq kind :comment))
                         (command
                          (close-run)
                          (push (make-instance 'wat-run :kind kind :text (subseq code start end)
                                                        :command command)
                                units))
                         ((and run (eq kind (first run)) (not (eq kind :module)))
                          (setf (third run) end))
                         (t
                          (close-run)
                          (setf run (list kind start end)))))
          (close-run))
        (values (nreverse units) '()))
    (stack-wasm:wat-syntax-error (e)
      (values '() (list (format nil "reader error at line ~d, column ~d: ~a"
                                (stack-wasm:wat-syntax-error-line e)
                                (stack-wasm:wat-syntax-error-column e)
                                (stack-wasm:wat-syntax-error-message e)))))))

(defmethod unit-command ((session wat-session) unit units)
  (let ((form (wat-run-command unit)))
    (when form
      (multiple-value-bind (name args)
          (and (plusp (session-debug-depth session))
               (or (null (rest units)) (not (integerp (form-value form))))
               (debugger-command form))
        (if name
            (values name args)
            (wat-lookup-command form))))))

(defmethod eval-unit ((session wat-session) unit deadline)
  (let ((result (with-timeout-interrupts ()
                  (repl:repl-eval (session-connection session) (form-text unit)
                                  :timeout (remaining deadline)))))
    ;; what a user host import printed to *standard-output*: once, the live way
    (when (typep result 'repl:eval-result)
      (let ((output (repl:eval-result-output result)))
        (when (and (stringp output) (plusp (length output)))
          (handle-event session :output output))))
    (classify-result result)))

(defmethod value-text ((session wat-session) values)
  (format nil "~{=> ~a~^~%~}"
          (mapcar (lambda (v) (cap-text v (session-last-value-cap session))) values)))

(defmethod abort-stops-reply-p ((session wat-session))
  t)

(defmethod restart-value-hint ((session wat-session))
  "WAT instructions")

(defmethod debugger-text ((session wat-session) state depth)
  (debugger-block state depth
                  :frames (or (repl:debugger-state-frames state)
                              (handler-case (repl:repl-backtrace (session-connection session) :start 0 :end 20)
                                (repl:repl-error () '())))))

(defmethod lookup-answer ((session wat-session) name args)
  (let* ((connection (session-connection session))
         (target (first args))
         (answer (handler-case
                     (ecase name
                       (:describe (repl:repl-describe connection target))
                       (:documentation (repl:repl-documentation connection target))
                       (:arglist (repl:repl-arglist connection target))
                       (:apropos (format nil "~{~a~^~%~}" (repl:repl-apropos connection target))))
                   (repl:repl-error (e) (format nil "; ~a" e)))))
    (cond ((and (stringp answer) (not (blank-string-p answer)))
           (string-right-trim '(#\Newline) answer))
          ((eq name :apropos) (format nil "; no field matches ~s" target))
          (t (format nil "; no field named ~a" target)))))
