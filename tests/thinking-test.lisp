(in-package #:cl-stack-micro/tests)

;;; 0.2.0: the model's reasoning as ;;@think blocks in code records, the
;;; provider's item in *thinking*, requests rebuilt per provider.

(defun thinking-part (text &optional signature)
  (llm:make-llm-thinking-part :text text :signature signature))

(defun store-entry (id part &key (provider "anthropic") (model "claude-x"))
  (list id :provider provider :model model :item (llm:part-state part)))

(defun test-model (&key (provider :anthropic) (id "claude-x") (replay :native))
  (micro:make-scripted-model '() :id id :provider provider :replay replay))

(defparameter +tagged-record+
  (format nil ";;@think 1~%;; check the month~%~%; parse it~%(parse-record \"x\")"))

(defun assistant-parts (turns)
  (llm:llm-turn-parts (find :assistant turns :key #'llm:llm-turn-role)))

(defun wire-body (backend turns)
  "The JSON body BACKEND would send for TURNS, decoded."
  (let ((seen nil))
    (setf (slot-value backend (if (typep backend 'llm-protocol-anthropic:anthropic-backend)
                                  'llm-protocol-anthropic::request-fn
                                  'llm-protocol-openai::request-fn))
          (lambda (method url &key content &allow-other-keys)
            (declare (ignore method url))
            (setf seen (stack-json:decode content))
            (values 200 (stack-json:encode
                         (micro::ht "id" "m" "model" "x" "stop_reason" "end_turn"
                                    "content" (vector (micro::ht "type" "text" "text" "ok"))
                                    "choices" (vector (micro::ht "message" (micro::ht "role" "assistant"
                                                                                      "content" "ok")
                                                                 "finish_reason" "stop")))))))
    (llm:generate backend turns)
    seen))

(defun history-for (records store model)
  (micro::history-turns "sys" records store model))

(deftest think-tags-split-and-join
  (let ((code (micro::tagged-code '((3 . "one") (4 . "two")) (format nil ";; mine~%(a)"))))
    (ok (equal code (format nil ";;@think 3~%;; one~%;;@think 4~%;; two~%~%;; mine~%(a)")))
    (multiple-value-bind (ids text) (micro::split-think-tags code)
      (ok (equal ids '(3 4)))
      (ok (equal text (format nil ";; mine~%(a)")) "the model's own ;; lines after the blank stay")))
  (multiple-value-bind (ids text) (micro::split-think-tags "(no tags)")
    (ok (null ids))
    (ok (equal text "(no tags)"))))

(deftest printed-history-loses-its-tagged-blocks-for-claude
  (let* ((printed (format nil "=> ((INPUT . \"go\") (CODE . \";;@think 1~%;; check the month~%;; and the day~%~%(+ 1 2)\"))~%meter: ctx 1k"))
         (stripped (micro::strip-think-text printed)))
    (ok (equal stripped (format nil "=> ((INPUT . \"go\") (CODE . \"(+ 1 2)\"))~%meter: ctx 1k")))
    (ok (equal "no tags here" (micro::strip-think-text "no tags here")))
    (testing "in the request: output records for Claude, not for a local server"
      (let ((records (list (micro:make-record :input "go")
                           (micro:make-record :code "(setf *history* (cddr *history*))")
                           (micro:make-record :output printed))))
        (ok (not (search "check the month"
                         (llm:turn-text (car (last (history-for records '() (test-model))))))))
        (ok (search "check the month"
                    (llm:turn-text (car (last (history-for records '()
                                                           (test-model :provider :openai-compat)))))))))))

(deftest anthropic-gets-the-native-block
  (let* ((model (test-model))
         (store (list (store-entry 1 (thinking-part "check the month" "SIG"))))
         (turns (history-for (list (micro:make-record :input "go")
                                   (micro:make-record :code +tagged-record+)
                                   (micro:make-record :output "=> 1"))
                             store model))
         (parts (assistant-parts turns)))
    (ok (= 2 (length parts)))
    (ok (equal "SIG" (llm:llm-thinking-part-signature (first parts))))
    (ok (equal (format nil "; parse it~%(parse-record \"x\")")
               (llm:llm-text-part-text (second parts)))
        "summary lines gone, ; comments kept")
    (testing "on the wire"
      (let* ((body (wire-body (llm-protocol-anthropic:make-anthropic-backend :api-key "k") turns))
             (content (gethash "content" (elt (gethash "messages" body) 1))))
        (ok (equal "thinking" (gethash "type" (elt content 0))))
        (ok (equal "SIG" (gethash "signature" (elt content 0))))
        (ok (equal "check the month" (gethash "thinking" (elt content 0))))
        (ok (not (search "check the month" (gethash "text" (elt content 1)))))))))

(deftest tag-deleted-no-block
  (let* ((model (test-model))
         (store (list (store-entry 1 (thinking-part "s" "SIG"))))
         (parts (assistant-parts
                 (history-for (list (micro:make-record :input "go")
                                    (micro:make-record :code "(a)"))
                              store model))))
    (ok (= 1 (length parts)))
    (ok (llm:llm-text-part-p (first parts)))))

(deftest item-from-another-model-not-sent
  (let* ((model (test-model :id "claude-y"))
         (store (list (store-entry 1 (thinking-part "check the month" "SIG"))))
         (parts (assistant-parts
                 (history-for (list (micro:make-record :input "go")
                                    (micro:make-record :code +tagged-record+))
                              store model))))
    (ok (= 1 (length parts)))
    (ok (not (search "check the month" (llm:turn-text (llm:make-llm-turn :role :assistant
                                                                          :parts parts)))))))

(deftest tag-without-item-strips-the-summary
  (let ((parts (assistant-parts
                (history-for (list (micro:make-record :input "go")
                                   (micro:make-record :code +tagged-record+))
                             '() (test-model)))))
    (ok (= 1 (length parts)))
    (ok (not (search "check the month" (llm:llm-text-part-text (first parts)))))))

(deftest local-server-gets-reasoning-content
  (let* ((model (test-model :provider :openai-compat :id "qwen"))
         (store (list (store-entry 1 (thinking-part "check the month")
                                   :provider "openai-compat" :model "qwen")))
         (turns (history-for (list (micro:make-record :input "go")
                                   (micro:make-record :code +tagged-record+)
                                   (micro:make-record :output "=> 1"))
                             store model))
         (body (wire-body (llm-protocol-openai:make-openai-compat-backend
                           :base-url "http://x/v1" :api-key :none :default-model "qwen")
                          turns))
         (msg (find "assistant" (coerce (gethash "messages" body) 'list)
                    :key (lambda (m) (gethash "role" m)) :test #'equal)))
    (ok (equal "check the month" (gethash "reasoning_content" msg)))
    (ok (not (search "check the month" (gethash "content" msg))))
    (testing "text replay keeps the tagged lines in the content"
      (let* ((turns (history-for (list (micro:make-record :input "go")
                                       (micro:make-record :code +tagged-record+))
                                 store (test-model :provider :openai-compat :id "qwen"
                                                   :replay :text)))
             (parts (assistant-parts turns)))
        (ok (= 1 (length parts)))
        (ok (search ";; check the month" (llm:llm-text-part-text (first parts))))))))

(deftest replay-off
  (let* ((store (list (store-entry 1 (thinking-part "check the month" "SIG"))))
         (records (list (micro:make-record :input "go")
                        (micro:make-record :code +tagged-record+))))
    (dolist (model (list (test-model :replay nil)
                         (test-model :provider :openai-compat :id "claude-x" :replay nil)))
      (let ((parts (assistant-parts (history-for records store model))))
        (ok (= 1 (length parts)))
        (ok (not (search "check the month" (llm:llm-text-part-text (first parts)))))))))

(deftest replay-from-env
  #+abcl (skip "ABCL: the JVM cannot set environment variables")
  #-abcl
  (flet ((with-env (v)
           (let ((old (uiop:getenv "MICRO_THINKING_REPLAY")))
             (unwind-protect
                  (progn (setf (uiop:getenv "MICRO_THINKING_REPLAY") v)
                    (micro::replay-from-env))
               (setf (uiop:getenv "MICRO_THINKING_REPLAY") (or old ""))))))
    (ok (eq :native (with-env "")))
    (ok (eq :native (with-env "on")))
    (ok (null (with-env "off")))
    (ok (eq :text (with-env "text")))
    (ok (signals (with-env "maybe") 'micro:model-config-error))))

;;; Against a spawned image

(defun image-thinking (s)
  (micro:image-eval s "*thinking*"))

(deftest tag-written-and-item-stored
  (with-test-session (s (list (list "(+ 1 2)" :thinking "add them" :signature "SIG1")
                              (list "(* 2 3)" :thinking "now times" :signature "SIG2"))
                        :model m)
    (micro:run-prompt s "go")
    (let ((codes (remove :code (micro:image-history s) :key #'micro:record-kind :test-not #'eq)))
      (ok (equal (micro:record-value (first codes)) (format nil ";;@think 1~%;; add them~%~%(+ 1 2)")))
      (ok (equal (micro:record-value (second codes)) (format nil ";;@think 2~%;; now times~%~%(* 2 3)"))))
    (ok (has (image-thinking s) "SIG1"))
    (ok (has (image-thinking s) "SIG2"))
    (let* ((turns (nth 1 (micro:scripted-model-calls m)))
           (parts (assistant-parts turns)))
      (ok (equal "SIG1" (llm:llm-thinking-part-signature (first parts)))
          "the second call gets the first reply's block back")
      (ok (equal "(+ 1 2)" (llm:llm-text-part-text (second parts)))))))

(deftest responses-comment-replay
  (let ((model (micro:make-scripted-model
                '(("(+ 1 2)" :thinking "Add them" :signature (:id "rs_1")) "; Done")
                :provider :openai-responses)))
    (micro:with-session (s :model model :directory (test-directory))
      (micro:run-prompt s "go")
      (let* ((turns (second (micro:scripted-model-calls model)))
             (text (llm:llm-text-part-text (first (assistant-parts turns)))))
        (ok (search (format nil ";;@think 1~%;; Add them~%~%(+ 1 2)") text)))
      (ok (has (image-thinking s) "Add them"))
      (ng (has (image-thinking s) "rs_1")))))

(deftest deleted-store-entry-not-sent
  (with-test-session (s (list (list "(setf *thinking* nil)" :thinking "forget" :signature "SIG1")
                              "(+ 1 1)")
                        :model m)
    (micro:run-prompt s "go")
    (let ((parts (assistant-parts (nth 1 (micro:scripted-model-calls m)))))
      (ok (notany #'llm:llm-thinking-part-p parts)))))

(deftest bad-thinking-store-recovered
  (with-test-session (s (list (list "(+ 1 2)" :thinking "keep" :signature "SIG1")
                              "(setf *thinking* (list 42))"
                              "(+ 1 1)")
                        :model m)
    (micro:run-prompt s "go")
    (ok (some (lambda (o) (has o "*thinking* had a bad shape")) (output-records s)))
    (ok (has (image-thinking s) "SIG1") "the last good value is back")
    (ok (some #'llm:llm-thinking-part-p (assistant-parts (nth 2 (micro:scripted-model-calls m))))
        "and its block is sent again")))

(defun dropped-response (text)
  (make-instance 'llm-protocol-anthropic:anthropic-response
                 :parts (list (llm:make-llm-text-part :text text))
                 :finish-reason :stop
                 :usage (llm:make-llm-usage :input-tokens 10 :output-tokens 2)
                 :input-transformations
                 (list (list :type "thinking_dropped" :path "messages.1.content.0"
                             :reason "prefix_binding_mismatch"))))

(deftest dropped-blocks-noted-once
  (let ((shown '()))
    (with-test-session (s (list (dropped-response "(+ 1 1)") (dropped-response "(+ 2 2)")))
      (setf (micro:session-display-hook s) (lambda (kind text) (push (cons kind text) shown)))
      (micro:run-prompt s "go")
      (ok (= 1 (count-if (lambda (e) (and (eq (car e) :note)
                                          (has (cdr e) "the API dropped 1 stored thinking block")))
                         shown))
          "one note to the user")
      (ok (= 2 (count-if (lambda (e) (and (eq (car e) :output) (has (cdr e) "thinking dropped 1")))
                         shown))
          "the user's meter counts it on each step")
      (ok (has (uiop:read-file-string (micro:session-log-path s)) "the API dropped 1")
          "the log has the note")
      (ok (notany (lambda (o) (or (has o "dropped") (has o "thinking"))) (output-records s))
          "the model's records say nothing about it"))))

(deftest refusal-names-its-category
  (with-test-session (s (list (make-instance 'llm-protocol-anthropic:anthropic-response
                                             :parts '() :finish-reason :refusal
                                             :stop-details '(:type "refusal"
                                                             :category "reasoning_extraction"))))
    (ok (signals (micro:run-prompt s "go") 'micro:model-reply-error))
    (ok (has (uiop:read-file-string (micro:session-log-path s)) "reasoning_extraction"))))
