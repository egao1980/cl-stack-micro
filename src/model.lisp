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
           :documentation "True when calls need the stack's HTTP client bound.")))

(defun make-model (backend &key id settings price (http-p t))
  (make-instance 'model :backend backend :id (or id (llm:backend-model backend))
                        :settings settings :price price :http-p http-p))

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
  "Adaptive thinking with a readable summary, and EFFORT."
  (llm:make-llm-settings
   :max-tokens max-tokens
   :extra (list :thinking (ht "type" "adaptive" "display" "summarized")
                :output-config (ht "effort" effort))))

(defun model-from-env ()
  "The model the environment names. MICRO_BASE_URL (+ MICRO_API_KEY,
MICRO_MODEL, MICRO_MODE thinking|instruct) is an OpenAI-compatible server;
else ANTHROPIC_API_KEY (+ MICRO_MODEL, default claude-opus-5-5, MICRO_EFFORT,
default high). MICRO_MAX_TOKENS caps a reply. Neither signals
MODEL-CONFIG-ERROR."
  (let ((base (env "MICRO_BASE_URL"))
        (max-tokens (env-integer "MICRO_MAX_TOKENS")))
    (cond
      (base
       (let ((id (or (env "MICRO_MODEL")
                     (error 'model-config-error
                            :message "MICRO_BASE_URL needs MICRO_MODEL (the model id on that server)")))
             (mode (let ((m (env "MICRO_MODE")))
                     (cond ((or (null m) (string-equal m "thinking")) :thinking)
                           ((string-equal m "instruct") :instruct)
                           (t (error 'model-config-error
                                     :message (format nil "MICRO_MODE is thinking or instruct, not ~s" m)))))))
         (make-model (llm-protocol-openai:make-openai-compat-backend
                      :base-url base
                      :api-key (or (env "MICRO_API_KEY") :none)
                      :default-model id)
                     :id id :settings (openai-settings mode max-tokens))))
      ((env "ANTHROPIC_API_KEY")
       (let ((id (or (env "MICRO_MODEL") "claude-opus-5-5")))
         (make-model (llm-protocol-anthropic:make-anthropic-backend
                      :api-key (env "ANTHROPIC_API_KEY")
                      :default-model id)
                     :id id
                     :settings (anthropic-settings (or (env "MICRO_EFFORT") "high")
                                                   (or max-tokens 16000))
                     :price (price-for id))))
      (t (error 'model-config-error
                :message "no model: set ANTHROPIC_API_KEY, or MICRO_BASE_URL and MICRO_MODEL")))))

(defun call-with-http (thunk)
  "Call THUNK with http-backend-async on a fresh libuv event loop bound.
Warnings are muffled: the first call loads http2, whose redefinition and
FTYPE warnings would land on the user's screen."
  (handler-bind ((warning #'muffle-warning))
    (let* ((eb (event-backend-libuv:make-libuv-backend))
           (el (event-protocol:make-event-loop eb))
           (http-backend-async:*event-backend-maker* (lambda () eb)))
      (event-protocol:with-event-backend (eb)
        (event-protocol:with-event-loop-var (el)
          (let ((http-protocol:*http-backend* (http-backend-async:make-async-backend)))
            (funcall thunk)))))))

(defun call-model (model turns)
  "→ (values text thinking usage) for TURNS. Signals MODEL-REPLY-ERROR when
the response has no content at all or was cut at the token cap."
  (flet ((request ()
           (llm:generate (model-backend model) turns
                         :model (model-id model) :settings (model-settings model))))
    (let* ((response (if (model-http-p model) (call-with-http #'request) (request)))
           (thinking (llm:llm-response-thinking response))
           (finish (llm:llm-response-finish-reason response)))
      ;; llm-protocol-anthropic maps refusal and pause_turn to :STOP
      ;; (llm-protocol-anthropic#19), so a response with no content blocks
      ;; is the only sign of a refusal here.
      (when (null (llm:llm-response-parts response))
        (error 'model-reply-error :finish finish
                                  :message (format nil "the model returned no content (finish ~(~a~)); ~
a safety refusal looks like this" finish)))
      (when (eq finish :length)
        (error 'model-reply-error :finish finish
                                  :message "the reply was cut at the token cap (MICRO_MAX_TOKENS)"))
      (values (or (llm:llm-response-text response) "")
              (if (and (stringp thinking) (plusp (length thinking))) thinking nil)
              (llm:llm-response-usage response)))))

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
  (ignore-errors
   (let ((w (if (model-http-p model)
                (call-with-http (lambda () (llm:context-window (model-backend model) (model-id model))))
                (llm:context-window (model-backend model) (model-id model)))))
     (and (integerp w) w))))

;;; A scripted model for tests and demos

(defclass scripted-model (model)
  ((calls :initform '() :accessor scripted-model-calls
          :documentation "The turns of each call, oldest first.")))

(defun make-scripted-model (replies &key (id "scripted"))
  "A model that answers with REPLIES in order, then with empty replies. A
reply is a string, (text :thinking string), an LLM-RESPONSE used as is, or a
function of the turns that returns one of those."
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
                             (let ((text (if (consp r) (first r) (or r "")))
                                   (thinking (and (consp r) (getf (rest r) :thinking))))
                               (llm:make-llm-response
                                :parts (append (and thinking (list (llm:make-llm-thinking-part :text thinking)))
                                               (list (llm:make-llm-text-part :text text)))
                                :model id
                                :finish-reason :stop
                                :usage (llm:make-llm-usage
                                        :input-tokens 100 :cache-read-tokens 900
                                        :output-tokens (max 1 (ceiling (length text) 4)))))))))))
    (setf model (make-instance 'scripted-model :backend backend :id id
                                               :price '(4 20 0.2 5) :http-p nil))
    model))
