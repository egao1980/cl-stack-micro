(in-package #:cl-stack-micro)

;;; The model's reasoning in *history*: a code record opens with one tagged
;;; block per reasoning item,
;;;
;;;   ;;@think 3
;;;   ;; the summary, as ;; lines
;;;
;;; then a blank line and the code. The provider's own item (for Claude the
;;; thinking block with its signature) is kept in WORK::*THINKING* under the
;;; same id, as (id :provider p :model m :item part-state). Requests are
;;; rebuilt from both: the item goes back in the provider's own form, the
;;; tagged lines stay out of the text.

(defparameter +think-tag+ ";;@think "
  "Start of the tag line of one reasoning item.")

(defun think-tag-id (line)
  "The id of a ;;@think tag LINE, or NIL."
  (let ((n (length +think-tag+)))
    (when (and (>= (length line) n) (string= +think-tag+ line :end2 n))
      (let ((s (string-trim '(#\Space #\Tab #\Return) (subseq line n))))
        (and (plusp (length s)) (every #'digit-char-p s) (parse-integer s))))))

(defun comment-line-p (line)
  (and (>= (length line) 2) (string= ";;" line :end2 2)))

(defun text-lines (text)
  (uiop:split-string text :separator '(#\Newline)))

(defun join-lines (lines)
  (format nil "~{~a~^~%~}" lines))

(defun thinking-summary (part)
  "What the user and the record show of a thinking PART."
  (if (eq (llm:llm-thinking-part-signature part) :redacted)
      "(redacted)"
      (llm:llm-thinking-part-text part)))

(defun think-block (id summary)
  "The tag line for ID and SUMMARY as ;; lines, ending in a newline."
  (format nil "~a~d~%~a" +think-tag+ id (comment-lines summary)))

(defun tagged-code (blocks body)
  "A code record: BLOCKS, a list of (id . summary), then a blank line and BODY."
  (if (null blocks)
      body
      (let ((head (format nil "~{~a~}" (loop for (id . summary) in blocks
                                             collect (think-block id summary)))))
        (if (blank-string-p body)
            (string-right-trim '(#\Newline) head)
            (format nil "~a~%~a" head body)))))

(defun split-think-tags (code)
  "→ (values ids text): the ids of CODE's ;;@think tags in order, and CODE
without the tagged blocks (tag line, its ;; lines, one blank line after)."
  (let ((lines (text-lines code))
        (out '())
        (ids '()))
    (loop while lines
          do (let* ((line (pop lines))
                    (id (think-tag-id line)))
               (cond
                 (id
                  (push id ids)
                  (loop while (and lines (comment-line-p (first lines))
                                   (not (think-tag-id (first lines))))
                        do (pop lines))
                  (when (and lines (blank-string-p (first lines)))
                    (pop lines)))
                 (t (push line out)))))
    (values (nreverse ids) (join-lines (nreverse out)))))

(defun think-tag-at (text start)
  "Position of the next ;;@think <digits> in TEXT from START, or NIL."
  (loop for p = (search +think-tag+ text :start2 start)
        while p
        do (let ((d (+ p (length +think-tag+))))
             (when (and (< d (length text)) (digit-char-p (char text d)))
               (return p))
             (setf start (1+ p)))))

(defun strip-think-text (text)
  "TEXT without any tagged block, wherever it starts: inside a printed
*history* value too. A block runs from the tag to the end of its line, then
the ;; lines after it and one blank line."
  (let ((out (make-string-output-stream))
        (pos 0)
        (n (length text)))
    (loop for p = (think-tag-at text pos)
          while p
          do (write-string text out :start pos :end p)
             (let ((e (or (position #\Newline text :start p) n)))
               (loop
                 (when (>= e n) (return))
                 (let* ((ls (1+ e))
                        (le (or (position #\Newline text :start ls) n))
                        (line (subseq text ls le)))
                   (cond ((and (comment-line-p line) (not (think-tag-id line)))
                          (setf e le))
                         ((blank-string-p line)
                          (setf e le)
                          (return))
                         (t (return)))))
               (setf pos (min n (if (< e n) (1+ e) e)))))
    (write-string text out :start pos)
    (get-output-stream-string out)))

(defun provider-name (model)
  (string-downcase (symbol-name (model-provider model))))

(defun thinking-entry (id model part)
  "A *THINKING* entry for PART, made by MODEL."
  (list id :provider (provider-name model) :model (model-id model)
        ;; Responses replay uses the tagged comments. Its nested item
        ;; signature does not belong in the image's flat property list.
           :item (llm:part-state
                  (if (eq (model-provider model) :openai-responses)
                      (llm:make-llm-thinking-part :text (thinking-summary part))
                      part))))

(defun entry-replayable-p (entry model)
  "True when MODEL can read ENTRY's item: same provider and model for now."
  (and (equal (getf (cdr entry) :provider) (provider-name model))
       (equal (getf (cdr entry) :model) (model-id model))))

(defun entry-part (entry)
  (let ((part (ignore-errors (llm:part-from-state (getf (cdr entry) :item)))))
    (and (llm:llm-thinking-part-p part) part)))

(defun code-record-parts (code store model)
  "→ (values thinking-parts text) for a code record's CODE as MODEL gets it.
Anthropic: the stored thinking blocks, the text without tagged blocks.
Chat completions: one thinking part (sent as reasoning_content). Replay off:
no parts and no tagged lines. :TEXT replay (not on Anthropic): CODE as is."
  (let ((anthropic (eq (model-provider model) :anthropic))
        (replay (model-replay model)))
    (multiple-value-bind (ids text) (split-think-tags code)
      (flet ((text ()
               (let ((text (if anthropic (strip-think-text text) text)))
                 (if (blank-string-p text) ";" text))))
        (cond
          ((and (null ids) anthropic) (values nil (text)))
          ((null ids) (values nil code))
          ;; Responses summaries travel as Lisp comments, not chat reasoning_content.
          ((and replay (or (eq (model-provider model) :openai-responses)
                           (and (eq replay :text) (not anthropic))))
           (values nil code))
          ((not (eq replay :native)) (values nil (text)))
          (t
           (let ((parts (loop for id in ids
                              for entry = (assoc id store)
                              for part = (and entry (entry-replayable-p entry model)
                                              (entry-part entry))
                              when part collect part)))
             (values (if (or anthropic (null parts))
                         parts
                         (list (llm:make-llm-thinking-part
                                :text (join-lines (mapcar #'llm:llm-thinking-part-text parts)))))
                     (text)))))))))

(defun thinking-text (parts)
  "The summaries of thinking PARTS, one paragraph each, or NIL."
  (let ((texts (remove-if #'blank-string-p (mapcar #'thinking-summary parts))))
    (and texts (format nil "~{~a~^~%~%~}" texts))))

(defun next-think-id (session)
  "An id no stored entry, history tag or earlier call of this process used."
  (1+ (max (session-think-counter session)
           (reduce #'max (session-last-thinking session) :key #'car :initial-value 0)
           (reduce #'max (session-last-history session)
                   :initial-value 0
                   :key (lambda (r)
                          (if (eq (record-kind r) :code)
                              (reduce #'max (split-think-tags (record-value r)) :initial-value 0)
                              0))))))

(defun store-thinking (session parts)
  "Give each thinking part an id, append its item to *THINKING*.
→ a list of (id . summary) for TAGGED-CODE."
  (let* ((model (session-model session))
         (first-id (next-think-id session))
         (ids (loop for i from first-id repeat (length parts) collect i)))
    (append-thinking session (mapcar (lambda (id part) (thinking-entry id model part)) ids parts))
    (setf (session-think-counter session) (car (last ids)))
    (mapcar (lambda (id part) (cons id (thinking-summary part))) ids parts)))

(defun note-dropped (session dropped)
  "Keep DROPPED for the user's meter; one note to the user (and the log) when
it first goes up. Not in *history*: words about the model's reasoning in a
user turn can get a Claude call refused."
  (setf (session-dropped session) (or dropped 0))
  (cond ((zerop (session-dropped session))
         (setf (session-dropped-noted session) 0))
        ((> (session-dropped session) (session-dropped-noted session))
         (setf (session-dropped-noted session) (session-dropped session))
         (let ((text (format nil "; the API dropped ~d stored thinking block~:p: *history* or *system* changed before ~:*~[them~;it~:;them~]"
                             (session-dropped session))))
           (log-comment session (format nil "~a~%" text))
           (show session :note text)))))

(defun history-turns (system records store model)
  "The turns MODEL gets for SYSTEM, RECORDS and the thinking STORE. Claude
never gets a tagged block as text, in any record: a summary echoed back as
plain text (say a printed *history*) gets the call refused."
  (let ((records (if (eq (model-provider model) :anthropic)
                     (mapcar (lambda (r)
                               (if (eq (record-kind r) :code)
                                   r
                                   (make-record (record-kind r) (strip-think-text (record-value r)))))
                             records)
                     records)))
    (records-to-turns system records
                      :code-parts (lambda (r) (code-record-parts (record-value r) store model)))))
