(in-package #:cl-stack-micro)

(define-condition micro-error (error)
  ((message :initarg :message :initform "" :reader micro-error-message))
  (:report (lambda (c s) (write-string (micro-error-message c) s)))
  (:documentation "Root of cl-stack-micro errors."))

(deftype interactive-interrupt ()
  "The condition this Lisp signals for Ctrl-C (SIGINT) in the main thread.
ABCL has none: the JVM exits on Ctrl-C."
  #+sbcl 'sb-sys:interactive-interrupt
  #+ccl 'ccl:interrupt-signal-condition
  #+ecl 'ext:interactive-interrupt
  #-(or sbcl ccl ecl) 'nil)

(define-condition model-config-error (micro-error) ()
  (:documentation "No model is configured, or its settings are wrong."))

(define-condition model-reply-error (micro-error)
  ((finish :initarg :finish :initform nil :reader model-reply-error-finish))
  (:documentation "The model call ended without a usable reply: no content
(a refusal looks like this), or cut at the token cap. Never taken as an
empty reply."))

(define-condition image-start-error (micro-error)
  ((cause :initarg :cause :initform nil :reader image-start-error-cause))
  (:report (lambda (c s)
             (format s "~a" (micro-error-message c))
             ;; the whole chain: repl-spawn-error hides the launch error
             (loop for e = (image-start-error-cause c)
                     then (and (typep e 'repl:repl-connection-error)
                               (repl:repl-connection-error-cause e))
                   for depth below 4
                   while e
                   do (format s "~% cause: ~a" e))))
  (:documentation "The image did not start or did not take the bootstrap."))

(define-condition image-save-error (micro-error) ()
  (:documentation "The image could not save its core."))

(define-condition replay-error (micro-error) ()
  (:documentation "The session log cannot be replayed: it is missing, or has no format 1 header."))

(define-condition wat-host-error (micro-error) ()
  (:documentation "A micro host import of a WAT session refused its arguments: a history
index out of range, no exported memory. Signalled in the wasm call, it stops
there as the engine's WASM-HOST-ERROR: the debugger opens."))

(define-condition replay-divergence (warning)
  ((code :initarg :code :reader replay-divergence-code
         :documentation "The code record's text.")
   (logged-depth :initarg :logged-depth :reader replay-divergence-logged-depth
                 :documentation "Debugger level the log has after the record.")
   (depth :initarg :depth :reader replay-divergence-depth
          :documentation "Debugger level the replay has after it."))
  (:report (lambda (c s)
             (format s "replay diverged: the log has debugger level ~d after this record, the replay ~d~%~a"
                     (replay-divergence-logged-depth c) (replay-divergence-depth c)
                     (replay-divergence-code c))))
  (:documentation "A replayed code record left the debugger at another level than the log
says. MUFFLE-WARNING goes on; restart STOP-REPLAY stops the replay there."))
