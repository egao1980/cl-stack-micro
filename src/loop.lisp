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

(defun follow-resumed (session thunk deadline)
  "Run THUNK (a restart-frame or return-from-frame) on the innermost level,
then collect what the interrupted request returns next."
  ;; repl-protocol#25: these two report an abort and drop the resumed
  ;; request's outcome, so the harness waits on that request itself.
  (let* ((conn (session-connection session))
         (state (repl:repl-debugger-state conn))
         (request (and state (repl:debugger-state-request-id state)))
         (serial (bt2:with-lock-held ((repl-protocol::wire-lock conn))
                   (repl-protocol::wire-debug-serial conn))))
    (unless request
      (return-from follow-resumed (values :aborted "no request to follow")))
    (handler-case (funcall thunk)
      (repl:repl-remote-error () nil))
    (multiple-value-bind (status value)
        (with-timeout-interrupts ()
          (repl-protocol::wire-await conn request :timeout (remaining deadline) :serial serial))
      (let ((parser (or (gethash request (repl-protocol::connection-parsers conn))
                        #'repl-protocol::parse-eval-values)))
        (unless (eq status :debug)
          (remhash request (repl-protocol::connection-parsers conn)))
        (classify-result (repl-protocol::result-from conn status value parser))))))

(defparameter +frame-resume+ #+(or ecl abcl ccl) nil #-(or ecl abcl ccl) t
  "Whether Slynk can restart or return from a frame on this Lisp: not on ECL,
ABCL (no backend support) or CCL (%APPLY-IN-FRAME broken), cl-stack-micro#9.")

(defparameter +eval-in-frame+ #+(or ecl abcl) :locals #-(or ecl abcl) :slynk
  "How eval-in-frame runs: :SLYNK, Slynk's own; :LOCALS, a request in the
debugger's thread with the frame's locals bound to their values. Slynk's ABCL
backend has none, its ECL one crashes (cl-stack-micro#9).")

(defun frame-op-unsupported (name)
  (format nil "; ~(~a~) is not supported on ~a (Slynk, cl-stack-micro#9). The debugger level stays open: fix the cause, then invoke a restart, or abort and run the call again."
          name (lisp-implementation-type)))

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

(defun debugger-command-result (session name args deadline)
  "Run a debugger operation. → (values kind data): kind :TEXT (a string) for
look-ups, else what the resumed request gave."
  (let ((conn (session-connection session))
        (repl:*repl-timeout* (remaining deadline)))
    (handler-case
        (ecase name
          (:restart
           (with-timeout-interrupts ()
             (classify-result (repl:repl-invoke-restart conn (first args)))))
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
           (if (eq +eval-in-frame+ :locals)
               (eval-form-text session (locals-eval-text (first args) (second args)) deadline
                               :thread (repl:debugger-state-thread (repl:repl-debugger-state conn)))
               (let ((v (repl:repl-eval-in-frame conn (first args) (second args) :package "WORK")))
                 (if (typep v 'repl:debugger-state)
                     (values :debugger v)
                     (values :text (format nil "=> ~a" (cap-text (princ-to-string v) (session-last-value-cap session))))))))
          (:restart-frame
           (if +frame-resume+
               (follow-resumed session (lambda () (repl:repl-restart-frame conn (first args))) deadline)
               (values :text (frame-op-unsupported name))))
          (:return-from-frame
           (if +frame-resume+
               (follow-resumed session (lambda () (repl:repl-return-from-frame conn (first args) (second args)))
                               deadline)
               (values :text (frame-op-unsupported name)))))
      (repl:repl-invalid-restart (e) (values :text (format nil "; ~a" e)))
      (repl:repl-not-in-debugger (e) (values :text (format nil "; ~a" e)))
      (repl:repl-remote-error (e) (values :text (format nil "; ~a" e))))))

(defun eval-reply (session code &key (timeout (session-last-timeout session)))
  "Evaluate the forms of CODE. → (values model-text display-text): the output
for the model (printed output included, capped) and for the user (printed
output left out: they saw it live). Compiler and warning text goes to both:
it is REPL feedback."
  (let ((model '()) (display '()))
    (flet ((emit (text &key printed)
             (unless (blank-string-p text)
               (push text model)
               (unless printed (push text display)))))
      (dolist (n (take-notes session)) (emit n))
      (multiple-value-bind (forms problems) (split-forms code)
        (when problems
          (dolist (p problems) (emit (format nil "; ~a" p)))
          (emit "; the reply was not run")
          (return-from eval-reply (values (format nil "~{~a~^~%~}" (reverse model))
                                          (format nil "~{~a~^~%~}" (reverse display)))))
        (let ((deadline (+ (get-internal-real-time) (* timeout internal-time-units-per-second)))
              (printed (make-string-output-stream)))
          (with-evaluation (session)
            (loop for (form . rest) on forms
                  do (start-capture session)
                     (multiple-value-bind (kind data errors)
                         (multiple-value-bind (name args)
                             (and (plusp (session-debug-depth session))
                                  (or (null (rest forms)) (not (integerp (form-value form))))
                                  (debugger-command form))
                           (if name
                               (debugger-command-result session name args deadline)
                               (eval-form-text session (form-text form) deadline)))
                       (let ((out (take-capture session)))
                         (write-string out printed)
                         (emit (cap-middle out (session-last-output-cap session)) :printed t))
                       (when (stringp errors)
                         (emit (cap-middle (string-right-trim '(#\Newline #\Space) errors) (session-last-output-cap session))))
                       (ecase kind
                         (:values (emit (value-lines data (session-last-value-cap session))))
                         (:text (emit data))
                         (:aborted (emit (format nil "; aborted~@[: ~a~]" data)))
                         (:debugger
                          (let ((depth (session-debug-depth session)))
                            (emit (debugger-block data depth))
                            (when rest
                              (emit (format nil "; ~d form~:p after it not run" (length rest))))
                            (when (> depth *max-debug-depth*)
                              (abort-debugger-levels session)
                              (emit (format nil "; ~d debugger levels is over the cap of ~d: aborted to top level"
                                            depth *max-debug-depth*)))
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
                                      (list (make-record :output output))))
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
            (log-comment session (comment-lines (thinking-text thinking))))
          (multiple-value-bind (forms problems) (split-forms body)
            (cond
              ((and (null forms) (null problems))
               (unless (blank-string-p body)
                 (append-records session (list (make-record :code code))))
               (unless (blank-string-p shown)
                 (show session :code shown))
               :done)
              (t
               (append-records session (list (make-record :code code)))
               (show session :code shown)
               (multiple-value-bind (model-text display-text) (eval-reply session body :timeout timeout)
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
    (let ((result (handler-bind ((model-reply-error
                                   (lambda (e) (stop-note "; model call failed: ~a" e))))
                    (loop for step from 1 to *max-steps*
                          do (show session :step (format nil "· step ~d" step))
                          when (eq (run-step session) :done) return :done
                          finally (progn
                                    (note session "; the turn stopped after ~d model calls" *max-steps*)
                                    (stop-note "; the turn stopped after ~d model calls" *max-steps*)
                                    (return :max-steps))))))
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
