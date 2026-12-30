(defpackage #:cl-stack-micro
  (:use #:cl)
  (:nicknames #:micro)
  (:local-nicknames (#:repl #:repl-protocol)
                    (#:llm #:llm-protocol)
                    (#:src #:lisp-source-protocol))
  (:export
   ;; conditions
   #:micro-error
   #:micro-error-message
   #:model-config-error
   #:image-start-error
   #:image-save-error
   ;; records
   #:record-kind
   #:record-value
   #:make-record
   #:records-to-turns
   ;; replies
   #:strip-fence
   #:comment-lines
   #:reply-code
   #:split-forms
   ;; models
   #:model
   #:model-backend
   #:model-id
   #:model-settings
   #:model-from-env
   #:make-model
   #:make-scripted-model
   #:scripted-model-calls
   #:model-price
   ;; sessions
   #:session
   #:make-session
   #:start-session
   #:close-session
   #:with-session
   #:session-directory
   #:session-connection
   #:session-model
   #:session-log-path
   #:session-output-hook
   #:session-display-hook
   #:session-input-hook
   #:session-cost
   #:session-debug-depth
   #:run-prompt
   #:run-user-code
   #:run-step
   #:image-eval
   #:image-history
   #:image-system
   #:save-session
   #:resume-session
   #:replay-session
   #:replay-error
   #:replay-divergence
   #:replay-divergence-code
   #:replay-divergence-logged-depth
   #:replay-divergence-depth
   #:stop-replay
   #:+system-prompt+
   #:*max-steps*
   #:*max-debug-depth*
   ;; front end
   #:main
   #:run-headless
   #:run-interactive
   #:model-reply-error
   #:model-reply-error-finish
   #:*display-cap*
   #:session-language
   #:+wat-system-prompt+
   #:+wat-start-module+
   #:make-ui-program
   #:run-ui))
