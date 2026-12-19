(in-package #:cl-stack-micro)

;;; Output text as a REPL shows it.

(defparameter *debugger-frames* 8
  "Frames shown in a debugger block.")

(defun cap-text (text cap &key (what "characters"))
  "TEXT cut to CAP characters, with a note of how much was cut."
  (if (<= (length text) cap)
      text
      (format nil "~a~&; … ~d more ~a cut" (subseq text 0 cap) (- (length text) cap) what)))

(defun cap-middle (text cap)
  "TEXT cut to about CAP characters: a third from the head, two thirds from
the tail (the end of a build or a test run is often what matters), on line
boundaries where there are some, with the count of what was cut between."
  (if (<= (length text) cap)
      text
      (let* ((head-end (floor cap 3))
             (tail-start (- (length text) (- cap head-end)))
             (head-nl (position #\Newline text :end head-end :from-end t))
             (tail-nl (position #\Newline text :start tail-start)))
        (when (and head-nl (> head-nl (floor head-end 2)))
          (setf head-end (1+ head-nl)))
        (when (and tail-nl (< (- tail-nl tail-start) (floor (- cap head-end) 2)))
          (setf tail-start (1+ tail-nl)))
        (format nil "~a~&; … ~d characters cut …~%~a"
                (subseq text 0 head-end) (- tail-start head-end) (subseq text tail-start)))))

(defun value-lines (values &optional (cap +default-value-cap+))
  "=> lines for VALUES (printed strings; the image already cut them to its
*VALUE-CAP*, CAP is the harness's backstop)."
  (if values
      (format nil "~{=> ~a~^~%~}" (mapcar (lambda (v) (cap-text v (+ cap 100))) values))
      "; no values"))

(defun shorten (text n)
  (let ((one (substitute #\Space #\Newline text)))
    (if (> (length one) n) (concatenate 'string (subseq one 0 (- n 1)) "…") one)))

(defun debugger-frame-p (frame)
  "True for the debugger's own frames above the error: Slynk's on ECL
(DEBUG-IN-EMACS, INVOKE-SLY-DEBUGGER, LAMBDA2072, ...), INVOKE-DEBUGGER and
the ERROR call on ABCL."
  (let ((d (repl:frame-info-description frame)))
    (or (member d '("DEBUG-IN-EMACS" "INVOKE-SLY-DEBUGGER" "CALL-WITH-DEBUGGER-HOOK"
                    "SLYNK-DEBUGGER-HOOK")
                :test #'string=)
        (and (> (length d) 6) (string= "LAMBDA" d :end2 6)
             (every #'digit-char-p (subseq d 6)))
        (some (lambda (head) (and (> (length d) (length head)) (string= head d :end2 (length head))))
              '("(INVOKE-DEBUGGER " "(ERROR " "(CERROR ")))))

(defun harness-frame-p (frame)
  "True for the frames of the harness's own wrapper, the image's EVAL and
Slynk's request machinery: the user's frames end where these start."
  (let ((d (repl:frame-info-description frame)))
    (some (lambda (marker) (search marker d))
          '("\"top level form\"" "SLYNK" "(EVAL "
            ;; SBCL
            "SB-C::%COMPILE-IN-LEXENV" "SB-C:EVAL-WITH-COMPILE"
            "SB-IMPL::%SIMPLE-EVAL" "SB-INT:SIMPLE-EVAL-IN-LEXENV"
            ;; CCL: the wrapper's frames have no name
            "(NIL #<Unknown Arguments>)" "CCL::CHEAP-EVAL"
            ;; ECL: the evaluated form
            "#<bytecompiled-function BYTECODES "
            ;; ABCL
            "(SYSTEM::%EVAL "))))

(defun restart-wants-value-p (r)
  "Whether restart R takes a value (the [value] mark): a required parameter or
its own :INTERACTIVE reader (repl-protocol 0.10.0)."
  (eq (repl:restart-info-arguments r) :some))

(defun harness-asks-value-p (r)
  "Whether the harness asks the model for restart R's value itself: R takes one
and has no :INTERACTIVE reader of its own to ask for it (cl-stack-micro#25)."
  (and (restart-wants-value-p r)
       (not (eq (repl:restart-info-interactive-p r) t))))

(defun debugger-block (state depth &key (frames (repl:debugger-state-frames state)))
  "The block the model sees for STATE at DEPTH pending levels. FRAMES default
to the ones STATE carries."
  (let* ((frames (member-if-not #'debugger-frame-p frames))
         (user (or (loop for f in frames until (harness-frame-p f) collect f)
                   (subseq frames 0 (min 2 (length frames))))))
    (with-output-to-string (s)
      (format s "DEBUGGER ~d  ~@[~a: ~]~a~%"
              depth
              (condition-type-name (repl:debugger-state-condition-type state))
              (shorten (repl:debugger-state-condition state) 300))
      (format s "restarts:~{ ~a~}~%"
              (loop for r in (repl:debugger-state-restarts state)
                    collect (format nil "~d ~a~@[ (~a)~]~:[~; [value]~]"
                                    (repl:restart-info-index r)
                                    (string-left-trim "*" (repl:restart-info-name r))
                                    (let ((d (repl:restart-info-description r)))
                                      (and d (shorten d 60)))
                                    (restart-wants-value-p r))))
      (format s "frames:  ~{ ~a~}"
              (loop for f in user
                    repeat *debugger-frames*
                    collect (format nil "~d ~a" (repl:frame-info-index f)
                                    (shorten (repl:frame-info-description f) 120)))))))

(defun condition-type-name (text)
  "SIMPLE-ERROR from \"[Condition of type SIMPLE-ERROR]\"."
  (when (stringp text)
    (let ((p (search "of type " text)))
      (if p
          (string-right-trim "]" (subseq text (+ p 8)))
          text))))

(defun kilo (n)
  (cond ((null n) "?")
        ((< n 1000) (format nil "~d" n))
        ((< n 1000000) (format nil "~dk" (round n 1000)))
        (t (format nil "~,1fM" (/ n 1000000.0)))))

(defun meter-line (&key usage window cost seconds heap depth dropped)
  "meter: ctx 12k/200k · cached 91% · $0.04 · 41s · heap 180M · debugger 1 · thinking dropped 2"
  (let ((parts '()))
    (when usage
      (let* ((prompt (llm:llm-usage-prompt-tokens usage))
             (cached (or (llm:llm-usage-cache-read-tokens usage) 0)))
        (push (format nil "ctx ~a~@[/~a~]" (kilo prompt) (and window (kilo window))) parts)
        (when (plusp prompt)
          (push (format nil "cached ~d%" (round (* 100 cached) prompt)) parts))))
    (when cost (push (format nil "$~,2f" cost) parts))
    (when seconds (push (format nil "~ds" (round seconds)) parts))
    (when heap (push (format nil "heap ~dM" (round heap (* 1024 1024))) parts))
    (when (and depth (plusp depth)) (push (format nil "debugger ~d" depth) parts))
    (when (and dropped (plusp dropped)) (push (format nil "thinking dropped ~d" dropped) parts))
    (format nil "meter: ~{~a~^ · ~}" (reverse parts))))
