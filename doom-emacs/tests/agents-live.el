;;; tests/agents-live.el -*- lexical-binding: t; -*-
;;
;; Live test of functions/agents.el against the real agent (OpenCode),
;; for bumping the agent-shell pins. Not run by pre-commit: it needs the
;; agent, its login and the network, and takes about a minute.
;;
;;   emacs --batch -Q -l doom-emacs/tests/agents-live.el
;;
;; Start, prompt, stop, resume by id, resume the latest, a failed resume
;; falling back to a new conversation. Its sessions are deleted at the end.

(defvar live-root (expand-file-name ".." (file-name-directory load-file-name)))
(defvar live-failures 0)

;; check.el loads Doom and the packages, and runs the static checks first.
(load (expand-file-name "tests/check.el" live-root) nil t)
(load (expand-file-name "functions/agents.el" live-root) nil t)
;; As config.el sets them.
(setq agent-shell-session-strategy 'new
      agent-shell-session-restore-verbosity 'last)

(defun live-expect (what ok)
  "Report WHAT, a failure unless OK."
  (unless ok (cl-incf live-failures))
  (message "%s %s" (if ok "ok  " "FAIL") what))

(defun live-wait-ready (buf secs)
  "Wait up to SECS until BUF's agent is ready; return its status."
  (let ((end (+ (float-time) secs)))
    (accept-process-output nil 0.5)
    (while (and (< (float-time) end)
                (not (eq (agent-shell-status :shell-buffer buf) 'ready)))
      (accept-process-output nil 0.2))
    (agent-shell-status :shell-buffer buf)))

(defun live-shows-p (buf text)
  "Non-nil if BUF contains TEXT."
  (with-current-buffer buf
    (save-excursion (goto-char (point-min)) (search-forward text nil t))))

(let* ((dir (file-name-as-directory (make-temp-file "agents-live" t)))
       (default-directory dir)
       ids buf id)
  (call-process "git" nil nil nil "init" "-q")
  (unwind-protect
      (cl-letf (((symbol-function '+workspace-list-names) #'ignore))
        (setq buf (my/agent--start-in dir)
              id (agent-shell-session-id :shell-buffer buf))
        (push id ids)
        (live-expect "start: conversation open" (stringp id))
        (live-expect "start: recorded" (equal (my/agent--running-conversation dir)
                                              (cons my/agent-backend id)))
        (my/agent--send buf "Reply with exactly the word PONG. Use no tools.")
        (live-expect "prompt: answered" (and (eq (live-wait-ready buf 90) 'ready)
                                             (live-shows-p buf "PONG")))
        (my/agent--stop (list buf))
        (live-expect "stop: no agent left" (null (my/agent--session-buffers dir)))
        (setq buf (my/agent--start-in dir id))
        (live-expect "resume by id: same conversation"
                     (equal id (agent-shell-session-id :shell-buffer buf)))
        (live-wait-ready buf 30)
        (live-expect "resume by id: history shown" (live-shows-p buf "PONG"))
        (my/agent--stop (list buf))
        (setq buf (my/agent--start-in dir t))
        (live-expect "resume latest: same conversation"
                     (equal id (agent-shell-session-id :shell-buffer buf)))
        (my/agent--stop (list buf))
        (setq buf (my/agent--start-in dir "ses_doesnotexist000000000000"))
        (push (agent-shell-session-id :shell-buffer buf) ids)
        (live-expect "failed resume: new conversation"
                     (and (car ids) (not (equal (car ids) id))))
        (my/agent--stop (list buf)))
    (dolist (session (delq nil ids))
      (call-process "opencode" nil nil nil "session" "delete" session))
    (delete-directory dir t)))

(if (zerop live-failures)
    (message "Agent checks passed")
  (kill-emacs 1))
