(in-package #:cl-stack-micro)

;;; One reply: its forms evaluated in order at top level in WORK, each in its
;;; own request (so *, ** and *** move as in a REPL), with the debugger as
;;; plain output and the debugger operations routed to repl-protocol.

(defun form-request (text &optional (value-cap +default-value-cap+))
  "The request for one form: printed output goes to the listener (live),
compiler and warning chatter on *ERROR-OUTPUT* is kept apart, *, ** and ***
move. → printed with standard syntax: (error-text value-string ...), each
value printed with the image's print variables (the defaults when one has a
bad shape; *PRINT-CIRCLE* always on) and cut to VALUE-CAP characters there.
*ERROR-OUTPUT* is set by the first top-level form: SBCL compiles the second
one whole, notes included, before it runs."
  (format nil "(cl:setq cl:*standard-output* cl:*terminal-io* cl:*trace-output* cl:*terminal-io*
         cl:*error-output* (cl:make-string-output-stream))
(cl:let* ((#90421=#:errors cl:*error-output*)
          (#90417=#:values (cl:multiple-value-list (cl:progn
~a
))))
  (cl:finish-output cl:*terminal-io*)
  (cl:setq cl:*** cl:** cl:** cl:* cl:* (cl:car #90417#))
  (cl:let ((#90418=#:printed
           (cl:let ((cl:*print-length* (cl:if (cl:typep cl:*print-length* '(cl:or cl:null (cl:integer 0)))
                                              cl:*print-length* 100))
                    (cl:*print-level* (cl:if (cl:typep cl:*print-level* '(cl:or cl:null (cl:integer 0)))
                                             cl:*print-level* 8))
                    (cl:*print-lines* (cl:if (cl:typep cl:*print-lines* '(cl:or cl:null (cl:integer 1)))
                                             cl:*print-lines* cl:nil))
                    (cl:*print-circle* cl:t)
                    (cl:*print-readably* cl:nil) (cl:*print-right-margin* 100))
             (cl:mapcar (cl:lambda (#90419=#:v)
                          (cl:let ((#90422=#:s (cl:handler-case (cl:prin1-to-string #90419#)
                                                 (cl:error (#90420=#:e)
                                                   (cl:format cl:nil \"#<error printing a ~~(~~a~~): ~~a>\"
                                                              (cl:type-of #90419#) #90420#)))))
                            (cl:if (cl:> (cl:length #90422#) ~d)
                                   (cl:format cl:nil \"~~a~~&; … ~~d more characters cut\"
                                              (cl:subseq #90422# 0 ~d) (cl:- (cl:length #90422#) ~d))
                                   #90422#)))
                        #90417#))))
    (cl:with-standard-io-syntax
      (cl:let ((cl:*print-readably* cl:nil))
        (cl:prin1-to-string (cl:cons (cl:if (cl:typep #90421# 'cl:string-stream)
                                             (cl:get-output-stream-string #90421#)
                                             \"\")
                                     #90418#))))))"
          text value-cap value-cap value-cap))

(defmacro with-evaluation ((session) &body body)
  "Run BODY with printed output captured and Ctrl-C forwarded to the image."
  (let ((s (gensym "SESSION")))
    `(let ((,s ,session))
       (setf (session-evaluating ,s) t)
       (unwind-protect
            (handler-bind ((interactive-interrupt
                             (lambda (c)
                               (ignore-errors (repl:repl-interrupt (session-connection ,s)))
                               (let ((r (find-restart 'continue c)))
                                 (when r (invoke-restart r))))))
              ,@body)
         (setf (session-evaluating ,s) nil)))))

(defmacro with-timeout-interrupts (() &body body)
  "A REPL-TIMEOUT interrupts the request: the image lands in the debugger
where the code was. After three tries the wait goes on without interrupts."
  (let ((tries (gensym "TRIES")))
    `(let ((,tries 0))
       (handler-bind ((repl:repl-timeout
                        (lambda (c)
                          (declare (ignore c))
                          (incf ,tries)
                          (invoke-restart (if (<= ,tries 3) 'repl:interrupt 'repl:keep-waiting)))))
         ,@body))))

(defun start-capture (session)
  (bt:with-lock-held ((session-lock session))
    (reset-display session)
    (setf (session-capture session) (make-string-output-stream))))

(defun take-capture (session)
  "Printed output since START-CAPTURE (waits a moment for the last of it).
The user gets the end of what the display cap held back."
  (sleep 0.02)
  (prog1 (bt:with-lock-held ((session-lock session))
           (let ((s (session-capture session)))
             (setf (session-capture session) nil)
             (if s (get-output-stream-string s) "")))
    (flush-display session)))

(defun classify-result (result)
  "→ (values kind data errors) for what an evaluation or a resumed request
gave: :VALUES (printed strings, plus the *ERROR-OUTPUT* text as ERRORS),
:DEBUGGER state, or :ABORTED reason."
  (cond ((typep result 'repl:debugger-state) (values :debugger result))
        ((not (typep result 'repl:eval-result)) (values :aborted (princ-to-string result)))
        ((repl:eval-result-aborted-p result) (values :aborted (repl:eval-result-reason result)))
        (t (let ((printed (first (repl:eval-result-values result))))
             (handler-case (let ((v (decode-printed printed)))
                             (if (and (consp v) (every #'stringp v))
                                 (values :values (rest v) (first v))
                                 (values :values (repl:eval-result-values result))))
               (error () (values :values (repl:eval-result-values result))))))))

(defun remaining (deadline)
  (max 1 (ceiling (- deadline (get-internal-real-time)) internal-time-units-per-second)))

(defun eval-form-text (session text deadline &key thread)
  "Evaluate the form in TEXT as a REPL request; THREAD (an id) runs it there,
else in a new request thread."
  (let ((conn (session-connection session)))
    (with-timeout-interrupts ()
      (classify-result
       (repl:repl-eval conn (form-request text (session-last-value-cap session)) :package "WORK" :thread thread
                                                                                 :timeout (remaining deadline))))))

(defun frame-op-unsupported (connection name)
  "The answer to frame operation NAME (a capability keyword) that CONNECTION's
image lacks: the reason from REPL-CAPABILITY-GAPS (Slynk's gaps,
cl-stack-micro#9)."
  (let ((reason (cdr (assoc name (repl:repl-capability-gaps connection)))))
    (format nil "; ~(~a~) is not supported in this image: ~a. The debugger level stays open: fix the cause, then invoke a restart, or abort and run the call again."
            name (or reason "its REPL backend refuses it"))))

(defun locals-eval-text (frame text)
  "A form that evaluates the form in TEXT with FRAME's locals bound to their
values, read and run in the debugger's thread. Copies, like CCL's own."
  (format nil "(cl:let ((#1=#:vars (cl:remove-duplicates
            (cl:loop for #2=#:l in (slynk-backend:frame-locals ~d)
                     for #3=#:name = (cl:getf #2# :name)
                     when (cl:and #3# (cl:symbolp #3#) (cl:not (cl:constantp #3#)))
                       collect (cl:list #3# (cl:list 'cl:quote (cl:getf #2# :value))))
            :key 'cl:car :from-end cl:t)))
  (cl:eval (cl:list* 'cl:let #1# (cl:list 'cl:declare (cl:cons 'cl:ignorable (cl:mapcar 'cl:car #1#)))
                     (cl:list (cl:read-from-string ~s)))))"
          frame text))

;;; Look-ups (cl-stack-micro#21)

(defun xref-entry-line (entry)
  "One line for ENTRY: its name, then where it is defined (file and line, or
file and character position), or why not."
  (let ((name (shorten (repl:xref-entry-name entry) 200))
        (l (repl:xref-entry-location entry)))
    (cond ((and (typep l 'repl:source-location) (repl:source-location-file l))
           (let ((file (repl:source-location-file l))
                 (line (repl:source-location-line l))
                 (position (repl:source-location-position l)))
             (cond (line (format nil "~a  ~a:~d" name file line))
                   (position (format nil "~a  ~a (char ~d)" name file position))
                   (t (format nil "~a  ~a" name file)))))
          ((and (typep l 'repl:source-location) (repl:source-location-error l))
           (format nil "~a  ; ~a" name (shorten (repl:source-location-error l) 200)))
          (t name))))

(defun lookup-text (connection name args)
  "The answer to look-up NAME (LOOKUP-COMMAND) on CONNECTION, names read in
WORK: one result per line, or a ; line."
  (flet ((entries (list none)
           (if list (format nil "~{~a~^~%~}" (mapcar #'xref-entry-line list)) none)))
    (handler-case
        (ecase name
          (:arglist
           (or (repl:repl-arglist connection (first args) :package "WORK")
               (format nil "; no function or macro named ~a" (first args))))
          (:find-definitions
           (entries (repl:repl-find-definitions connection (first args) :package "WORK")
                    (format nil "; no definitions of ~a" (first args))))
          (:xref
           (destructuring-bind (type target) args
             (if (stringp type)
                 (format nil "; xref type :~a is not one of ~{~s~^ ~}" type +xref-types+)
                 (entries (repl:repl-xref connection type target :package "WORK")
                          (format nil "; no ~(~s~) entries for ~a" type target))))))
      (repl:repl-remote-debugger-error (e)
        ;; the image's debugger was entered; repl-protocol aborted that level (#29)
        (format nil "; ~(~a~) failed in the image: ~a" name
                (shorten (princ-to-string (repl:repl-remote-error-reason e)) 300)))
      (repl:repl-not-supported ()
        (format nil "; ~(~a~) is not supported on ~a" name (lisp-implementation-type)))
      (repl:repl-remote-error (e) (format nil "; ~a" e)))))

(defun work-function-p (session name)
  "True when the model has defined the symbol named after NAME (a keyword)
in WORK as a function or macro: then its form is ordinary code."
  (image-call session (format nil "(cl:let ((#2=#:s (cl:find-symbol ~s \"WORK\"))) (cl:and #2# (cl:fboundp #2#) cl:t))"
                              (symbol-name name))))

(defun form-command (session form forms)
  "→ (values name args) when the harness runs FORM (of FORMS, the reply)
itself: a debugger operation while the debugger is open, or a look-up the
model has not defined in WORK. Else NIL."
  (multiple-value-bind (name args)
      (and (plusp (session-debug-depth session))
           (or (null (rest forms)) (not (integerp (form-value form))))
           (debugger-command form))
    (if name
        (values name args)
        (multiple-value-bind (name args) (lookup-command form)
          (when (and name (not (work-function-p session name)))
            (values name args))))))

;;; The per-language steps of a reply (README "WAT mode"): methods on SESSION
;;; are Lisp mode, on WAT-SESSION (src/wat.lisp) WAT mode.

(defgeneric reply-units (session code)
  (:documentation "Returns (values units problems): what CODE runs as, in order, each
with a FORM-TEXT; PROBLEMS are strings, and a reply with problems is not run.")
  (:method ((session session) code)
    (split-forms code)))

(defgeneric unit-command (session unit units)
  (:documentation "Returns (values name args) when the harness runs UNIT (of UNITS, the
reply) itself: a debugger operation or a look-up. Else NIL.")
  (:method ((session session) unit units)
    (form-command session unit units)))

(defgeneric eval-unit (session unit deadline)
  (:documentation "Run UNIT in the session. Returns (values kind data errors), as
CLASSIFY-RESULT does.")
  (:method ((session session) unit deadline)
    (eval-form-text session (form-text unit) deadline)))

(defgeneric value-text (session values)
  (:documentation "The => lines the model gets for VALUES, printed strings.")
  (:method ((session session) values)
    (value-lines values (session-last-value-cap session))))

(defgeneric abort-stops-reply-p (session)
  (:documentation "True when an aborted unit stops the rest of the reply.")
  (:method ((session session)) nil))

(defgeneric restart-value-hint (session)
  (:documentation "What the model replies with when a restart takes a value.")
  (:method ((session session)) "one Lisp form"))

(defgeneric debugger-text (session state depth)
  (:documentation "The debugger block for STATE at DEPTH pending levels.")
  (:method ((session session) state depth)
    (debugger-block state depth)))

(defgeneric lookup-answer (session name args)
  (:documentation "The answer to look-up NAME with ARGS: one result per line, or a ; line.")
  (:method ((session session) name args)
    (lookup-text (session-connection session) name args)))

;;; Restart values (cl-stack-micro#15, #25). A restart with required
;;; arguments and no :INTERACTIVE reader (HARNESS-ASKS-VALUE-P) is not invoked
;;; at once: the harness asks the model for the value, and the forms of its
;;; next reply go to the restart through REPL-INVOKE-RESTART :ARGUMENTS. Any
;;; other restart is invoked in a worker thread; a read its own code makes
;;; (its :INTERACTIVE reader: Slynk's INVOKE-NTH-RESTART asks through
;;; *QUERY-IO*) is answered with the model's next reply, as text.

(defparameter +cancel-answer+ "#.(cl:invoke-restart 'cl:abort)"
  "The answer that leaves a restart's read: read in the debugger's thread, it
invokes the innermost ABORT, Slynk's return to that debugger level.")

(defstruct (restart-call (:constructor make-restart-call (label timeout deadline)))
  "A restart being invoked in a worker thread."
  label
  timeout
  deadline
  (tries 0)
  (lock (bt2:make-lock :name "micro restart call"))
  (cv (bt2:make-condition-variable))
  (events '())
  (answer nil)
  (reading nil))

(defun restart-label (r)
  (format nil "~d ~a" (repl:restart-info-index r) (string-left-trim "*" (repl:restart-info-name r))))

(defun call-timeout-restart (call)
  "The REPL-TIMEOUT restart for CALL's request: wait while the model answers
a read or the reply's time is not up, else interrupt (three times at most)."
  (bt2:with-lock-held ((restart-call-lock call))
    (let ((now (get-internal-real-time)))
      (cond ((restart-call-reading call) 'repl:keep-waiting)
            ((< now (restart-call-deadline call)) 'repl:keep-waiting)
            ((< (restart-call-tries call) 3)
             (incf (restart-call-tries call))
             (setf (restart-call-deadline call)
                   (+ now (* (restart-call-timeout call) internal-time-units-per-second)))
             'repl:interrupt)
            (t 'repl:keep-waiting)))))

(defun start-restart-call (session index label deadline)
  "Invoke restart INDEX in a worker thread. → the RESTART-CALL."
  (let* ((conn (session-connection session))
         (call (make-restart-call label (remaining deadline) deadline)))
    (setf (session-restart-call session) call)
    (flet ((post (event)
             (bt2:with-lock-held ((restart-call-lock call))
               (setf (restart-call-events call) (append (restart-call-events call) (list event)))
               (bt2:condition-broadcast (restart-call-cv call)))))
      (bt2:make-thread
       (lambda ()
         (post (handler-case
                   (let ((repl:*repl-timeout* 1))
                     (handler-bind ((repl:repl-timeout
                                      (lambda (c)
                                        (declare (ignore c))
                                        (invoke-restart (call-timeout-restart call)))))
                       (cons :done (multiple-value-list
                                    (classify-result (repl:repl-invoke-restart conn index))))))
                 (error (e) (list :error e)))))
       :name "micro restart"))
    call))

(defun restart-call-read (session call prompt)
  "In the image's prompt thread: hand PROMPT to the model's next reply and
wait for it. → the answer text."
  (let ((conn (session-connection session)))
    (bt2:with-lock-held ((restart-call-lock call))
      (setf (restart-call-reading call) t
            (restart-call-answer call) nil
            (restart-call-events call) (append (restart-call-events call) (list (list :read prompt))))
      (bt2:condition-broadcast (restart-call-cv call))
      (loop until (or (restart-call-answer call) (not (repl:repl-connected-p conn)))
            do (bt2:condition-wait (restart-call-cv call) (restart-call-lock call) :timeout 1))
      (let ((answer (restart-call-answer call)))
        (setf (restart-call-reading call) nil
              (restart-call-answer call) nil)
        (if (stringp answer) answer +cancel-answer+)))))

(defun answer-restart-read (call text deadline)
  "Give TEXT to the read CALL waits on; blank TEXT leaves the restart."
  (bt2:with-lock-held ((restart-call-lock call))
    (setf (restart-call-answer call) (if (blank-string-p text) :cancel (trim-blank text))
          (restart-call-deadline call) deadline
          (restart-call-tries call) 0)
    (bt2:condition-broadcast (restart-call-cv call))))

(defun await-restart-call (session call)
  "→ (values kind data errors) once the restart's request returns, as
CLASSIFY-RESULT gives them; or :READ and the prompt line when the restart's
code reads (the model's next reply answers it)."
  (let ((event (bt2:with-lock-held ((restart-call-lock call))
                 (loop until (restart-call-events call)
                       do (bt2:condition-wait (restart-call-cv call) (restart-call-lock call) :timeout 0.5))
                 (pop (restart-call-events call)))))
    (ecase (first event)
      (:read
       (setf (session-pending-value session) (list :read (restart-call-label call) call))
       (values :read (format nil "; restart ~a asks: ~a" (restart-call-label call)
                             (trim-blank (second event)))))
      (:done
       (setf (session-restart-call session) nil)
       (values-list (rest event)))
      (:error
       (setf (session-restart-call session) nil)
       (error (second event))))))

(defun invoke-restart-by-number (session index deadline)
  "The model's reply was INDEX. A restart whose value the harness asks for
waits for the next reply; any other is invoked, its own reader asking through
the model. → like DEBUGGER-COMMAND-RESULT."
  (let* ((conn (session-connection session))
         (state (repl:repl-debugger-state conn))
         (r (and state (find index (repl:debugger-state-restarts state) :key #'repl:restart-info-index))))
    (cond ((null r)
           ;; out of range: repl-protocol says so
           (classify-result (repl:repl-invoke-restart conn index)))
          ((harness-asks-value-p r)
           (setf (session-pending-value session) (list :arguments (restart-label r) index))
           (values :text (format nil "; restart ~a takes a value: reply with ~a" (restart-label r)
                                 (restart-value-hint session))))
          (t (await-restart-call session (start-restart-call session index (restart-label r) deadline))))))

(defun supply-restart-value (session pending forms text deadline)
  "Give the reply (FORMS, its TEXT) to the restart PENDING waits on.
→ like DEBUGGER-COMMAND-RESULT."
  (setf (session-pending-value session) nil)
  (let ((conn (session-connection session)))
    (handler-case
        (ecase (first pending)
          (:arguments
           (let ((repl:*repl-timeout* (remaining deadline)))
             (with-timeout-interrupts ()
               (classify-result (repl:repl-invoke-restart conn (third pending)
                                                          :arguments (mapcar #'form-text forms)
                                                          :package "WORK")))))
          (:read
           (let ((call (third pending)))
             (answer-restart-read call text deadline)
             (await-restart-call session call))))
      (repl:repl-invalid-restart (e) (values :text (format nil "; ~a" e)))
      (repl:repl-not-in-debugger (e) (values :text (format nil "; ~a" e)))
      (repl:repl-remote-error (e) (values :text (format nil "; ~a" e))))))

(defun leave-restart-value (session &optional (pending (session-pending-value session)))
  "Drop PENDING: the restart is not invoked and its debugger level stays.
→ the note for the model, or NIL when nothing was pending."
  (when pending
    (setf (session-pending-value session) nil)
    (when (eq (first pending) :read)
      (let ((call (third pending)))
        (ignore-errors
          (loop repeat 5
                do (answer-restart-read call "" (+ (get-internal-real-time)
                                                   (* 10 internal-time-units-per-second)))
                while (eq (await-restart-call session call) :read)))
        (setf (session-pending-value session) nil)))
    (format nil "; restart ~a not invoked: the debugger level stays open" (second pending))))

(defun debugger-command-result (session name args deadline)
  "Run a debugger operation or a look-up (FORM-COMMAND). → (values kind data):
kind :TEXT (a string) for frame look-ups, :LOOKUP (a string for the model
alone) for look-ups, else what the resumed request gave."
  (let ((conn (session-connection session))
        (repl:*repl-timeout* (remaining deadline)))
    (handler-case
        (ecase name
          (:restart (invoke-restart-by-number session (first args) deadline))
          (:backtrace
           (values :text
                   (format nil "~{~a~^~%~}"
                           (loop for f in (repl:repl-backtrace conn :start (first args) :end (second args))
                                 collect (format nil "~d ~a" (repl:frame-info-index f)
                                                 (shorten (repl:frame-info-description f) 200))))))
          (:frame-locals
           (let ((locals (repl:repl-frame-locals conn (first args))))
             (values :text
                     (if locals
                         (format nil "~{~a~^~%~}"
                                 (loop for l in locals
                                       collect (format nil "~a = ~a" (repl:frame-local-name l)
                                                       (shorten (princ-to-string (repl:frame-local-value l)) 300))))
                         "; no locals"))))
          (:eval-in-frame
           (if (repl:repl-capability-p conn :eval-in-frame)
               (let ((v (repl:repl-eval-in-frame conn (first args) (second args) :package "WORK")))
                 (typecase v
                   ;; code that resumed the thread: what the interrupted request returned
                   ((or repl:debugger-state repl:eval-result) (classify-result v))
                   (t (values :text (format nil "=> ~a" (cap-text (princ-to-string v) (session-last-value-cap session)))))))
               ;; the image's own lacks or breaks it (repl-capability-gaps): a request in
               ;; the debugger's thread with the frame's locals bound
               (eval-form-text session (locals-eval-text (first args) (second args)) deadline
                               :thread (repl:debugger-state-thread (repl:repl-debugger-state conn)))))
          (:restart-frame
           (if (repl:repl-capability-p conn :restart-frame)
               (with-timeout-interrupts ()
                 (classify-result (repl:repl-restart-frame conn (first args))))
               (values :text (frame-op-unsupported conn name))))
          (:return-from-frame
           (if (repl:repl-capability-p conn :return-from-frame)
               (with-timeout-interrupts ()
                 (classify-result (repl:repl-return-from-frame conn (first args) (second args))))
               (values :text (frame-op-unsupported conn name))))
          ((:arglist :xref :find-definitions :describe :documentation :apropos)
           ;; a look-up that fails in the image's debugger comes back as a ; line, the
           ;; level already aborted by repl-protocol (#29)
           (values :lookup (cap-text (lookup-answer session name args) (session-last-value-cap session)))))
      (repl:repl-invalid-restart (e) (values :text (format nil "; ~a" e)))
      (repl:repl-not-in-debugger (e) (values :text (format nil "; ~a" e)))
      (repl:repl-remote-error (e) (values :text (format nil "; ~a" e))))))

(defun eval-reply (session code &key (timeout (session-last-timeout session)) answer)
  "Evaluate the forms of CODE. → (values model-text display-text): the output
for the model (printed output included, capped) and for the user (printed
output left out: they saw it live). Compiler and warning text goes to both:
it is REPL feedback.
ANSWER, a pending restart value (SESSION-PENDING-VALUE): CODE is that value,
given to the restart instead of evaluated at top level."
  (let ((model '()) (display '()))
    (flet ((emit (text &key printed)
             (unless (blank-string-p text)
               (push text model)
               (unless printed (push text display)))))
      (dolist (n (take-notes session)) (emit n))
      (multiple-value-bind (forms problems) (reply-units session code)
        (when problems
          (dolist (p problems) (emit (format nil "; ~a" p)))
          (emit "; the reply was not run")
          (when answer (emit (leave-restart-value session answer)))
          (return-from eval-reply (values (format nil "~{~a~^~%~}" (reverse model))
                                          (format nil "~{~a~^~%~}" (reverse display)))))
        (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second)))
              (printed (make-string-output-stream)))
          (with-evaluation (session)
            (flet ((report (kind data errors rest)
                     ;; emit one result; true when the reply stops here
                     (let ((out (take-capture session)))
                       (write-string out printed)
                       (emit (cap-middle out (session-last-output-cap session)) :printed t))
                     (when (stringp errors)
                       (emit (cap-middle (string-right-trim '(#\Newline #\Space) errors) (session-last-output-cap session))))
                     (ecase kind
                       (:values (emit (value-text session data)) nil)
                       (:text (emit data) nil)
                       (:lookup (emit data :printed t) nil)
                       (:aborted
                        (emit (format nil "; aborted~@[: ~a~]" data))
                        (when (abort-stops-reply-p session)
                          (when rest
                            (emit (format nil "; ~d form~:p after it not run" (length rest))))
                          t))
                       (:read
                        (emit data)
                        (emit "; your next reply is the answer")
                        (when rest
                          (emit (format nil "; ~d form~:p after it not run" (length rest))))
                        t)
                       (:debugger
                        (let ((depth (session-debug-depth session)))
                          (progn
                            (setf (session-last-debugger session) data)
                            (emit (debugger-text session data depth)))
                          (when rest
                            (emit (format nil "; ~d form~:p after it not run" (length rest))))
                          (when (> depth *max-debug-depth*)
                            (abort-debugger-levels session)
                            (emit (format nil "; ~d debugger levels is over the cap of ~d: aborted to top level"
                                          depth *max-debug-depth*))))
                        t))))
              (if answer
                  (progn
                    (start-capture session)
                    (multiple-value-bind (kind data errors)
                        (supply-restart-value session answer forms code deadline)
                      (report kind data errors nil)))
                  (loop for (form . rest) on forms
                        do (start-capture session)
                           (multiple-value-bind (kind data errors)
                               (multiple-value-bind (name args) (unit-command session form forms)
                                 (if name
                                     (debugger-command-result session name args deadline)
                                     (eval-unit session form deadline)))
                             (when (report kind data errors rest)
                               (return))))))))))
    (values (format nil "~{~a~^~%~}" (reverse model))
            (format nil "~{~a~^~%~}" (reverse display)))))

(defun take-inputs (session)
  (bt:with-lock-held ((session-lock session))
    (prog1 (reverse (session-inputs session))
      (setf (session-inputs session) '()))))

(defun finish-evaluation (session code model-text display-text &key usage seconds)
  "Append the input answers and the output record, with the meter. The
thinking drop count is on the user's meter only: words about the model's
reasoning in a user turn can get a Claude call refused."
  (declare (ignore code))
  (flet ((meter (&optional dropped)
           (meter-line :usage usage
                       :window (and usage (session-model session)
                                    (model-window-cached session))
                       :cost (and (session-cost-known session) (session-cost session))
                       :seconds seconds
                       :heap (image-heap session)
                       :depth (session-debug-depth session)
                       :dropped dropped)))
    (let* ((meter (meter))
           (user-meter (meter (and usage (session-dropped session))))
           (output (if (blank-string-p model-text) meter (format nil "~a~%~a" model-text meter)))
           (shown (if (blank-string-p display-text)
                      user-meter
                      (format nil "~a~%~a" display-text user-meter))))
      (append-records session (append (mapcar (lambda (a) (make-record :input a)) (take-inputs session))
                                      (list (make-record :output output)))
                      :answers t)
      (show session :output shown)
      output)))

(defvar *windows* (tg:make-weak-hash-table :test 'eq :weakness :key)
  "Model → context window (or :unknown), looked up once.")

(defun model-window-cached (session)
  (let* ((model (session-model session))
         (w (gethash model *windows*)))
    (when (null w)
      (setf w (or (model-window model) :unknown)
            (gethash model *windows*) w))
    (and (integerp w) w)))

(defun run-step (session)
  "One model call and its evaluation. → :DONE when the reply had no forms,
else :CONTINUE.
The model's thinking goes into the code record as ;;@think blocks, and the
provider's item into *THINKING*; requests are rebuilt from both
(src/thinking.lisp), so Claude gets its signed blocks back and never the
summary as assistant text (that got the next call refused)."
  (let ((t0 (get-internal-real-time))
        (model (session-model session)))
    (multiple-value-bind (system records timeout store) (read-state session)
      (multiple-value-bind (text thinking usage dropped)
          (call-model model (history-turns system records store model))
        (let ((cost (usage-cost model usage)))
          (when cost
            (incf (session-cost session) cost)
            (setf (session-cost-known session) t)))
        (note-dropped session dropped)
        (let* ((body (reply-code text nil))
               (blocks (and thinking (not (blank-string-p body))
                            (store-thinking session thinking)))
               (code (tagged-code blocks body))
               (shown (if blocks
                          code
                          (reply-code text (thinking-text thinking)))))
          (when (and thinking (null blocks))
            (log-comment session (thinking-text thinking)))
          (multiple-value-bind (forms problems) (reply-units session body)
            (cond
              ((and (null forms) (null problems))
               ;; an empty reply leaves a restart that waits for a value
               (let ((left (leave-restart-value session)))
                 (when left (note session "~a" left)))
               (unless (blank-string-p body)
                 (append-records session (list (make-record :code code))))
               (unless (blank-string-p shown)
                 (show session :code shown))
               :done)
              (t
               (append-records session (list (make-record :code code))
                               :restart (first (session-pending-value session)))
               (show session :code shown)
               (multiple-value-bind (model-text display-text)
                   (eval-reply session body :timeout timeout :answer (session-pending-value session))
                 (finish-evaluation session code model-text display-text
                                    :usage usage
                                    :seconds (/ (- (get-internal-real-time) t0)
                                                internal-time-units-per-second)))
               :continue))))))))

(defun run-prompt (session text)
  "Record TEXT as input, then run the model until a reply has no forms.
→ :DONE; :DEBUGGER when the turn ended with the debugger still open;
:MAX-STEPS when *MAX-STEPS* model calls were not enough. A model call that
gives no usable reply signals MODEL-REPLY-ERROR (logged first)."
  (append-records session (list (make-record :input text)))
  (flet ((stop-note (fmt &rest args)
           (let ((line (apply #'format nil fmt args)))
             (log-comment session line)
             (show session :note line))))
    (let ((result (unwind-protect
                       (handler-bind ((model-reply-error
                                        (lambda (e) (stop-note "; model call failed: ~a" e))))
                         (loop for step from 1 to *max-steps*
                               do (show session :step (format nil "· step ~d" step))
                               when (eq (run-step session) :done) return :done
                               finally (progn
                                         (note session "; the turn stopped after ~d model calls" *max-steps*)
                                         (stop-note "; the turn stopped after ~d model calls" *max-steps*)
                                         (return :max-steps))))
                       ;; a turn that stops (step cap, failed call) leaves a pending restart value
                       (let ((left (leave-restart-value session)))
                         (when left (note session "~a" left))))))
      (when (and (eq result :done) (plusp (session-debug-depth session)))
        (stop-note "; the turn ended with the debugger open (level ~d)" (session-debug-depth session))
        (setf result :debugger))
      (when (and (eq result :done) (session-save-p session))
        (save-when-idle session))
      result)))

(defun run-user-code (session code)
  "Send CODE (a ! line) straight to the image: recorded as code + output, no
model turn. Works in the debugger too. → the output text."
  (let ((t0 (get-internal-real-time)))
    (read-state session)
    (append-records session (list (make-record :code code)))
    (multiple-value-bind (model-text display-text) (eval-reply session code)
      (finish-evaluation session code model-text display-text
                         :seconds (/ (- (get-internal-real-time) t0) internal-time-units-per-second)))))

(defun image-eval (session code)
  "Evaluate CODE as the user would with a ! line; returns the output text."
  (run-user-code session code))
