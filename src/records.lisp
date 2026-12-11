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

(defun records-to-turns (system records &key code-parts)
  "Chat turns for SYSTEM (a string) and RECORDS: input and output are user
turns, code is an assistant turn, neighbours of one role are merged, and the
list starts with a user turn.
CODE-PARTS, when given, is a function of a code record → (values
thinking-parts text): the parts go before that record's text in the assistant
turn, and TEXT replaces the record's value."
  (let ((groups '()))
    (dolist (r records)
      (let ((role (record-role r))
            (item (if (and code-parts (eq (record-kind r) :code))
                      (multiple-value-bind (parts text) (funcall code-parts r)
                        (cons parts text))
                      (cons nil (record-value r)))))
        (if (and groups (eq (car (first groups)) role))
            (push item (cdr (first groups)))
            (push (list role item) groups))))
    (setf groups (nreverse groups))
    (when (or (null groups) (not (eq (car (first groups)) :user)))
      (push (list :user (cons nil (if groups +history-start-text+ +empty-history-text+))) groups))
    (flet ((join (texts) (format nil "~{~a~^~%~%~}" texts)))
      (cons (llm:system-turn system)
            (loop for (role . items) in groups
                  for items* = (reverse items)
                  collect (cond
                            ((eq role :user)
                             (llm:user-turn (join (mapcar #'cdr items*))))
                            ((notany #'car items*)
                             (llm:assistant-turn (join (mapcar #'cdr items*))))
                            (t
                             ;; thinking parts break the text: each run of
                             ;; texts without parts is one text part
                             (let ((parts '()) (pending '()))
                               (flet ((flush ()
                                        (when pending
                                          (push (llm:make-llm-text-part :text (join (reverse pending)))
                                                parts)
                                          (setf pending '()))))
                                 (dolist (it items*)
                                   (when (car it)
                                     (flush)
                                     (dolist (p (car it)) (push p parts)))
                                   (push (cdr it) pending))
                                 (flush))
                               (llm:make-llm-turn :role :assistant :parts (nreverse parts))))))))))
