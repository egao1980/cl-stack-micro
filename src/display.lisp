(in-package #:cl-stack-micro)

;;; The terminal display: one style table, plain markers that work without
;;; colour. Only the screen; records, the log and headless stdout are left alone.

(defparameter *styles*
  '((:rule . "2")              ; ── turn 3 ──
    (:prompt . "1")            ; > the user's line
    (:step . "2")              ; · step 2
    (:thinking . "2;3")        ; ;; lines
    (:comment . "2")           ; ; comments in code
    (:gutter . "32")           ; │ before printed output
    (:printed . "1")           ; what the code printed for the user
    (:value . "36")            ; => values
    (:chatter . "2;33")        ; compiler and warning text
    (:debugger . "1;31")       ; DEBUGGER n  CONDITION: …
    (:debugger-detail . "33")  ; restarts:, frames:
    (:meter . "2")             ; meter: …
    (:note . "1;35")           ; harness notes
    (:question . "1"))         ; ? for (read-line)
  "Part → ANSI SGR parameters. Change the look here.")

(defparameter +gutter+ "│ ")

(defun colour-wanted-p (stream)
  "Colour when STREAM is a terminal, TERM is not dumb, NO_COLOR is unset and
MICRO_THEME is not plain."
  (and (not (uiop:getenv "NO_COLOR"))
       (not (equal (uiop:getenv "MICRO_THEME") "plain"))
       (not (equal (uiop:getenv "TERM") "dumb"))
       (terminal-stream-p stream)))

(defun terminal-stream-p (stream)
  "True when STREAM writes to a terminal. ABCL: never."
  #+(or sbcl ccl ecl)
  (ignore-errors
    (let ((s (if (typep stream 'synonym-stream)
                 (symbol-value (synonym-stream-symbol stream))
                 stream)))
      (when (typep s 'two-way-stream) (setf s (two-way-stream-output-stream s)))
      #+sbcl (and (typep s 'sb-sys:fd-stream)
                  (= 1 (sb-unix:unix-isatty (sb-sys:fd-stream-fd s))))
      #+ccl (let ((fd (ccl::stream-device s :output)))
              (and (integerp fd) (ccl::isatty fd) t))
      #+ecl (let ((fd (ext:file-stream-fd s)))
              (and (integerp fd) (= 1 (cffi:foreign-funcall "isatty" :int fd :int))))))
  #-(or sbcl ccl ecl) (declare (ignore stream))
  #-(or sbcl ccl ecl) nil)

(defun paint (part text colour)
  "TEXT in PART's style when COLOUR."
  (let ((sgr (cdr (assoc part *styles*))))
    (if (and colour sgr (plusp (length text)))
        (format nil "~c[~am~a~c[0m" #\Esc sgr text #\Esc)
        text)))

(defun terminal-width ()
  (let ((n (ignore-errors (parse-integer (or (uiop:getenv "COLUMNS") "") :junk-allowed t))))
    (min 100 (max 20 (or n 80)))))

(defun rule-line (label colour &optional (width (terminal-width)))
  "── LABEL ────…"
  (let* ((head (format nil "── ~a " label))
         (fill (max 3 (- width (length head)))))
    (paint :rule (format nil "~a~v,,,'─a" head fill "") colour)))

(defun code-lines (code colour)
  "CODE with ;; lines as thinking and ; lines as comments."
  (with-output-to-string (s)
    (dolist (line (split-lines code))
      (let ((l (string-left-trim " " line)))
        (write-line (cond ((and (>= (length l) 2) (string= ";;" l :end2 2)) (paint :thinking line colour))
                          ((and (plusp (length l)) (char= (char l 0) #\;)) (paint :comment line colour))
                          (t line))
                    s)))))

(defun output-lines (text colour)
  "An output block: values, debugger, meter and chatter each in their style."
  (with-output-to-string (s)
    (let ((in-debugger nil))
      (dolist (line (split-lines text))
        (flet ((starts (prefix) (and (>= (length line) (length prefix))
                                     (string= prefix line :end2 (length prefix)))))
          (write-line
           (cond ((starts "=> ") (setf in-debugger nil) (paint :value line colour))
                 ((starts "DEBUGGER ") (setf in-debugger t) (paint :debugger line colour))
                 ((and in-debugger (or (starts "restarts:") (starts "frames:") (starts " ")))
                  (paint :debugger-detail line colour))
                 ((starts "meter:") (paint :meter line colour))
                 ((starts "; no values") (paint :value line colour))
                 ((blank-string-p line) line)
                 (t (setf in-debugger nil) (paint :chatter line colour)))
           s))))))

(defun printed-writer (stream colour)
  "A function of a chunk of printed output: writes it with the gutter at
every line start. Chunks may end mid-line."
  (let ((at-start t))
    (lambda (text)
      (loop with start = 0
            while (< start (length text))
            do (let ((nl (position #\Newline text :start start)))
                 (when at-start
                   (write-string (paint :gutter +gutter+ colour) stream)
                   (setf at-start nil))
                 (write-string (paint :printed (subseq text start (or nl (length text))) colour) stream)
                 (cond (nl (terpri stream) (setf at-start t start (1+ nl)))
                       (t (setf start (length text))))))
      (finish-output stream))))

(defun display-writer (stream colour)
  "The display hook: a function of KIND and TEXT."
  (lambda (kind text)
    (fresh-line stream)
    (ecase kind
      (:rule (write-line (rule-line text colour) stream))
      (:input (write-line (paint :prompt (format nil "> ~a" text) colour) stream))
      (:step (terpri stream) (write-line (paint :step text colour) stream))
      (:code (write-string (code-lines text colour) stream))
      (:output (write-string (output-lines text colour) stream))
      (:note (write-line (paint :note text colour) stream)))
    (finish-output stream)))
