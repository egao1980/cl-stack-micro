(in-package #:cl-stack-micro)

(define-condition micro-error (error)
  ((message :initarg :message :initform "" :reader micro-error-message))
  (:report (lambda (c s) (write-string (micro-error-message c) s)))
  (:documentation "Root of cl-stack-micro errors."))

(define-condition model-config-error (micro-error) ()
  (:documentation "No model is configured, or its settings are wrong."))

(define-condition image-start-error (micro-error)
  ((cause :initarg :cause :initform nil :reader image-start-error-cause))
  (:report (lambda (c s)
             (format s "~a~@[ (cause: ~a)~]" (micro-error-message c)
                     (image-start-error-cause c))))
  (:documentation "The image did not start or did not take the bootstrap."))

(define-condition image-save-error (micro-error) ()
  (:documentation "The image could not save its core."))
