(in-package #:cl-stack-micro)

;;; The image: an SBCL with Slynk, spawned through repl-protocol. The harness
;;; sends forms as strings and reads back only strings it parses with
;;; repl-protocol's wire reader (no #., nothing interned).

(defun lisp-string (text)
  "TEXT as a Lisp string literal."
  (repl:wire-form-string text))

(defun decode-printed (printed)
  "Data from PRINTED, the prin1 of a string that holds the prin1 of the data
(what the harness's own image forms return)."
  (let ((inner (repl:read-wire-form printed)))
    (unless (stringp inner)
      (error 'micro-error :message (format nil "image sent ~s, not a string" printed)))
    (repl:read-wire-form inner)))

(defun standard-print-form (form-text)
  "A form that returns FORM-TEXT's value printed with standard syntax, as a
string (so the image's printer settings never change what the harness reads)."
  (format nil "(cl:let ((#1=#:value ~a)) (cl:with-standard-io-syntax (cl:let ((cl:*print-readably* cl:nil)) (cl:prin1-to-string #1#))))"
          form-text))

(defun image-call (session form-text &key (timeout 60))
  "Evaluate FORM-TEXT (a harness form, in WORK) and return its value, read
with the wire reader. A debugger or an abort signals MICRO-ERROR."
  (let ((r (repl:repl-eval (session-connection session) (standard-print-form form-text)
                           :package "WORK" :timeout timeout)))
    (cond ((typep r 'repl:debugger-state)
           (abort-debugger-levels session)
           (error 'micro-error :message (format nil "harness form entered the debugger: ~a"
                                                (repl:debugger-state-condition r))))
          ((repl:eval-result-aborted-p r)
           (error 'micro-error :message (format nil "harness form aborted: ~a"
                                                (repl:eval-result-reason r))))
          (t (decode-printed (first (repl:eval-result-values r)))))))

;;; Start and bootstrap

(defun bootstrap-form (system-prompt)
  "Forms that make a new image ready: package WORK and its variables, and
bounded CL print variables. Slynk's printer (eval-in-frame) is made to follow
the image's print variables; long strings are cut by *VALUE-CAP* instead.
CCL binds the print variables afresh in every thread, so there each Slynk
worker starts with the bounded values and a SETF lasts for its form."
  (format nil "(cl:defpackage \"WORK\" (:use \"COMMON-LISP\"))
(cl:defconstant work::+system+ ~a)
(cl:defvar work::*system* work::+system+)
(cl:defvar work::*history* cl:nil)
(cl:defvar work::*thinking* cl:nil)
(cl:defvar work::*timeout* ~d)
(cl:defvar work::*value-cap* ~d)
(cl:defvar work::*output-cap* ~d)
(cl:setf cl:*print-length* 100 cl:*print-level* 8 cl:*print-circle* cl:t)
#+ccl (cl:setf slynk:*default-worker-thread-bindings*
               (cl:append '((cl:*print-length* . 100) (cl:*print-level* . 8) (cl:*print-circle* . cl:t))
                          slynk:*default-worker-thread-bindings*))
(cl:setf slynk:*slynk-pprint-bindings*
         (cl:cons (cl:cons 'slynk:*string-elision-length* cl:nil)
                  (cl:remove-if (cl:lambda (b)
                                  (cl:member (cl:car b) '(cl:*print-length* cl:*print-level* cl:*print-circle*
                                                          slynk:*string-elision-length*)))
                                slynk:*slynk-pprint-bindings*)))
t"
          (lisp-string system-prompt) +default-timeout+ +default-value-cap+ +default-output-cap+))

(defparameter +listener-form+
  "(cl:let* ((c slynk::*emacs-connection*)
       (out (slynk-backend:make-output-stream
             (cl:lambda (s)
               (cl:let ((slynk::*emacs-connection* c) (slynk::*send-counter* 0))
                 (slynk::send-to-emacs (cl:list :write-string s))))))
       (in (slynk-backend:make-input-stream
            (cl:lambda ()
              (cl:let ((a (slynk::read-from-minibuffer-in-emacs \"\")))
                (cl:if a
                       (cl:concatenate 'cl:string a (cl:string #\\Newline))
                       (cl:error 'cl:end-of-file :stream cl:*standard-input*)))))))
  (slynk-backend:make-auto-flush-thread out)
  (cl:make-instance 'slynk::listener :out out :in in)
  t)"
  "Run once per connection: a Slynk listener whose output goes to the client
as :write-string events (live output) and whose input asks the client
(:read-from-minibuffer). Worker threads take its streams.")

(defun handle-event (session kind data)
  "repl-protocol event listener: printed output goes to the capture and the
user. During an evaluation the user gets the first DISPLAY-CAP characters of
each form's output; the rest is held back, its last part kept for the end of
the form (FLUSH-DISPLAY)."
  (when (eq kind :output)
    (let ((text data) (shown data))
      (bt:with-lock-held ((session-lock session))
        (when (session-capture session)
          (write-string text (session-capture session))
          (let ((cap (session-display-cap session)))
            (when cap
              (let* ((room (min (length text) (max 0 (- cap (session-display-shown session)))))
                     (held (subseq text room)))
                (setf shown (subseq text 0 room))
                (when (plusp room)
                  (incf (session-display-shown session) room)
                  (setf (session-display-open-line session) (char/= #\Newline (char shown (1- room)))))
                (when (plusp (length held))
                  (incf (session-display-hidden session) (length held))
                  (let ((tail (concatenate 'string (session-display-tail session) held))
                        (keep (display-tail-size cap)))
                    (setf (session-display-tail session)
                          (if (> (length tail) keep) (subseq tail (- (length tail) keep)) tail)))))))))
      (let ((hook (session-output-hook session)))
        (when (and hook (plusp (length shown))) (funcall hook shown))))))

(defun display-tail-size (cap)
  "Characters of held-back output shown at the end of a form."
  (floor cap 5))

(defun reset-display (session)
  (setf (session-display-shown session) 0
        (session-display-hidden session) 0
        (session-display-tail session) ""
        (session-display-open-line session) nil))

(defun flush-display (session)
  "After a form: when output was held back, the shown part's last line ends,
a note with the count of what the user does not see, then the last part of
it from a line start. Starts the next form's count."
  (multiple-value-bind (hidden tail open-line)
      (bt:with-lock-held ((session-lock session))
        (multiple-value-prog1 (values (session-display-hidden session) (session-display-tail session)
                                      (session-display-open-line session))
          (reset-display session)))
    (when (plusp hidden)
      (let* ((nl (and (< (length tail) hidden) (position #\Newline tail)))
             (tail (if nl (subseq tail (1+ nl)) tail))
             (cut (- hidden (length tail)))
             (hook (session-output-hook session)))
        (when (and hook open-line)
          (funcall hook (string #\Newline)))
        (when (plusp cut)
          (show session :note (format nil "; … ~d characters of printed output not shown …" cut)))
        (when (and hook (plusp (length tail)))
          (funcall hook tail))))))

(defun answer-prompt (session kind prompt)
  "Answer a question from the image. A read with a prompt while a restart is
being invoked is the restart's own (Slynk's INVOKE-NTH-RESTART asks through
*QUERY-IO*): the model answers it in its next reply. Any other read, such as
(read-line), whose listener prompt is empty, goes to the session's input hook;
while a replay runs it gets the next recorded answer instead (NIL, end of
file, when they run out)."
  (flet ((reply (answer)
           (if (eq kind :y-or-n-p)
               (and answer (member (trim-blank answer) '("y" "yes") :test #'string-equal) t)
               answer)))
    (let ((call (session-restart-call session)))
      (cond ((and call (eq kind :read-from-minibuffer) (not (blank-string-p prompt)))
             ;; in a replay too: the next logged reply (:RESTART-ANSWER) answers it
             (restart-call-read session call prompt))
            ((session-replaying session)
             (reply (bt:with-lock-held ((session-lock session))
                      (pop (session-replay-answers session)))))
            (t
             (let* ((hook (session-input-hook session))
                    (answer (and hook (funcall hook (or prompt "")))))
               (when answer
                 (bt:with-lock-held ((session-lock session))
                   (push answer (session-inputs session))))
               (reply answer)))))))

(defun image-command (session)
  (or (session-command session) repl:*default-image-command*))

(defun connect-image (session connection)
  "Hook CONNECTION to SESSION and give it a listener."
  (setf (session-connection session) connection)
  (setf (repl:repl-event-listener connection)
        (lambda (kind data) (handle-event session kind data)))
  (setf (repl:wire-prompt-function connection)
        (lambda (kind thread tag prompt)
          (declare (ignore thread tag))
          (answer-prompt session kind prompt)))
  (let ((r (repl:repl-eval connection +listener-form+ :package "COMMON-LISP-USER")))
    (unless (and (typep r 'repl:eval-result) (not (repl:eval-result-aborted-p r)))
      (error 'image-start-error :message "the image refused the listener form")))
  connection)

(defun spawn-image (session &key command)
  (unless process-protocol:*process-backend*
    (process-backend-uiop:use-uiop-process-backend))
  (let* ((cwd (session-cwd session))
         ;; :directory only when it differs: a child chdir fails at random
         ;; with EFAULT on macOS (process-backend-uiop#22)
         (directory (and cwd
                         (not (equal (uiop:native-namestring (uiop:ensure-directory-pathname cwd))
                                     (uiop:native-namestring (uiop:getcwd))))
                         cwd)))
    (handler-case
        (repl:repl-spawn (repl-backend-slynk:make-slynk-backend)
                         :command (or command (image-command session))
                         :directory directory)
      (repl:repl-connection-error (e)
        (error 'image-start-error :message "could not start the image" :cause e)))))

(defgeneric start-image (session)
  (:documentation "Start a fresh image (a wasm session in WAT mode) for SESSION and make it
ready.")
  (:method ((session session))
    (connect-image session (spawn-image session))
    (let ((r (repl:repl-eval (session-connection session)
                             (bootstrap-form (session-system-prompt session))
                             :package "COMMON-LISP-USER")))
      (unless (and (typep r 'repl:eval-result) (not (repl:eval-result-aborted-p r)))
        (error 'image-start-error :message "the image refused the bootstrap forms")))
    (setf (session-last-system session) (session-system-prompt session)
          (session-last-history session) '()
          (session-last-thinking session) '()
          (session-last-timeout session) +default-timeout+
          (session-last-value-cap session) +default-value-cap+
          (session-last-output-cap session) +default-output-cap+)
    session))

(defun stop-image (session)
  (let ((conn (session-connection session)))
    (when conn
      (ignore-errors (repl:repl-disconnect conn :kill t))
      (setf (session-connection session) nil))))

;;; State: *system*, *history*, *timeout*

(defparameter +state-form+
  "(cl:list
 (cl:if (cl:and (cl:boundp 'work::*system*) (cl:stringp work::*system*)) work::*system* :bad)
 (cl:handler-case
     (cl:let ((h (cl:and (cl:boundp 'work::*history*) work::*history*)))
       (cl:if (cl:and (cl:boundp 'work::*history*)
                      (cl:listp h) (cl:list-length h)
                      (cl:every (cl:lambda (r)
                                  (cl:and (cl:consp r) (cl:symbolp (cl:car r)) (cl:car r)
                                          (cl:member (cl:symbol-name (cl:car r)) '(\"INPUT\" \"CODE\" \"OUTPUT\")
                                                     :test #'cl:string=)
                                          (cl:stringp (cl:cdr r))))
                                h))
              (cl:mapcar (cl:lambda (r) (cl:list (cl:symbol-name (cl:car r)) (cl:cdr r))) h)
              :bad))
   (cl:error () :bad))
 (cl:if (cl:and (cl:boundp 'work::*timeout*) (cl:realp work::*timeout*) (cl:plusp work::*timeout*))
        (cl:ceiling (cl:* 1000 work::*timeout*))
        :bad)
 (cl:handler-case
     (cl:if (cl:boundp 'work::*thinking*)
            (cl:flet ((plistp (p)
                        (cl:and (cl:listp p) (cl:list-length p) (cl:evenp (cl:length p))
                                (cl:loop for (k v) on p by #'cl:cddr
                                         always (cl:and (cl:keywordp k)
                                                        (cl:typep v '(cl:or cl:string cl:keyword
                                                                      cl:null cl:integer)))))))
              (cl:let ((s work::*thinking*))
                (cl:if (cl:and (cl:listp s) (cl:list-length s)
                               (cl:every (cl:lambda (e)
                                           (cl:and (cl:consp e) (cl:typep (cl:car e) '(cl:integer 1))
                                                   (cl:listp (cl:cdr e)) (cl:list-length (cl:cdr e))
                                                   (cl:evenp (cl:length (cl:cdr e)))
                                                   (cl:stringp (cl:getf (cl:cdr e) :provider))
                                                   (cl:stringp (cl:getf (cl:cdr e) :model))
                                                   (plistp (cl:getf (cl:cdr e) :item))
                                                   (cl:keywordp (cl:getf (cl:getf (cl:cdr e) :item) :type))))
                                         s))
                       (cl:mapcar (cl:lambda (e)
                                    (cl:list* (cl:car e)
                                              :provider (cl:getf (cl:cdr e) :provider)
                                              :model (cl:getf (cl:cdr e) :model)
                                              :item (cl:list (cl:getf (cl:cdr e) :item))))
                                  s)
                       :bad)))
            cl:nil)
   (cl:error () :bad))
 (cl:if (cl:and (cl:boundp 'work::*value-cap*) (cl:typep work::*value-cap* '(cl:integer 1)))
        work::*value-cap* :bad)
 (cl:if (cl:and (cl:boundp 'work::*output-cap*) (cl:typep work::*output-cap* '(cl:integer 1)))
        work::*output-cap* :bad))"
  "Harness form: the six state variables, each :BAD when its shape is
wrong; history records come as (kind-name value), thinking entries as
(id :provider p :model m :item state), the caps as positive integers.")

(defun records-form (records)
  "Form text for a list of WORK records."
  (format nil "(cl:list~{ ~a~})"
          (loop for r in records
                collect (format nil "(cl:cons 'work::~a ~a)"
                                (symbol-name (record-kind r)) (lisp-string (record-value r))))))

(defun thinking-form (entries)
  "Form text for a list of *THINKING* entries (integers, strings, keywords)."
  (with-standard-io-syntax
      (let ((*print-readably* t))
        (format nil "(cl:quote ~s)" entries))))

(defun put-back-cap (session name good)
  "Set WORK's NAME to GOOD again, with a note. DEFPARAMETER: a core saved
before the caps existed has no such variable."
  (image-call session (format nil "(cl:defparameter work::~a ~d)" name good))
  (note session "; ~(~a~) had a bad shape: put back ~d" name good))

(defgeneric read-state (session)
  (:documentation "Returns (values system records timeout-seconds thinking): the session
state at the start of a reply; the caps go to the session. A bad shape gives
the last good value, which is put back, with a note."))

(defmethod read-state ((session session))
  (destructuring-bind (system history timeout thinking value-cap output-cap)
      (image-call session +state-form+)
    (if (stringp system)
        (setf (session-last-system session) system)
        (progn
          (image-call session (format nil "(cl:setf work::*system* ~a)"
                                      (lisp-string (session-last-system session))))
          (note session "; *system* had a bad shape: put back the last good value")))
    (if (listp history)
        (setf (session-last-history session)
              (loop for (name value) in history
                    collect (make-record (kind-from-name name) value)))
        (progn
          (image-call session (format nil "(cl:setf work::*history* ~a)"
                                      (records-form (session-last-history session))))
          (note session "; *history* had a bad shape: put back the last good value (~d records)"
                (length (session-last-history session)))))
    (if (integerp timeout)
        (setf (session-last-timeout session) (/ timeout 1000))
        (progn
          (image-call session (format nil "(cl:setf work::*timeout* ~a)"
                                      (session-last-timeout session)))
          (note session "; *timeout* had a bad shape: put back ~a" (session-last-timeout session))))
    (if (listp thinking)
        (setf (session-last-thinking session) thinking)
        (progn
          (image-call session (format nil "(cl:defparameter work::*thinking* ~a)"
                                      (thinking-form (session-last-thinking session))))
          (note session "; *thinking* had a bad shape: put back the last good value (~d entries)"
                (length (session-last-thinking session)))))
    (if (integerp value-cap)
        (setf (session-last-value-cap session) value-cap)
        (put-back-cap session "*VALUE-CAP*" (session-last-value-cap session)))
    (if (integerp output-cap)
        (setf (session-last-output-cap session) output-cap)
        (put-back-cap session "*OUTPUT-CAP*" (session-last-output-cap session)))
    (values (session-last-system session)
            (session-last-history session)
            (session-last-timeout session)
            (session-last-thinking session))))

(defgeneric store-records (session records)
  (:documentation "Append RECORDS (non-empty) to the session's *history*."))

(defun append-records (session records &key (log t) answers restart)
  "Append RECORDS to the session's *history* (STORE-RECORDS) and, when LOG,
the log. Log marks: a code record gets :DEBUGGER n for the level it is
evaluated at, an output record for the level the evaluation left; with
ANSWERS true the input records are (read-line) answers (:ANSWER T). RESTART,
the kind of a pending restart value (:ARGUMENTS or :READ) the code record
answers, marks it :RESTART-VALUE T or :RESTART-ANSWER T."
  (when records
    (when log
      (let ((depth (session-debug-depth session)))
        (dolist (r records)
          (log-record session r
                      (case (record-kind r)
                        (:code (append (and (plusp depth) (list :debugger depth))
                                       (case restart
                                         (:arguments (list :restart-value t))
                                         (:read (list :restart-answer t)))))
                        (:output (and (plusp depth) (list :debugger depth)))
                        (:input (and answers (list :answer t))))))))
    (store-records session records)))

(defmethod store-records ((session session) records)
  "The image's *history*. When it has a bad shape, the last good value plus
RECORDS goes back, with a note."
  (let ((ok (image-call session
                        (format nil "(cl:let ((h work::*history*) (new ~a))
  (cl:handler-case
      (cl:if (cl:and (cl:listp h) (cl:list-length h))
             (cl:progn (cl:setf work::*history* (cl:append h new)) :ok)
             :bad)
    (cl:error () :bad)))"
                                (records-form records)))))
    (if (eq ok :ok)
        (setf (session-last-history session)
              (append (session-last-history session) records))
        (let ((good (append (session-last-history session) records)))
          (image-call session (format nil "(cl:setf work::*history* ~a)" (records-form good)))
          (setf (session-last-history session) good)
          (note session "; *history* had a bad shape: put back the last good value (~d records)"
                (length good))))))

(defgeneric append-thinking (session entries)
  (:documentation "Append ENTRIES to the session's *thinking*."))

(defmethod append-thinking ((session session) entries)
  "The image's *thinking*. When it has a bad shape, the last good value plus
ENTRIES goes back, with a note."
  (when entries
    (let ((ok (image-call session
                          (format nil "(cl:progn
  (cl:defvar work::*thinking* cl:nil)
  (cl:let ((s work::*thinking*) (new ~a))
    (cl:handler-case
        (cl:if (cl:and (cl:listp s) (cl:list-length s))
               (cl:progn (cl:setf work::*thinking* (cl:append s new)) :ok)
               :bad)
      (cl:error () :bad))))"
                                  (thinking-form entries)))))
      (let ((good (append (session-last-thinking session) entries)))
        (unless (eq ok :ok)
          (image-call session (format nil "(cl:setf work::*thinking* ~a)" (thinking-form good)))
          (note session "; *thinking* had a bad shape: put back the last good value (~d entries)"
                (length good)))
        (setf (session-last-thinking session) good)))))

(defgeneric image-heap (session)
  (:documentation "Heap in use, in bytes, or NIL (ECL, unknown Lisps, WAT mode: the meter
omits it).")
  (:method ((session session))
    (ignore-errors
      (image-call session "(cl:or #+sbcl (sb-kernel:dynamic-usage)
       #+ccl (ccl::%usedbytes)
       #+abcl (cl:let ((r (java:jstatic \"getRuntime\" \"java.lang.Runtime\")))
                (cl:- (java:jcall \"totalMemory\" r) (java:jcall \"freeMemory\" r)))
       cl:nil)" :timeout 10))))

(defgeneric image-history (session)
  (:documentation "The history as the session holds it now (records), or :BAD.")
  (:method ((session session))
    (let ((h (second (image-call session +state-form+))))
      (if (listp h)
          (loop for (name value) in h collect (make-record (kind-from-name name) value))
          h))))

(defgeneric image-system (session)
  (:documentation "The system prompt as the session holds it now.")
  (:method ((session session))
    (first (image-call session +state-form+))))

;;; Debugger levels

(defun debug-levels (session)
  "Pending debugger states, innermost first."
  (let ((conn (session-connection session)))
    (and conn (repl:repl-debugger-states conn))))

(defun session-debug-depth (session)
  (length (debug-levels session)))

(defun restart-index (state name)
  "Index of the first restart of STATE called NAME (a leading * ignored)."
  (position-if (lambda (r) (string-equal (string-left-trim "*" (repl:restart-info-name r)) name))
               (repl:debugger-state-restarts state)))

(defun abort-debugger-levels (session &key (to 0))
  "Invoke ABORT on pending debugger levels, innermost first, until TO are
left (default: all). → how many were aborted."
  (let ((conn (session-connection session))
        (count 0))
    (loop repeat 50
          for state = (repl:repl-debugger-state conn)
          while (and state (> (session-debug-depth session) to))
          do (let ((i (or (restart-index state "ABORT")
                          (1- (length (repl:debugger-state-restarts state))))))
               (incf count)
               (handler-case (repl:repl-invoke-restart conn i)
                 (repl:repl-error () (return)))))
    count))
