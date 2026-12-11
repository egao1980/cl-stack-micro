(in-package #:cl-stack-micro)

;;; Save and resume (M4): not built yet.

(defun save-session (session)
  (declare (ignore session))
  (error 'image-save-error :message "saving is not built yet"))

(defun save-when-idle (session)
  (declare (ignore session))
  nil)

(defun resume-session (session)
  (declare (ignore session))
  (error 'image-start-error :message "resume is not built yet"))
