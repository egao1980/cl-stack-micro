(defsystem "cl-stack-micro"
  :version "0.13.0"
  :description "Micro agent harness on a live Lisp image: the model's whole reply is Lisp, evaluated over Slynk, with the debugger, history and system prompt as plain image state"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.18.0")
               (:version "repl-backend-slynk" "0.5.0")
               (:version "repl-backend-wasm" "0.6.0")
               (:version "wasm-protocol" "0.16.0")
               (:version "encoding-protocol" "0.16.0")
               (:version "process-protocol" "0.5.1")
               (:version "process-backend-uiop" "0.5.0")
               (:version "llm-protocol" "0.12.0")
               (:version "llm-protocol-openai" "0.10.0")
               (:version "llm-protocol-anthropic" "0.8.0")
               (:version "http-protocol" "0.5.0")
               (:feature (:not :abcl) (:version "http-backend-async" "0.5.2"))
               (:version "event-protocol" "0.4.0")
               (:feature (:not :abcl) (:version "event-backend-libuv" "0.2.9"))
               (:feature :abcl (:version "http-backend-java" "0.1.2"))
               (:feature :ecl "cffi")
               (:version "lisp-source-protocol" "0.2.11")
               (:version "cli-protocol" "0.3.0")
               (:version "cli-backend-clingon" "0.3.0")
               "alexandria"
               "bordeaux-threads"
               "uiop"
               "trivial-garbage")
  ;; spawned images load slynk with ASDF from where this image finds it:
  ;; an install root, never loaded here. The package also carries the
  ;; in-process engines' dependencies, so `cl-repo install cl-stack-micro`
  ;; (not only a checkout's sync) fetches llama.cpp and vllm.cpp too.
  :properties (:cl-repo (:ci (:with ("slynk"))
                         :install (:with ("cl-stack-micro/llama-cpp"
                                          "cl-stack-micro/vllm-cpp"
                                          "cl-stack-micro/tui"
                                          "cl-stack-micro/web"
                                          "cl-stack-micro/iup"))))
  :serial t
  :pathname "src"
  :components ((:file "package")
               (:file "conditions")
               (:file "records")
               (:file "reply")
               (:file "session")
               (:file "image")
               (:file "model")
               (:file "native")
               (:file "thinking")
               (:file "render")
               (:file "display")
               (:file "save")
               (:file "loop")
               (:file "replay")
               (:file "prompt")
               (:file "cli")
               (:file "wat-prompt")
               (:file "wat"))
  :in-order-to ((test-op (test-op "cl-stack-micro/tests"))))

;;; In-process engines. MICRO_BACKEND loads one of these at run time; a
;;; checkout's `cl-repo sync` installs both (it walks every secondary system).

(defsystem "cl-stack-micro/llama-cpp"
  :description "cl-stack-micro on llama.cpp in process (MICRO_BACKEND=llama-cpp)"
  :depends-on ("cl-stack-micro" (:version "llm-backend-llama-cpp" "0.4.0")))

(defsystem "cl-stack-micro/vllm-cpp"
  :description "cl-stack-micro on vllm.cpp in process (MICRO_BACKEND=vllm-cpp)"
  :depends-on ("cl-stack-micro" (:version "llm-backend-vllm-cpp" "0.4.2")))

(defsystem "cl-stack-micro/ui"
  :depends-on ("cl-stack-micro" (:version "ui-protocol" "0.29.0") (:version "ui-layout" "0.7.1"))
  :pathname "src"
  :components ((:file "ui")))

(defsystem "cl-stack-micro/tui"
  :depends-on ("cl-stack-micro/ui" (:version "ui-backend-tui" "0.8.2")
               "ui-backend-tui/layout"
               (:version "tui-backend-tty" "0.2.1")))

(defsystem "cl-stack-micro/web"
  :depends-on ("cl-stack-micro/ui" (:version "ui-backend-webview" "0.10.1") "ui-backend-webview/layout"))

(defsystem "cl-stack-micro/iup"
  :depends-on ("cl-stack-micro/ui" (:version "ui-backend-iup" "0.7.5") "ui-backend-iup/layout"))

(defsystem "cl-stack-micro/tests"
  :depends-on ("cl-stack-micro/tui" "ui-protocol/headless" (:version "rove" "0.15.1"))
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "unit-test")
               (:file "session-test")
               (:file "replay-test")
               (:file "thinking-test")
               (:file "native-test")
               (:file "wat-test")
               (:file "wat-replay-test")
               (:file "ui-test"))
  :perform (test-op (o c)
             (unless (symbol-call :rove :run c)
               (error "tests failed for ~A" (component-name c)))))
