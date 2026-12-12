(in-package #:cl-stack-micro)

;;; The model's reply as code: thinking as ;; comments above the text, one
;;; wrapping ``` fence stripped, top-level forms found by lisp-source-protocol
;;; (never evaluates, never interns).

(defun blank-string-p (s)
  (every (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return #\Page))) s))

(defun trim-blank (s)
  (string-trim '(#\Space #\Tab #\Newline #\Return #\Page) s))

(defun split-lines (s)
  (uiop:split-string s :separator '(#\Newline)))

(defun strip-fence (text)
  "TEXT without one ``` fence that wraps all of it (```, ```lisp, …)."
  (let ((s (trim-blank text)))
    (if (and (>= (length s) 6)
             (string= "```" s :end2 3)
             (string= "```" s :start2 (- (length s) 3))
             (position #\Newline s))
        (let ((body (subseq s (1+ (position #\Newline s)) (- (length s) 3))))
          ;; a fence inside means the reply was more than one block
          (if (search "```" body)
              s
              (trim-blank body)))
        s)))

(defun comment-lines (text &key (prefix ";; "))
  "TEXT as comment lines, each line behind PREFIX. Blank text → \"\"."
  (if (or (null text) (blank-string-p text))
      ""
      (with-output-to-string (out)
        (dolist (line (split-lines (trim-blank text)))
          (let ((line (string-right-trim '(#\Return #\Space #\Tab) line)))
            (if (blank-string-p line)
                (write-line (string-right-trim " " prefix) out)
                (progn (write-string prefix out) (write-line line out))))))))

(defun reply-code (text &optional thinking)
  "The code record for a reply: THINKING as ;; comments, then TEXT with one
wrapping fence stripped."
  (let ((comments (comment-lines thinking))
        (body (strip-fence (or text ""))))
    (cond ((blank-string-p comments) body)
          ((blank-string-p body) (string-right-trim '(#\Newline) comments))
          (t (concatenate 'string comments body)))))

(defclass reply-form ()
  ((text :initarg :text :reader form-text)
   (start :initarg :start :reader form-start)
   (end :initarg :end :reader form-end)
   (value :initarg :value :reader form-value
          :documentation "The form read by lisp-source-protocol: symbols are
SYMBOL-TOKENs, nothing interned."))
  (:documentation "One top-level form of a reply."))

(defun split-forms (code)
  "→ (values forms problems). FORMS are REPLY-FORMs in order (a #+/#- form
whose feature is off here is left out); PROBLEMS are strings for reader
errors and unbalanced parens. A reply with problems is not evaluated."
  (let* ((ps (src:read-source code))
         (problems
           (append
            (loop for d in (src:parsed-source-diagnostics ps)
                  when (eq (src:diagnostic-severity d) :error)
                    collect (format nil "reader error at ~a: ~a"
                                    (line-column code (src:diagnostic-start d))
                                    (src:diagnostic-message d)))
            (loop for i in (src:parsed-source-imbalances ps)
                  collect (format nil "unbalanced parens at ~a: ~a"
                                  (line-column code (or (src:imbalance-open-position i)
                                                        (src:imbalance-form-start i)
                                                        0))
                                  (src:imbalance-message i))))))
    (values (loop for node in (src:parsed-source-forms ps)
                  unless (src:feature-excluded-p node)
                    collect (make-instance 'reply-form
                                           :text (src:node-text node)
                                           :start (src:node-start node)
                                           :end (src:node-end node)
                                           :value (ignore-errors (src:node-value node))))
            (remove-duplicates problems :test #'string= :from-end t))))

(defun line-column (text offset)
  (let ((line 1) (col 1))
    (loop for i from 0 below (min offset (length text))
          do (if (char= (char text i) #\Newline)
                 (setf line (1+ line) col 1)
                 (incf col)))
    (format nil "line ~d, column ~d" line col)))

(defun token-name (x)
  "Upcased name of a symbol token X that has no package or the WORK
package, else NIL."
  (and (src:symbol-token-p x)
       (member (src:symbol-token-package x) '(nil :current "WORK") :test #'equal)
       (string-upcase (src:symbol-token-name x))))

(defun debugger-command (form)
  "When FORM (a REPLY-FORM) is a debugger operation → (values name args):
NAME one of :RESTART :BACKTRACE :FRAME-LOCALS :EVAL-IN-FRAME :RESTART-FRAME
:RETURN-FROM-FRAME, ARGS the literal arguments. Else NIL."
  (let ((v (form-value form)))
    (cond ((and (integerp v) (not (minusp v))) (values :restart (list v)))
          ((and (consp v) (token-name (first v)))
           (let ((name (token-name (first v)))
                 (args (rest v)))
             (flet ((shape (&rest types)
                      (and (= (length args) (length types))
                           (every #'typep args types))))
               (alexandria:switch (name :test #'string=)
                 ("BACKTRACE" (cond ((null args) (values :backtrace (list 0 20)))
                                    ((shape '(integer 0) '(integer 0)) (values :backtrace args))))
                 ("FRAME-LOCALS" (when (shape '(integer 0)) (values :frame-locals args)))
                 ("EVAL-IN-FRAME" (when (shape '(integer 0) 'string) (values :eval-in-frame args)))
                 ("RESTART-FRAME" (when (shape '(integer 0)) (values :restart-frame args)))
                 ("RETURN-FROM-FRAME" (when (shape '(integer 0) 'string)
                                        (values :return-from-frame args)))))))
          (t nil))))

;;; Look-ups as plain forms (cl-stack-micro#21): the repl-protocol look-ups
;;; Common Lisp has no function for, by their protocol names, at any time.

(defparameter +xref-types+ '(:calls :references :binds :sets :macroexpands :specializes)
  "The xref types of REPL-XREF.")

(defun lookup-name (x)
  "The name text of a look-up argument X, a quoted symbol or a string, else NIL."
  (cond ((stringp x) x)
        ((and (consp x) (eq (first x) 'quote) (consp (rest x)) (null (cddr x))
              (src:symbol-token-p (second x)))
         (let* ((token (second x))
                (package (src:symbol-token-package token)))
           (if (member package '(nil :current))
               (src:symbol-token-name token)
               (format nil "~a::~a" (if (eq package :keyword) "KEYWORD" package)
                       (src:symbol-token-name token)))))
        (t nil)))

(defun lookup-command (form)
  "When FORM (a REPLY-FORM) is a look-up → (values name args): (:ARGLIST
(name)), (:FIND-DEFINITIONS (name)) or (:XREF (type name)), NAME the text
of a quoted symbol or a string. TYPE is one of +XREF-TYPES+, or the name of
another keyword (answered with the list). Else NIL."
  (let ((v (form-value form)))
    (when (and (consp v) (token-name (first v)) (alexandria:proper-list-p v))
      (let ((args (rest v)))
        (alexandria:switch ((token-name (first v)) :test #'string=)
          ("ARGLIST" (when (and (= (length args) 1) (lookup-name (first args)))
                       (values :arglist (list (lookup-name (first args))))))
          ("FIND-DEFINITIONS" (when (and (= (length args) 1) (lookup-name (first args)))
                                (values :find-definitions (list (lookup-name (first args))))))
          ("XREF" (let ((type (first args)))
                    (when (and (= (length args) 2) (src:symbol-token-p type)
                               (eq (src:symbol-token-package type) :keyword)
                               (lookup-name (second args)))
                      (values :xref (list (or (find (src:symbol-token-name type) +xref-types+
                                                    :key #'symbol-name :test #'string=)
                                              (src:symbol-token-name type))
                                          (lookup-name (second args))))))))))))
