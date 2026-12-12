(in-package #:cl-stack-micro)

;;; In-process engines: llama.cpp and vllm.cpp through their llm-protocol
;;; backends, no HTTP. Each comes in a secondary system
;;; (cl-stack-micro/llama-cpp, cl-stack-micro/vllm-cpp) that `cl-repo sync`
;;; installs in a checkout. A system is loaded only when MICRO_BACKEND names
;;; it, so no other run loads its native library.

(defparameter +native-backends+
  '((:llama-cpp
     :system "cl-stack-micro/llama-cpp" :package "LLM-BACKEND-LLAMA-CPP"
     :make "MAKE-LLAMA-CPP-BACKEND" :close "CLOSE-LLAMA-CPP-BACKEND"
     :path-env ("LLAMA_MODEL_PATH" "LLAMA_CPP_MODEL"))
    (:vllm-cpp
     :system "cl-stack-micro/vllm-cpp" :package "LLM-BACKEND-VLLM-CPP"
     :make "MAKE-VLLM-CPP-BACKEND" :close "CLOSE-VLLM-CPP-BACKEND"
     :path-env ("VLLM_MODEL_PATH" "VLLM_CPP_MODEL")))
  "Each in-process backend: the system that brings it, and the backend's
constructor, closer and model-path variables.")

(defparameter +llama-cpp-default-ctx+ 32768
  "llama.cpp context when MICRO_CTX is unset. The backend's own default, 2048
tokens, does not hold the system prompt and a few turns.")

(defparameter +vllm-cpp-default-kv-limit+ 8192
  "Tokens vllm.cpp's default KV pool holds (256 blocks of 32). A longer
MAX-MODEL-LEN needs MICRO_KV_CACHE_BYTES.")

(defun native-kind ()
  "MICRO_BACKEND as a key of +NATIVE-BACKENDS+, or NIL when unset."
  (let ((v (env "MICRO_BACKEND")))
    (when v
      (or (car (find v +native-backends+
                     :key (lambda (e) (string-downcase (symbol-name (car e))))
                     :test #'string-equal))
          (error 'model-config-error
                 :message (format nil "MICRO_BACKEND is llama-cpp or vllm-cpp, not ~s" v))))))

(defun native-model-path (kind)
  "MICRO_MODEL_PATH, else the backend's own variables. It must exist."
  (let* ((entry (rest (assoc kind +native-backends+)))
         (vars (cons "MICRO_MODEL_PATH" (getf entry :path-env)))
         (path (some #'env vars)))
    (unless path
      (error 'model-config-error
             :message (format nil "MICRO_BACKEND=~(~a~) needs MICRO_MODEL_PATH (~a)"
                              kind (if (eq kind :llama-cpp) "a GGUF file" "a model directory"))))
    (unless (probe-file path)
      (error 'model-config-error
             :message (format nil "MICRO_MODEL_PATH: no file or directory ~a" path)))
    path))

(defun model-path-name (path)
  "A short model id for PATH: the file's name, or a directory's last part."
  (let ((p (probe-file path)))
    (if (and p (null (pathname-name p)))
        (or (car (last (pathname-directory p))) path)
        (if p (file-namestring p) path))))

(defun reasoning-parser-from-env (mode)
  "MICRO_REASONING_PARSER for vllm.cpp; none or off for no parser. Unset:
qwen3 in thinking mode (the presets are for Qwen), none in instruct mode."
  (let ((v (env "MICRO_REASONING_PARSER")))
    (cond ((null v) (and (eq mode :thinking) "qwen3"))
          ((member v '("none" "off") :test #'string-equal) nil)
          (t v))))

(defun native-spec (kind mode)
  "→ plist (:args ARGS :id ID :window W) for KIND from the environment. ARGS
go to the backend's constructor. Loads nothing."
  (let* ((path (native-model-path kind))
         (id (or (env "MICRO_MODEL") (model-path-name path)))
         (ctx (env-integer "MICRO_CTX")))
    (when (and ctx (< ctx 1))
      (error 'model-config-error :message "MICRO_CTX must be positive"))
    (ecase kind
      (:llama-cpp
       (let ((n-ctx (or ctx +llama-cpp-default-ctx+)))
         (list :args (list :model-path path :n-ctx n-ctx)
               :id id :window n-ctx)))
      (:vllm-cpp
       (let ((kv (env-integer "MICRO_KV_CACHE_BYTES")))
         (when (and ctx (> ctx +vllm-cpp-default-kv-limit+) (null kv))
           (error 'model-config-error
                  :message (format nil "MICRO_CTX ~d is over the ~d tokens vllm.cpp's default KV pool holds: ~
set MICRO_KV_CACHE_BYTES too" ctx +vllm-cpp-default-kv-limit+)))
         (list :args (append (list :model-path path :enable-prefix-caching :on)
                             (and ctx (list :max-model-len ctx))
                             (and kv (list :kv-cache-memory-bytes kv))
                             (let ((rp (reasoning-parser-from-env mode)))
                               (and rp (list :reasoning-parser rp))))
               :id id :window ctx))))))

(defun wire-extras (extra)
  "EXTRA, a plist with keyword keys, with snake_case string keys, and plist
values as JSON objects. vllm.cpp passes only string keys it does not read
itself into the request; llama.cpp reads either form."
  (loop for (k v) on extra by #'cddr
        for key = (if (keywordp k) (substitute #\_ #\- (string-downcase (symbol-name k))) k)
        append (list key (if (and (consp v) (keywordp (first v)))
                             (let ((h (ht)))
                               (loop for (k2 v2) on (wire-extras v) by #'cddr
                                     do (setf (gethash k2 h) v2))
                               h)
                             v))))

(defun native-settings (mode max-tokens)
  "OPENAI-SETTINGS for MODE with string-keyed extras. MAX-TOKENS NIL: the
engine stops at its context."
  (let ((s (openai-settings mode max-tokens)))
    (setf (llm:llm-settings-extra s) (wire-extras (llm:llm-settings-extra s)))
    s))

(defun load-native-system (name)
  "Load the system NAME quietly. Missing or broken: MODEL-CONFIG-ERROR."
  (handler-case
      (handler-bind ((warning #'muffle-warning))
        (let ((*standard-output* (make-broadcast-stream))
              (*error-output* (make-broadcast-stream)))
          (asdf:load-system name)))
    (asdf:missing-component ()
      (error 'model-config-error
             :message (format nil "~a is not installed: run cl-repo sync in the cl-stack-micro checkout"
                              name)))
    (error (e)
      (error 'model-config-error
             :message (format nil "~a did not load: ~a" name e)))))

(defun native-model-from-env (max-tokens replay)
  "The in-process model MICRO_BACKEND names: MICRO_MODEL_PATH (a GGUF for
llama-cpp, a model directory for vllm-cpp), MICRO_MODEL (id shown, default
the file name), MICRO_CTX (context: llama.cpp n_ctx, default 32768;
vllm.cpp max_model_len), MICRO_KV_CACHE_BYTES (vllm.cpp KV pool),
MICRO_REASONING_PARSER (vllm.cpp), MICRO_MODE as for a server. The engine
loads on the first call and is freed when the session closes."
  (let* ((kind (native-kind))
         (mode (mode-from-env))
         (spec (native-spec kind mode))
         (entry (rest (assoc kind +native-backends+))))
    (load-native-system (getf entry :system))
    (let* ((package (getf entry :package))
           (backend (apply (uiop:find-symbol* (getf entry :make) package) (getf spec :args))))
      (make-model backend
                  :id (getf spec :id)
                  :settings (native-settings mode max-tokens)
                  :http-p nil
                  :provider :openai-compat
                  :replay replay
                  :window (getf spec :window)
                  :closer (symbol-function (uiop:find-symbol* (getf entry :close) package))))))
