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
