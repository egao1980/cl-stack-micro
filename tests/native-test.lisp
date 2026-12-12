(in-package #:cl-stack-micro/tests)

;;; In-process backends: what the environment turns into, without loading an
;;; engine.

(defparameter +native-vars+
  '("MICRO_BACKEND" "MICRO_MODEL_PATH" "MICRO_MODEL" "MICRO_CTX"
    "MICRO_KV_CACHE_BYTES" "MICRO_REASONING_PARSER" "MICRO_MODE"
    "LLAMA_MODEL_PATH" "LLAMA_CPP_MODEL" "VLLM_MODEL_PATH" "VLLM_CPP_MODEL"))

(defun call-with-env (bindings thunk)
  "THUNK with the native variables cleared, then BINDINGS ((name . value)) set."
  (let ((old (mapcar (lambda (v) (cons v (uiop:getenv v))) +native-vars+)))
    (unwind-protect
         (progn (dolist (v +native-vars+) (setf (uiop:getenv v) ""))
                (loop for (k . v) in bindings do (setf (uiop:getenv k) v))
                (funcall thunk))
      (loop for (k . v) in old do (setf (uiop:getenv k) (or v ""))))))

(defmacro with-env ((&rest bindings) &body body)
  `(call-with-env (list ,@(loop for (k v) on bindings by #'cddr collect `(cons ,k ,v)))
                  (lambda () ,@body)))

(defun call-with-model-file (thunk)
  (uiop:with-temporary-file (:pathname p :type "gguf" :keep nil)
    (funcall thunk (namestring p))))

(deftest native-kind
  #+abcl (skip "ABCL: the JVM cannot set environment variables")
  #-abcl
  (progn
    (ok (null (with-env () (micro::native-kind))))
    (ok (eq :llama-cpp (with-env ("MICRO_BACKEND" "llama-cpp") (micro::native-kind))))
    (ok (eq :vllm-cpp (with-env ("MICRO_BACKEND" "VLLM-CPP") (micro::native-kind))))
    (ok (signals (with-env ("MICRO_BACKEND" "ollama") (micro::native-kind))
                 'micro:model-config-error))))

(deftest native-spec-llama
  #+abcl (skip "ABCL: the JVM cannot set environment variables")
  #-abcl
  (call-with-model-file
   (lambda (path)
     (let ((spec (with-env ("MICRO_MODEL_PATH" path)
                   (micro::native-spec :llama-cpp :thinking))))
       (ok (equal (getf (getf spec :args) :model-path) path))
       (ok (= micro::+llama-cpp-default-ctx+ (getf (getf spec :args) :n-ctx)))
       (ok (= micro::+llama-cpp-default-ctx+ (getf spec :window)))
       (ok (equal (file-namestring path) (getf spec :id))))
     (testing "MICRO_CTX and MICRO_MODEL"
       (let ((spec (with-env ("MICRO_MODEL_PATH" path "MICRO_CTX" "65536" "MICRO_MODEL" "qwen")
                     (micro::native-spec :llama-cpp :thinking))))
         (ok (= 65536 (getf (getf spec :args) :n-ctx)))
         (ok (equal "qwen" (getf spec :id)))))
     (testing "the backend's own variable"
       (ok (equal path (getf (getf (with-env ("LLAMA_MODEL_PATH" path)
                                     (micro::native-spec :llama-cpp :thinking))
                                   :args)
                             :model-path)))))))

(deftest native-spec-vllm
  #+abcl (skip "ABCL: the JVM cannot set environment variables")
  #-abcl
  (call-with-model-file
   (lambda (path)
     (let ((args (getf (with-env ("MICRO_MODEL_PATH" path)
                         (micro::native-spec :vllm-cpp :thinking))
                       :args)))
       (ok (equal "qwen3" (getf args :reasoning-parser)))
       (ok (eq :on (getf args :enable-prefix-caching)))
       (ok (null (getf args :max-model-len))))
     (ok (null (getf (getf (with-env ("MICRO_MODEL_PATH" path)
                             (micro::native-spec :vllm-cpp :instruct))
                           :args)
                     :reasoning-parser)))
     (ok (null (getf (getf (with-env ("MICRO_MODEL_PATH" path "MICRO_REASONING_PARSER" "none")
                             (micro::native-spec :vllm-cpp :thinking))
                           :args)
                     :reasoning-parser)))
     (testing "a context past the default KV pool needs its size"
       (ok (signals (with-env ("MICRO_MODEL_PATH" path "MICRO_CTX" "32768")
                      (micro::native-spec :vllm-cpp :thinking))
                    'micro:model-config-error))
       (let ((spec (with-env ("MICRO_MODEL_PATH" path "MICRO_CTX" "32768"
                              "MICRO_KV_CACHE_BYTES" "4000000000")
                     (micro::native-spec :vllm-cpp :thinking))))
         (ok (= 32768 (getf (getf spec :args) :max-model-len)))
         (ok (= 4000000000 (getf (getf spec :args) :kv-cache-memory-bytes)))
         (ok (= 32768 (getf spec :window))))))))

(deftest native-spec-errors
  #+abcl (skip "ABCL: the JVM cannot set environment variables")
  #-abcl
  (progn
    (ok (signals (with-env () (micro::native-spec :llama-cpp :thinking))
                 'micro:model-config-error))
    (ok (signals (with-env ("MICRO_MODEL_PATH" "/nonexistent/model.gguf")
                   (micro::native-spec :llama-cpp :thinking))
                 'micro:model-config-error))
    (call-with-model-file
     (lambda (path)
       (ok (signals (with-env ("MICRO_MODEL_PATH" path "MICRO_CTX" "lots")
                      (micro::native-spec :llama-cpp :thinking))
                    'micro:model-config-error))))))

(defun getf-string (plist key)
  (loop for (k v) on plist by #'cddr when (equal k key) return v))

(deftest wire-extras
  (let ((w (micro::wire-extras '(:top-k 20 :presence-penalty 1.5
                                 :chat-template-kwargs (:enable-thinking nil)))))
    (ok (equal 20 (getf-string w "top_k")))
    (ok (equal 1.5 (getf-string w "presence_penalty")))
    (let ((kwargs (getf-string w "chat_template_kwargs")))
      (ok (hash-table-p kwargs))
      (ok (multiple-value-bind (v present) (gethash "enable_thinking" kwargs)
            (and present (null v))))))
  (let ((s (micro::native-settings :instruct 100)))
    (ok (= 100 (llm:llm-settings-max-tokens s)))
    (ok (every #'stringp (loop for k in (llm:llm-settings-extra s) by #'cddr collect k)))))

(deftest model-window-and-close
  (let* ((closed 0)
         (m (micro:make-model (llm:make-mock-llm-backend :default-model "m")
                              :http-p nil :window 4096
                              :closer (lambda (b) (declare (ignore b)) (incf closed)))))
    (ok (= 4096 (micro::model-window m)))
    (micro::close-model m)
    (ok (= 1 closed))
    (ok (null (micro::close-model nil)))))
