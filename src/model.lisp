(in-package #:cl-stack-micro)

;;; The model: an llm-protocol backend, the model id, the settings sent on
;;; every call, and prices when known. HTTP is http-backend-async over
;;; event-backend-libuv.

(defclass model ()
  ((backend :initarg :backend :reader model-backend)
   (id :initarg :id :reader model-id)
   (settings :initarg :settings :initform nil :reader model-settings)
   (price :initarg :price :initform nil :reader model-price
          :documentation "(input output cache-read cache-write), USD per 1M tokens, or NIL.")
   (http-p :initarg :http-p :initform t :reader model-http-p
           :documentation "True when calls need the stack's HTTP client bound.")
   (provider :initarg :provider :initform :openai-compat :reader model-provider
             :documentation ":ANTHROPIC, :OPENAI-COMPAT (chat) or :OPENAI-RESPONSES (stream).")
   (window :initarg :window :initform nil :reader model-window-tokens
           :documentation "Context window in tokens when the model knows it
itself (an in-process engine's context size), else NIL: ask the backend.")
   (closer :initarg :closer :initform nil :reader model-closer
           :documentation "A function of the backend that frees it (an
in-process engine), or NIL.")
   (replay :initarg :replay :initform :native :reader model-replay
           :documentation "How stored thinking goes back to the model: :NATIVE (Anthropic
thinking blocks, reasoning_content on chat completions), :TEXT (the tagged
;; lines stay in the code text) or NIL (not at all).")))

(defun make-model (backend &key id settings price (http-p t) (provider :openai-compat)
                             (replay :native) window closer)
  (make-instance 'model :backend backend :id (or id (llm:backend-model backend))
                        :settings settings :price price :http-p http-p
                        :provider provider :replay replay
                        :window window :closer closer))

(defun close-model (model)
  "Free MODEL's backend when it holds an in-process engine. Safe to call twice."
  (let ((closer (and model (model-closer model))))
    (when closer
      (funcall closer (model-backend model))))
  model)

(defparameter +prices+
  '(("claude-opus-5-5" 4 20 0.2 5)
    ("claude-sonnet-5-5" 2 10 0.1 2.5)
    ("claude-haiku-5-5" 0.1 0.5 0.01 0.125))
  "Anthropic list prices, USD per 1M tokens: input, output, cache read,
cache write (5 min).")

(defun price-for (id)
  (rest (assoc id +prices+ :test #'string-equal)))

(defun env (name)
  (let ((v (uiop:getenv name)))
    (and v (plusp (length v)) v)))

(defun env-integer (name)
  (let ((v (env name)))
    (when v
      (or (ignore-errors (parse-integer v))
          (error 'model-config-error
                 :message (format nil "~a must be an integer, not ~s" name v))))))

(defun ht (&rest pairs)
  "An EQUAL hash table from string keys and values (JSON objects)."
  (let ((h (make-hash-table :test 'equal)))
    (loop for (k v) on pairs by #'cddr do (setf (gethash k h) v))
    h))

(defun openai-settings (mode max-tokens)
  "Settings for an OpenAI-compatible server. MODE :THINKING is the owner's
preset for local Qwen with thinking; :INSTRUCT has thinking off."
  (ecase mode
    (:thinking
     (llm:make-llm-settings :temperature 1.0 :top-p 0.95 :max-tokens max-tokens
                            :extra (list :top-k 20 :min-p 0.0
                                         :presence-penalty 0.0 :repetition-penalty 1.0)))
    (:instruct
     (llm:make-llm-settings :temperature 0.7 :top-p 0.80 :max-tokens max-tokens
                            :extra (list :top-k 20 :presence-penalty 1.5
                                         :chat-template-kwargs (list :enable-thinking nil))))))

(defun anthropic-settings (effort max-tokens)
  "Adaptive thinking with a readable summary, and EFFORT. Replayed thinking
blocks that fail the conversation check are dropped, not a 400."
  (llm:make-llm-settings
   :max-tokens max-tokens
   :extra (list :thinking (ht "type" "adaptive" "display" "summarized"
                              "block_binding" (ht "prefix_mismatch_behavior" "drop_block"))
                :output-config (ht "effort" effort))))

(defparameter +anthropic-betas+ '("thinking-binding-controls-2026-08-01")
  "Beta for thinking.block_binding and input_transformations.")

(defun replay-from-env ()
  "MICRO_THINKING_REPLAY: on (default) | off | text."
  (let ((v (env "MICRO_THINKING_REPLAY")))
    (cond ((or (null v) (string-equal v "on")) :native)
          ((string-equal v "off") nil)
          ((string-equal v "text") :text)
          (t (error 'model-config-error
                    :message (format nil "MICRO_THINKING_REPLAY is on, off or text, not ~s" v))))))

(defun mode-from-env ()
  "MICRO_MODE: thinking (default) | instruct."
  (let ((m (env "MICRO_MODE")))
    (cond ((or (null m) (string-equal m "thinking")) :thinking)
          ((string-equal m "instruct") :instruct)
          (t (error 'model-config-error
                    :message (format nil "MICRO_MODE is thinking or instruct, not ~s" m))))))

(defun model-from-env ()
  "The model the environment names. MICRO_BACKEND (llama-cpp | vllm-cpp) is
an in-process engine (NATIVE-MODEL-FROM-ENV); else MICRO_BASE_URL (+ MICRO_API_KEY,
MICRO_MODEL, MICRO_MODE thinking|instruct) is an OpenAI-compatible server (MICRO_API=responses for streaming);
else ANTHROPIC_API_KEY (+ MICRO_MODEL, default claude-opus-5-5, MICRO_EFFORT,
default high). MICRO_MAX_TOKENS caps a reply; MICRO_THINKING_REPLAY
(on|off|text) says how stored thinking goes back. Neither signals
MODEL-CONFIG-ERROR."
  (let ((base (env "MICRO_BASE_URL"))
        (max-tokens (env-integer "MICRO_MAX_TOKENS"))
        (replay (replay-from-env)))
    (cond
      ((env "MICRO_BACKEND")
       (native-model-from-env max-tokens replay))
      (base
       (let ((id (or (env "MICRO_MODEL")
                     (error 'model-config-error
                            :message "MICRO_BASE_URL needs MICRO_MODEL (the model id on that server)")))
             (responses (equal (env "MICRO_API") "responses")))
         (make-model (llm-protocol-openai:make-openai-compat-backend
                      :base-url base
                      :api-key (or (env "MICRO_API_KEY") :none)
                      :default-model id)
                     :id id
                     :settings (if responses
                                   (llm:make-llm-settings
                                    :max-tokens max-tokens
                                    :extra '(:store nil :reasoning (:effort :medium :summary :auto)))
                                   (openai-settings (mode-from-env) max-tokens))
                     :provider (if responses :openai-responses :openai-compat)
                     :replay replay)))
      ((env "ANTHROPIC_API_KEY")
       (let ((id (or (env "MICRO_MODEL") "claude-opus-5-5")))
         (make-model (llm-protocol-anthropic:make-anthropic-backend
                      :api-key (env "ANTHROPIC_API_KEY")
                      :default-model id
                      :betas +anthropic-betas+)
                     :id id
                     :settings (anthropic-settings (or (env "MICRO_EFFORT") "high")
                                                   (or max-tokens 16000))
                     :price (price-for id)
                     :provider :anthropic :replay replay)))
      (t (error 'model-config-error
                :message "no model: set ANTHROPIC_API_KEY, or MICRO_BASE_URL and MICRO_MODEL")))))

(defun call-with-http (thunk)
  "Call THUNK with an HTTP backend bound: http-backend-async on a fresh libuv
event loop, or on ABCL http-backend-java (java.net.http). Warnings are
muffled: the first call loads http2, whose redefinition and FTYPE warnings
would land on the user's screen."
  (handler-bind ((warning #'muffle-warning))
    #+abcl
    (let ((http-protocol:*http-backend* (http-backend-java:make-java-backend)))
      (funcall thunk))
    #-abcl
    (let* ((eb (event-backend-libuv:make-libuv-backend))
           (el (event-protocol:make-event-loop eb))
           (http-backend-async:*event-backend-maker* (lambda () eb)))
      (event-protocol:with-event-backend (eb)
        (event-protocol:with-event-loop-var (el)
          (let ((http-protocol:*http-backend* (http-backend-async:make-async-backend)))
            (funcall thunk)))))))

(defun dropped-thinking-count (response)
  "Replayed thinking blocks the provider reports it dropped (Anthropic
input_transformations entries of type thinking_dropped)."
  (if (llm-protocol-anthropic:anthropic-response-p response)
      (count "thinking_dropped"
             (llm-protocol-anthropic:anthropic-response-input-transformations response)
             :key (lambda (e) (getf e :type)) :test #'equal)
      0))

(defvar *response-hook* nil
  "UI callback for display-only response deltas, bound by the worker.")

(defun call-model (model turns &optional (on-delta *response-hook*))
  "→ (values text thinking-parts usage dropped) for TURNS. THINKING-PARTS are
the response's thinking parts, in order; DROPPED counts replayed thinking
blocks the provider dropped. Signals MODEL-REPLY-ERROR on a refusal, when the
response has no content at all, or when it was cut at the token cap."
  (flet ((request ()
           (if (eq (model-provider model) :openai-responses)
               (llm:stream-respond
                (model-backend model) (llm:turns->items turns)
                :model (model-id model) :settings (model-settings model)
                :on-part (when on-delta
                           (lambda (part)
                             (cond ((llm:llm-text-part-p part)
                                    (funcall on-delta :partial (llm:llm-text-part-text part)))
                                   ((and (llm:llm-thinking-part-p part)
                                         (plusp (length (llm:llm-thinking-part-text part))))
                                    (funcall on-delta :summary (llm:llm-thinking-part-text part)))))))
               (llm:generate (model-backend model) turns
                             :model (model-id model) :settings (model-settings model)))))
    (let* ((response (if (model-http-p model) (call-with-http #'request) (request)))
           (finish (llm:llm-response-finish-reason response)))
      (when (and (eq (model-provider model) :openai-responses)
                 (not (member finish '(:stop :refusal :length))))
        (error 'model-reply-error :finish finish :message "incomplete response stream"))
      (when (eq finish :refusal)
        (let ((details (and (llm-protocol-anthropic:anthropic-response-p response)
                            (llm-protocol-anthropic:anthropic-response-stop-details response))))
          (error 'model-reply-error
                 :finish finish
                 :message (format nil "the model refused (~a~@[: ~a~])"
                                  (or (getf details :category) "no category")
                                  (getf details :explanation)))))
      (when (null (llm:llm-response-parts response))
        (error 'model-reply-error :finish finish
                                  :message (format nil "the model returned no content (finish ~(~a~))"
                                                   finish)))
      (when (eq finish :length)
        (error 'model-reply-error :finish finish
                                  :message "the reply was cut at the token cap (MICRO_MAX_TOKENS)"))
      (values (or (llm:llm-response-text response) "")
              (remove-if-not (lambda (p)
                               (and (llm:llm-thinking-part-p p)
                                    (or (plusp (length (llm:llm-thinking-part-text p)))
                                        ;; A Responses item can have an id but no summary.
                                        (and (not (eq (model-provider model) :openai-responses))
                                             (llm:llm-thinking-part-signature p)))))
                             (llm:llm-response-parts response))
              (llm:llm-response-usage response)
              (dropped-thinking-count response)))))

(defun usage-cost (model usage)
  "USD for USAGE at MODEL's price, or NIL."
  (let ((price (model-price model)))
    (when (and price usage)
      (destructuring-bind (in out read write) price
        (/ (+ (* in (or (llm:llm-usage-input-tokens usage) 0))
              (* out (or (llm:llm-usage-output-tokens usage) 0))
              (* read (or (llm:llm-usage-cache-read-tokens usage) 0))
              (* write (or (llm:llm-usage-cache-write-tokens usage) 0)))
           1000000)))))

(defun model-window (model)
  "Context window in tokens, or NIL."
  (when (model-window-tokens model)
    (return-from model-window (model-window-tokens model)))
  (ignore-errors
   (let ((w (if (model-http-p model)
                (call-with-http (lambda () (llm:context-window (model-backend model) (model-id model))))
                (llm:context-window (model-backend model) (model-id model)))))
     (and (integerp w) w))))

;;; A scripted model for tests and demos

(defclass scripted-model (model)
  ((calls :initform '() :accessor scripted-model-calls
          :documentation "The turns of each call, oldest first.")))

(defun make-scripted-model (replies &key (id "scripted") (provider :anthropic) (replay :native))
  "A model that answers with REPLIES in order, then with empty replies. A
reply is a string, (text :thinking string :signature s), an LLM-RESPONSE used
as is, or a function of the turns that returns one of those. :THINKING may
also be a list of strings, one thinking part each. PROVIDER says how the
history is sent (:ANTHROPIC or :OPENAI-COMPAT)."
  (let* ((queue (copy-list replies))
         (model nil)
         (backend
           (llm:make-mock-llm-backend
            :default-model id
            :handler (lambda (backend turns &key &allow-other-keys)
                       (declare (ignore backend))
                       (setf (scripted-model-calls model)
                             (append (scripted-model-calls model) (list turns)))
                       (let* ((r (pop queue))
                              (r (if (functionp r) (funcall r turns) r)))
                         (if (llm:llm-response-p r)
                             r
                             (let* ((text (if (consp r) (first r) (or r "")))
                                    (thinking (and (consp r) (getf (rest r) :thinking)))
                                    (signature (and (consp r) (getf (rest r) :signature))))
                               (llm:make-llm-response
                                :parts (append (mapcar (lambda (s)
                                                         (llm:make-llm-thinking-part
                                                          :text s :signature signature))
                                                       (if (listp thinking) thinking (list thinking)))
                                               (list (llm:make-llm-text-part :text text)))
                                :model id
                                :finish-reason :stop
                                :usage (llm:make-llm-usage
                                        :input-tokens 100 :cache-read-tokens 900
                                        :output-tokens (max 1 (ceiling (length text) 4)))))))))))
    (setf model (make-instance 'scripted-model :backend backend :id id
                                               :price '(4 20 0.2 5) :http-p nil
                                               :provider provider :replay replay))
    model))
