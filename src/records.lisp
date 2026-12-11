(in-package #:cl-stack-micro)

;;; History records on the harness side: (kind . value), KIND one of
;;; :INPUT :CODE :OUTPUT, VALUE a string. Read through RECORD-KIND and
;;; RECORD-VALUE so the shape can grow (timestamps) later.

(deftype record-kind () '(member :input :code :output))

(defun make-record (kind value)
  (check-type kind record-kind)
  (check-type value string)
  (cons kind value))

(defun record-kind (record) (car record))

(defun record-value (record) (cdr record))

(defun kind-from-name (name)
  "Record kind for NAME (a string such as \"INPUT\"), or NIL."
  (cond ((string-equal name "INPUT") :input)
        ((string-equal name "CODE") :code)
        ((string-equal name "OUTPUT") :output)))

(defun record-role (record)
  (ecase (record-kind record)
    (:input :user)
    (:code :assistant)
    (:output :user)))

(defparameter +empty-history-text+ ";; (history is empty)"
  "User text sent when the history has no records.")

(defparameter +history-start-text+ ";; (history starts here)"
  "User text put first when the history opens with code.")

(defun records-to-turns (system records)
  "Chat turns for SYSTEM (a string) and RECORDS: input and output are user
turns, code is an assistant turn, neighbours of one role are merged, and the
list starts with a user turn."
  (let ((groups '()))
    (dolist (r records)
      (let ((role (record-role r)))
        (if (and groups (eq (car (first groups)) role))
            (push (record-value r) (cdr (first groups)))
            (push (list role (record-value r)) groups))))
    (setf groups (nreverse groups))
    (when (or (null groups) (not (eq (car (first groups)) :user)))
      (push (list :user (if groups +history-start-text+ +empty-history-text+)) groups))
    (cons (llm:system-turn system)
          (loop for (role . texts) in groups
                for text = (format nil "~{~a~^~%~%~}" (reverse texts))
                collect (if (eq role :user)
                            (llm:user-turn text)
                            (llm:assistant-turn text))))))
