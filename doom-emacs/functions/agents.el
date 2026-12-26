;;; functions/agents.el -*- lexical-binding: t; -*-
;;
;; Agent workflow for Doom Emacs + agent-shell (ACP) + Magit.
;;
;;   One task = one branch + one worktree + one Doom workspace + one agent.
;;
;; Agents speak the Agent Client Protocol through agent-shell; the agent is
;; chosen by `my/agent-backend' (OpenCode now, any agent-shell config later).
;; Worktrees live inside each repo at .worktrees/BRANCH (ignored via
;; .git/info/exclude) and task files live in the main repo's .ai.code.files/
;; (linked into each worktree), so task notes survive restarts and backend
;; switches.
;;
;; Keys (SPC j = "jobs"):
;;   SPC j n  new task          SPC j f  finish task (after merging)
;;   SPC j g  Magit for this task's worktree
;;   SPC j e  file tree for this task's worktree
;;   SPC j l  restore the layout (agent, tree, dashboard)
;;   SPC j z  zoom the current window, again to restore
;;   SPC j r  resume agent here, or restart the one running
;;   SPC j R  resume agents in all task workspaces
;;   SPC j p  pick an earlier conversation for this checkout
;;   SPC j h  repo home (main checkout, for questions)
;;   SPC j c  clean up finished dispatched tasks
;;   SPC j s  scratch agent     SPC j a  one-off question, no session
;;   SPC j d  sessions dashboard  SPC j j  jump to a workspace
;;
;; `my/agent-task-start' is the non-interactive start, for agentfiles
;; dispatch (emacsclient --eval).

(require 'cl-lib)
(require 'seq)
(require 'map)
(require 'server)

(declare-function my/agent-history "history")
(declare-function my/agent-history-archive "history" (dir))

(defvar my/agent-scratch-dir (expand-file-name "~/scratch/")
  "Folder used by the throwaway scratch agent.")

(defvar my/ask-program '("opencode" "run" "--archived")
  "Command used by `my/ask'. The question is appended as the last argument.
For Claude Code, use \\='(\"claude\" \"-p\").")

;;; Backend

(defvar my/agent-backend 'opencode
  "The agent new sessions start with: a key of `my/agent-backends'.")

(defconst my/agent-backends
  '((opencode . agent-shell-opencode-make-agent-config)
    (claude-code . agent-shell-anthropic-make-claude-code-config))
  "Agents, each (KEY . FUNCTION returning its agent-shell config).
Conversations are recorded with their KEY: one recorded under another
backend is never resumed.")

(defun my/agent--config ()
  "Return the agent-shell config of `my/agent-backend'."
  (require 'agent-shell)
  (funcall (or (alist-get my/agent-backend my/agent-backends)
               (user-error "Unknown agent backend %s" my/agent-backend))))

;; Warn at load time if an agent-shell upgrade removes an integration API
;; or a private entry point used here.
(defconst my/agent-agent-shell-functions
  '(agent-shell--start
    agent-shell-buffers
    agent-shell-busy-submit-queue
    agent-shell-fork
    agent-shell-insert
    agent-shell-permission-allow-always
    agent-shell-session-id
    agent-shell-status
    agent-shell-subscribe-to
    agent-shell-viewport--buffer
    agent-shell-viewport--shell-buffer)
  "The agent-shell functions this file calls.")

(defun my/agent-check-agent-shell ()
  "Warn about agent-shell functions or state this file uses that are gone."
  (when-let* ((missing (append (seq-remove #'fboundp my/agent-agent-shell-functions)
                               (unless (boundp 'agent-shell--state)
                                 '(agent-shell--state)))))
    (display-warning
     'my/agent
     (format "agent-shell no longer defines: %s (used in functions/agents.el)"
             (mapconcat #'symbol-name missing ", ")))))

(after! agent-shell (my/agent-check-agent-shell))

;;; Helpers

(defun my/agent--repo-root ()
  "Return the main checkout of the current repository (never a worktree)."
  (require 'magit)
  (let ((common (magit-git-string "rev-parse" "--path-format=absolute"
                                  "--git-common-dir")))
    (unless common
      (user-error "Not inside a Git repository"))
    (file-name-as-directory
     (file-name-directory (directory-file-name common)))))

(defun my/agent--repo-name (root)
  "Return the repository name for ROOT."
  (let ((name (file-name-nondirectory (directory-file-name root))))
    (if (string-suffix-p ".git" name) (substring name 0 -4) name)))

(defvar my/agent-worktrees-dir ".worktrees"
  "Folder inside each repo's main checkout that holds its task worktrees.")

(defvar my/agent-task-dir ".ai.code.files"
  "Folder inside each repo's main checkout that holds the task files.
Named after ai-code, which made the first ones.")

(defun my/agent--worktree-path (root branch)
  "Return the worktree path for BRANCH inside the main checkout ROOT."
  (expand-file-name branch (expand-file-name my/agent-worktrees-dir root)))

(defun my/agent--exclude (root &rest entries)
  "Make Git ignore ENTRIES in ROOT and its worktrees, via .git/info/exclude.
This is a local ignore list: it isn't committed, so teammates are unaffected."
  (let ((exclude (expand-file-name ".git/info/exclude" root)))
    (make-directory (file-name-directory exclude) t)
    (with-temp-buffer
      (when (file-exists-p exclude)
        (insert-file-contents exclude))
      (let ((changed nil))
        (dolist (entry entries)
          (goto-char (point-min))
          (unless (re-search-forward (concat "^" (regexp-quote entry) "$") nil t)
            (goto-char (point-max))
            (unless (bolp) (insert "\n"))
            (insert entry "\n")
            (setq changed t)))
        (when changed
          (write-region (point-min) (point-max) exclude nil 'silent))))))

(defun my/agent--create-worktree (root branch start-point &optional detach)
  "Create BRANCH from START-POINT in a worktree under ROOT/.worktrees/.
Reuse BRANCH if it already exists. With DETACH, BRANCH only names the
folder: its HEAD is detached at START-POINT. Return the worktree path."
  (let ((default-directory root)
        (path (my/agent--worktree-path root branch)))
    (when (file-exists-p path)
      (user-error "%s already exists" path))
    ;; Worktrees and task files stay out of Git.
    (my/agent--exclude root
                       (concat "/" my/agent-worktrees-dir "/")
                       (concat "/" my/agent-task-dir "/"))
    (make-directory (file-name-directory (directory-file-name path)) t)
    (unless (zerop (cond (detach (magit-call-git "worktree" "add" "--detach"
                                                 path start-point))
                         ((magit-ref-exists-p (concat "refs/heads/" branch))
                          (magit-call-git "worktree" "add" path branch))
                         (t (magit-call-git "worktree" "add" "-b" branch
                                            path start-point))))
      (user-error "git worktree add failed; see the *magit-process* buffer"))
    path))

(defun my/agent--read-task-name ()
  "Read a task name and turn it into a branch and worktree name."
  (let* ((name (read-string "Task name: "))
         (branch (string-trim
                  (replace-regexp-in-string "[^a-z0-9]+" "-" (downcase name))
                  "-" "-")))
    (when (string-empty-p branch)
      (user-error "Task name needs at least one letter or digit"))
    branch))

;;; Agent buffers

(defvar-local my/agent--side-chat nil
  "Dashboard ID of the parent chat, `codex' for a Codex side chat, or nil.")

(defun my/agent--side-chat-p (buffer-or-name &rest _)
  "Return non-nil if BUFFER-OR-NAME is a side chat shell or viewport."
  (when-let* ((buffer (get-buffer buffer-or-name)))
    (with-current-buffer buffer
      (or my/agent--side-chat
          (when (derived-mode-p 'agent-shell-viewport-view-mode
                                'agent-shell-viewport-edit-mode)
            (when-let* ((shell (agent-shell-viewport--shell-buffer buffer)))
              (buffer-local-value 'my/agent--side-chat shell)))))))

(defun my/agent--live-p (buffer)
  "Non-nil if the agent of agent-shell BUFFER is starting or running.
Not once its shell failed (e.g. a resume was refused) or its process died."
  (and (buffer-live-p buffer)
       (not (eq (agent-shell-status :shell-buffer buffer) 'failed))
       (let ((process (map-nested-elt (buffer-local-value 'agent-shell--state
                                                          buffer)
                                      '(:client :process))))
         (or (null process) (process-live-p process)))))

(defun my/agent--buffers (dir live &optional include-side-chats)
  "Return the agent buffers in DIR that are LIVE, or exited.
Omit side chats unless INCLUDE-SIDE-CHATS is non-nil."
  (when (featurep 'agent-shell)
    (let ((target (file-name-as-directory (file-truename dir))))
      (seq-filter
       (lambda (buf)
         (and (or include-side-chats
                  (not (buffer-local-value 'my/agent--side-chat buf)))
              (eq (not live) (not (my/agent--live-p buf)))
              (string= (file-name-as-directory
                        (file-truename (buffer-local-value 'default-directory buf)))
                       target)))
       (agent-shell-buffers)))))

(defun my/agent--session-buffers (dir)
  "Return the live workspace agent buffers rooted at DIR."
  (my/agent--buffers dir t))

(defun my/agent--panel-buffer-p (buffer)
  "Non-nil if BUFFER belongs in a panel: an agent, a file tree or the dashboard."
  (with-current-buffer buffer
    (and (derived-mode-p 'agent-shell-mode 'agent-shell-viewport-view-mode
                         'agent-shell-viewport-edit-mode 'treemacs-mode
                         'my/agent-dashboard-mode)
         (not (my/agent--side-chat-p buffer)))))

(defun my/agent--display-side-chat (buffer alist)
  "Display side chat BUFFER in an editor window using ALIST."
  (let* ((windows (seq-remove (lambda (win)
                                (or (window-parameter win 'window-side)
                                    (window-dedicated-p win)))
                              (window-list nil 'nomini)))
         (visible (get-buffer-window buffer))
         (window (if (memq visible windows) visible (car windows))))
    (when window
      (with-selected-window window
        (display-buffer-same-window buffer alist)))))

(add-to-list 'display-buffer-alist
             '(my/agent--side-chat-p
               (my/agent--display-side-chat display-buffer-pop-up-window)
               (window-width . nil)
               (preserve-size . nil)
               (dedicated . nil)))

(defun my/agent--display-in-file-window (buffer alist)
  "From a dedicated panel, display BUFFER in an existing editor window."
  (when (and (window-parameter nil 'window-side)
             (window-dedicated-p)
             (my/agent--panel-buffer-p (window-buffer))
             (with-current-buffer buffer
               (or buffer-file-name (derived-mode-p 'dired-mode 'magit-status-mode))))
    (or (display-buffer-reuse-window buffer alist)
        (display-buffer-use-some-window buffer (cons '(some-window . mru) alist)))))

;; Try this after command-specific actions, before Emacs falls back to splitting.
(setf (car display-buffer-base-action)
      (cons #'my/agent--display-in-file-window
            (remq #'my/agent--display-in-file-window
                  (ensure-list (car display-buffer-base-action)))))

(defun my/agent--show-agent (buffer)
  "Show agent BUFFER without selecting it; return the window."
  (save-selected-window
    (display-buffer buffer agent-shell-display-action)))

(defun my/agent--send (buffer text)
  "Send TEXT to agent BUFFER, queued while it is busy."
  (if (eq (agent-shell-status :shell-buffer buffer) 'ready)
      (agent-shell-insert :text text :submit t :no-focus t :shell-buffer buffer)
    (with-current-buffer buffer
      (agent-shell-busy-submit-queue text))))

;;;; Permissions

;; Dispatched agents run unattended: their workspace says so, and their
;; shell then grants every permission the agent asks for.
(defvar-local my/agent-auto-approve nil
  "Non-nil in an agent shell that grants every permission request.")

(defun my/agent-permission-responder (permission)
  "Grant PERMISSION in shells with `my/agent-auto-approve'; else ask."
  (and my/agent-auto-approve
       (agent-shell-permission-allow-always permission)))

;;;; Idle time

(defvar-local my/agent--status-since nil
  "When the agent shell's status (busy, ready...) last changed.")

(defun my/agent--idle-seconds (dir)
  "Return how long the agent in DIR has waited for input, nil while it works."
  (when-let* ((buf (car (my/agent--session-buffers dir)))
              ((eq (agent-shell-status :shell-buffer buf) 'ready))
              (since (buffer-local-value 'my/agent--status-since buf)))
    (- (float-time) since)))

;;;; Conversations

(defun my/agent-btw ()
  "Open a side chat in the editor area, or choose among existing ones.
A new side chat forks the current chat or the workspace's agent."
  (interactive)
  (require 'agent-shell)
  (let* ((current-chat (when (derived-mode-p 'agent-shell-mode
                                             'agent-shell-viewport-view-mode
                                             'agent-shell-viewport-edit-mode)
                         (current-buffer)))
         (dir (if current-chat
                  (buffer-local-value 'default-directory
                                      (or (agent-shell-viewport--shell-buffer current-chat)
                                          current-chat))
                (my/agent--current-dir)))
         (chats (mapcar (lambda (buf) (cons (buffer-name buf) buf))
                        (seq-filter #'my/agent--side-chat-p
                                    (my/agent--buffers dir t t))))
         (choice (when chats
                   (let ((name (completing-read "By the way: "
                                                (cons '("[New side chat]") chats)
                                                nil t nil nil (caar chats))))
                     (cdr (assoc name chats))))))
    (if choice
        (progn
          (unless (my/agent--live-p choice)
            (user-error "That side chat is no longer running"))
          (select-window
           (my/agent--show-agent
            (or (agent-shell-viewport--buffer :shell-buffer choice :existing-only t)
                choice))))
      (let* ((source (or current-chat
                         (car (my/agent--session-buffers dir))
                         (user-error "No agent running here; start one with SPC j r")))
             (parent (my/agent--dashboard-buffer-id
                      (or (agent-shell-viewport--shell-buffer source) source)))
             (agent-shell-mode-hook
              (cons (lambda () (setq my/agent--side-chat parent)) agent-shell-mode-hook)))
        (with-current-buffer source
          (agent-shell-fork))))))

(defun my/agent-codex ()
  "Open or return to a Codex side chat for the current checkout."
  (interactive)
  (require 'agent-shell)
  (require 'agent-shell-openai)
  (let* ((dir (my/agent--current-dir))
         (buf (or (seq-find (lambda (buf)
                              (eq (buffer-local-value 'my/agent--side-chat buf)
                                  'codex))
                            (my/agent--buffers dir t t))
                  (let ((shell (agent-shell--start
                                :config (agent-shell-openai-make-codex-config)
                                :cwd dir
                                :no-focus t
                                :new-session t
                                :session-strategy 'new)))
                    (with-current-buffer shell
                      (setq my/agent--side-chat 'codex))
                    shell))))
    (select-window
     (my/agent--show-agent
      (or (agent-shell-viewport--buffer :shell-buffer buf :existing-only t)
          buf)))))

;; Resuming the latest conversation takes the newest in the directory,
;; wherever it ran: a chat opened in a terminal there, or one picked in
;; another agent, would replace the workspace's own after a restart. Each
;; workspace therefore records the conversation its agent runs, and resumes
;; that one.
(defun my/agent--running-conversation (dir)
  "Return (BACKEND . ID) of the conversation the agent in DIR runs, or nil."
  (when-let* ((buf (car (my/agent--session-buffers dir)))
              (id (agent-shell-session-id :shell-buffer buf)))
    (cons (buffer-local-value 'my/agent--backend buf) id)))

(defvar-local my/agent--backend nil
  "The `my/agent-backend' an agent shell was started with.")

(defun my/agent-record-conversations (&rest _)
  "Record on each workspace the conversation its agent runs.
Saved with the session; a workspace whose agent isn't running keeps the
conversation recorded before."
  (dolist (persp (delq nil (persp-persps)))
    (when-let* ((dir (persp-parameter 'my/agent-dir persp))
                (conversation (my/agent--running-conversation dir)))
      (set-persp-parameter 'my/agent-dashboard-cleared nil persp)
      (set-persp-parameter 'my/agent-conversation conversation persp))))

(add-hook 'persp-before-save-state-to-file-functions
          #'my/agent-record-conversations)

;; `systemctl --user stop emacs' stops the agents together with Emacs, so
;; they can be gone when the session is saved on exit: keep the record fresh.
(defvar my/agent-record-timer nil)

(when (timerp my/agent-record-timer)
  (cancel-timer my/agent-record-timer))
(setq my/agent-record-timer
      (run-with-idle-timer 15 t #'my/agent-record-conversations))

(defun my/agent--conversation (dir &optional workspace)
  "Return what to resume in DIR: the id of the conversation its agent runs,
else the one recorded on WORKSPACE (default: current) by the same backend,
else t (the newest in DIR)."
  (let ((recorded (when-let* ((persp (if workspace (persp-get-by-name workspace)
                                       (get-current-persp)))
                              ((perspective-p persp)))
                    (persp-parameter 'my/agent-conversation persp)))
        (running (my/agent--running-conversation dir)))
    (or (and (eq (car running) my/agent-backend) (cdr running))
        (and (consp recorded)
             (eq (car recorded) my/agent-backend)
             (cdr recorded))
        t)))

;;;; Starting

(defvar my/agent-start-wait 20
  "Seconds an agent gets to start and open or resume its conversation.")

(defun my/agent--workspace-auto-p (dir)
  "Non-nil if DIR's workspace runs its agent unattended (see dispatch)."
  (when-let* ((name (my/agent--workspace-for dir)))
    (persp-parameter 'my/agent-auto (persp-get-by-name name))))

(defun my/agent--launch (dir continue &optional background)
  "Start an agent rooted at DIR, without waiting for it; return its buffer.
CONTINUE t resumes the newest conversation in DIR, a string the one with
that id, nil starts a new one. It shows in its panel, unless BACKGROUND."
  (require 'agent-shell)
  ;; An exited agent's buffer would otherwise pass for DIR's agent.
  (let ((kill-buffer-query-functions nil))
    (mapc #'kill-buffer (my/agent--buffers dir nil)))
  (let* ((default-directory (file-name-as-directory (expand-file-name dir)))
         (backend my/agent-backend)
         (buf (agent-shell--start :config (my/agent--config)
                                  :cwd default-directory
                                  :no-focus t
                                  :new-session t
                                  :session-strategy (if (eq continue t) 'latest 'new)
                                  :session-id (and (stringp continue) continue))))
    (with-current-buffer buf
      (setq my/agent--backend backend
            my/agent-auto-approve (my/agent--workspace-auto-p dir)
            my/agent--status-since (float-time)))
    (agent-shell-subscribe-to
     :shell-buffer buf
     :event 'status-changed
     :on-event (lambda (_)
                 (when (buffer-live-p buf)
                   (with-current-buffer buf
                     (setq my/agent--status-since (float-time))))))
    (unless background
      (my/agent--show-agent buf))
    buf))

(defun my/agent--up-p (dir)
  "Non-nil if the agent in DIR has its conversation open."
  (seq-some (lambda (buf) (agent-shell-session-id :shell-buffer buf))
            (my/agent--session-buffers dir)))

(defun my/agent--await (dirs)
  "Wait until the agents in DIRS are up or gone; return the DIRS without one.
Waits `my/agent-start-wait' seconds at most."
  (let ((deadline (+ (float-time) my/agent-start-wait))
        pending)
    (while (and (setq pending (seq-remove #'my/agent--up-p dirs))
                (seq-some #'my/agent--session-buffers pending)
                (< (float-time) deadline))
      (accept-process-output nil 0.1))
    pending))

(defun my/agent--exit-reason (dir)
  "Return why the agent in DIR failed, or nil."
  (when-let* ((dead (car (my/agent--buffers dir nil))))
    (map-elt (buffer-local-value 'agent-shell--state dead) :failure)))

(defun my/agent--launch-fresh (dir &optional background)
  "Start a new conversation in DIR after resuming one there failed."
  (let ((why (my/agent--exit-reason dir)))
    (my/agent--launch dir nil background)
    (when (my/agent--await (list dir))
      (user-error "The agent didn't start in %s" dir))
    (message "New conversation in %s: %s" dir (or why "resuming failed"))))

(defun my/agent--start-in (dir &optional resume)
  "Start an agent rooted at DIR and wait until it is up; return its buffer.
With RESUME, continue a conversation (see `my/agent--launch'), or start a
new one when that fails."
  (my/agent--launch dir resume)
  (when (my/agent--await (list dir))
    (if resume
        (my/agent--launch-fresh dir)
      (user-error "The agent didn't start in %s: %s" dir
                  (or (my/agent--exit-reason dir) "no reason shown"))))
  (car (my/agent--session-buffers dir)))

(defun my/agent--stop (buffers)
  "Kill the agent BUFFERS and wait until their processes are gone."
  (let ((procs (delq nil (mapcar (lambda (buf)
                                   (map-nested-elt
                                    (buffer-local-value 'agent-shell--state buf)
                                    '(:client :process)))
                                 buffers)))
        (kill-buffer-query-functions nil)
        (tries 100))
    (mapc #'kill-buffer buffers)
    (while (and (seq-some #'process-live-p procs) (> (cl-decf tries) 0))
      (accept-process-output nil 0.05))))

;;;; Task files

;; A task file is the prompt notebook: write under a heading, C-c C-c sends
;; that entry to the workspace's agent. The real file is in the main
;; checkout's task folder, linked into the worktree, so it outlives it.

(defun my/agent--task-file (dir)
  "Return the task file linked into worktree DIR, or nil."
  (seq-find #'file-symlink-p (directory-files dir t "\\.org\\'")))

(defun my/agent--create-task-file (root path branch)
  "Create a task file for BRANCH, linked into PATH; return the link.
The real file lives in ROOT's `my/agent-task-dir', so it outlives the
worktree."
  (let* ((name (format "task_%s_%s.org" (format-time-string "%Y%m%d")
                       (replace-regexp-in-string "[^[:alnum:]]+" "_" branch)))
         (file (expand-file-name name (expand-file-name my/agent-task-dir root)))
         (link (expand-file-name name path)))
    (make-directory (file-name-directory file) t)
    (unless (file-exists-p file)
      (with-temp-file file
        (insert "#+TITLE: " branch "\n\n* ")))
    (my/agent--exclude root (concat "/" name))
    (unless (file-exists-p link)
      (make-symbolic-link file link))
    link))

(defun my/agent--task-file-p ()
  "Non-nil if the current buffer visits a task file."
  (and buffer-file-name
       (string-match-p (concat "/" (regexp-quote my/agent-task-dir)
                               "/[^/]+\\.org\\'")
                       (file-truename buffer-file-name))))

(defun my/agent-send-entry ()
  "Send the Org entry at point, heading and body, to the workspace's agent."
  (interactive)
  (require 'org)
  (let* ((dir (my/agent--current-dir))
         (buf (or (car (my/agent--session-buffers dir))
                  (user-error "No agent running in %s; start one with SPC j r"
                              dir)))
         (text (save-excursion
                 (org-back-to-heading t)
                 (string-trim (buffer-substring-no-properties
                               (point) (progn (org-end-of-subtree t t)
                                              (point)))))))
    (my/agent--send buf text)
    (my/agent--show-agent buf)
    (message "Sent to %s" (buffer-name buf))))

(defun my/agent-task-file-send-h ()
  "In a task file, make C-c C-c send the entry at point to the agent."
  (when (my/agent--task-file-p)
    (my/agent-send-entry)
    t))

(add-hook 'org-ctrl-c-ctrl-c-hook #'my/agent-task-file-send-h)

;;;; Sessions dashboard

;; One row per task or home workspace, and per agent without one: its
;; status, how long it has waited, and its conversation.

(defvar my/agent-dashboard-buffer-name "*Agents*")

(defvar my/agent-dashboard-server-host (unless (file-exists-p "/.dockerenv") "hetz")
  "SSH host for the server section, or nil inside the worker.")

(defvar my/agent--server-snapshot 'loading)
(defvar my/agent--server-request nil)

(defvar-local my/agent-dashboard-pinned nil
  "Non-nil if this agent without a workspace is pinned in the dashboard.")

(defvar-local my/agent-dashboard-cleared nil
  "Non-nil if this exited agent was removed from the dashboard.")

(defvar-local my/agent--dashboard-id nil
  "Identity of this agent buffer in server snapshots.")

(defun my/agent--dashboard-buffer-id (buffer)
  "Return an ID that identifies BUFFER even if its name changes."
  (with-current-buffer buffer
    (or my/agent--dashboard-id
        (setq my/agent--dashboard-id
              (format "%s:%s:%s" (emacs-pid) (float-time before-init-time)
                      (gensym "agent-"))))))

(defun my/agent--dashboard-entries ()
  "Return the dashboard's rows: ((DIR . BUFFER) [COLUMNS]) for each agent."
  (let ((rows nil)
        (seen nil))
    (dolist (name (+workspace-list-names))
      (when-let* ((dir (my/agent--workspace-dir name)))
        (let ((buf (car (my/agent--session-buffers dir)))
              (persp (persp-get-by-name name)))
          (when (and buf (persp-parameter 'my/agent-dashboard-cleared persp))
            (set-persp-parameter 'my/agent-dashboard-cleared nil persp))
          (push buf seen)
          (unless (persp-parameter 'my/agent-dashboard-cleared persp)
            (push (my/agent--dashboard-row name dir buf) rows)))))
    (dolist (buf (and (featurep 'agent-shell) (agent-shell-buffers)))
      (unless (or (memq buf seen)
                  (and (buffer-local-value 'my/agent-dashboard-cleared buf)
                       (not (my/agent--live-p buf))))
        (push (my/agent--dashboard-row
               nil (buffer-local-value 'default-directory buf) buf)
              rows)))
    (nreverse rows)))

(defun my/agent--dashboard-workspace-label (workspace dir)
  "Show the current branch for home checkout DIR, or use WORKSPACE."
  (or (when (and workspace (file-directory-p dir))
        (require 'magit)
        (let ((default-directory dir))
          (pcase (magit-git-lines "rev-parse" "--path-format=absolute"
                                  "--git-dir" "--git-common-dir"
                                  "--symbolic-full-name" "HEAD")
            (`(,git-dir ,common-dir ,head)
             ;; Linked worktrees keep their task names, including detached ones.
             (when (equal git-dir common-dir)
               (format "%s:%s" (my/agent--repo-name dir)
                       (string-remove-prefix "refs/heads/" head)))))))
      workspace
      "-"))

(defun my/agent--dashboard-row (workspace dir buf)
  "Return the dashboard row for WORKSPACE, its checkout DIR and agent BUF."
  (let* ((pinned (if workspace
                     (persp-parameter 'my/agent-dashboard-pinned (persp-get-by-name workspace))
                   (and buf (buffer-local-value 'my/agent-dashboard-pinned buf))))
         (live (and buf (my/agent--live-p buf)))
         (status (cond ((null buf) 'none)
                       (live (agent-shell-status :shell-buffer buf))
                       (t 'exited)))
         (activity (and live (agent-shell-last-activity-time :shell-buffer buf)))
         (side-chat (and buf (buffer-local-value 'my/agent--side-chat buf)))
         (parent (if (stringp side-chat) side-chat
                   ;; Side chats already open at reload only have a flag.
                   (when-let* ((side-chat)
                               (main (car (my/agent--session-buffers dir))))
                     (my/agent--dashboard-buffer-id main))))
         (idle (when (eq status 'ready)
                 (let ((since (buffer-local-value 'my/agent--status-since buf)))
                   (when (or since activity)
                     (- (float-time) (max (or since 0) (float-time (or activity 0))))))))
         ;; Active agents lead; sessions without an idle time follow idle agents.
         (sort-key (cond ((memq status '(busy blocked)) (- (float-time (or activity 1))))
                         (idle idle)
                         (t 1.0e+INF))))
    (list (cons dir buf)
          (vector (propertize (if pinned "*" " ")
                              'my/agent-workspace workspace
                              'my/agent-row-key (and buf (my/agent--dashboard-buffer-id buf))
                              'my/agent-parent-key parent)
                  (my/agent--dashboard-workspace-label workspace dir)
                  (my/agent--dashboard-status (symbol-name status))
                  (propertize (cond ((null idle) " ")
                                    ((< idle 3600) (format "%dm" (/ idle 60)))
                                    (t (format "%dh" (/ idle 3600))))
                              'my/agent-idle-order sort-key)
                  "Local"
                  (cond ((null buf) (abbreviate-file-name dir))
                        (side-chat
                         (concat "By the way: " (buffer-name buf)))
                        (t (buffer-name buf)))))))

(defun my/agent--dashboard-status (status)
  "Return the dashboard label for the STATUS string."
  (propertize status 'face
              (pcase status
                ("blocked" 'warning)
                ((or "exited" "failed") 'error)
                ("busy" 'success)
                (_ 'shadow))))

(defconst my/agent--server-snapshot-form
  ;; Use the running daemon's local rows; only send plain display data back.
  '(mapcar
    (lambda (row)
      (let* ((cols (cadr row))
             (idle (aref cols 3))
             (buf (cdar row)))
        (vector (get-text-property 0 'my/agent-workspace (aref cols 0))
                (substring-no-properties (aref cols 1))
                (substring-no-properties (aref cols 2))
                (when buf (substring-no-properties (aref cols 5)))
                (substring-no-properties idle)
                (get-text-property 0 'my/agent-idle-order idle)
                (when (and buf (fboundp 'my/agent--dashboard-buffer-id))
                  (my/agent--dashboard-buffer-id buf))
                (get-text-property 0 'my/agent-parent-key (aref cols 0)))))
    (my/agent--dashboard-entries)))

(defconst my/agent--server-terminal-script
  "container=$1
client_dir=$(docker exec -u user \"$container\" mktemp -d /tmp/doom-agent-client.XXXXXXXX) || exit
cleanup() {
    docker exec -u user \"$container\" sh -c '
        if [ -f \"$1/pid\" ] && read -r pid < \"$1/pid\" &&
            grep -zFxq \"DOOM_AGENT_CLIENT=$1\" \"/proc/$pid/environ\"; then
            kill -TERM \"$pid\"
        fi
        rm -f -- \"$1/pid\"
        rmdir -- \"$1\"
    ' sh \"$client_dir\" </dev/null >/dev/null 2>&1
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 143' TERM
docker exec -it -e TERM=xterm-256color -e \"DOOM_AGENT_CLIENT=$client_dir\" -u user \"$container\" sh -c '
    printf \"%s\\n\" \"$$\" > \"$DOOM_AGENT_CLIENT/pid\" || exit
    exec emacsclient --alternate-editor=false --tty --suppress-output --eval \"$1\"
' sh \"$2\""
  "Run one terminal client and clean it up when the SSH terminal closes.")

(defun my/agent--server-command (form &optional tty)
  "Build the remote command to evaluate FORM, allocating a terminal if TTY."
  (let* ((print-escape-newlines t)
         (expression (shell-quote-argument (prin1-to-string form) t)))
    (concat "containers=$(docker ps -q --filter label=com.docker.compose.service=agent-worker) || exit; "
            "set -- $containers; "
            "[ \"$#\" -eq 1 ] || { echo 'Expected one running agent-worker container' >&2; exit 1; }; "
            (if tty
                (concat "exec sh -c " (shell-quote-argument my/agent--server-terminal-script t)
                        " sh \"$1\" " expression)
              (concat "exec docker exec -u user \"$1\" "
                      "emacsclient --alternate-editor=false --quiet --eval " expression)))))

(defun my/agent--server-read-snapshot ()
  "Read and validate the plain rows returned by the snapshot command."
  (goto-char (point-min))
  (let* ((read-circle nil)
         (rows (read (current-buffer))))
    (skip-chars-forward " \t\r\n")
    (unless (and (eobp) (proper-list-p rows)
                 (seq-every-p
                  (lambda (row)
                    (pcase row
                      ((or `[,(or 'nil (pred stringp)) ,(pred stringp)
                             ,(pred stringp) ,(or 'nil (pred stringp))
                             ,(pred stringp) ,(pred numberp)]
                           `[,(or 'nil (pred stringp)) ,(pred stringp)
                             ,(pred stringp) ,(or 'nil (pred stringp))
                             ,(pred stringp) ,(pred numberp)
                             ,(or 'nil (pred stringp))]
                           `[,(or 'nil (pred stringp)) ,(pred stringp)
                             ,(pred stringp) ,(or 'nil (pred stringp))
                             ,(pred stringp) ,(pred numberp)
                             ,(or 'nil (pred stringp)) ,(or 'nil (pred stringp))]) t)))
                  rows))
      (error "Invalid agent snapshot"))
    rows))

(defun my/agent--server-finish (process _event)
  "Store the result of the completed snapshot PROCESS and redraw the dashboard."
  (when (memq (process-status process) '(exit signal))
    (unwind-protect
        (when (eq process my/agent--server-request)
          (setq my/agent--server-request nil
                my/agent--server-snapshot
                (if (zerop (process-exit-status process))
                    (condition-case nil
                        (with-current-buffer (process-buffer process)
                          (my/agent--server-read-snapshot))
                      (error 'unavailable))
                  'unavailable))
          (my/agent--dashboard-redraw))
      (when-let* ((output (process-buffer process)))
        (kill-buffer output)))))

(defun my/agent--server-fetch ()
  "Start a bounded, asynchronous snapshot request unless one is pending."
  (when (and my/agent-dashboard-server-host (not my/agent--server-request))
    (let ((output (generate-new-buffer " *Agent server snapshot*")))
      (condition-case nil
          (setq my/agent--server-request
                (my/agent--server-request "agent-server-snapshot" "8s" output
                                          my/agent--server-snapshot-form
                                          #'my/agent--server-finish))
        (file-error
         (kill-buffer output)
         (setq my/agent--server-snapshot 'unavailable))))))

(defun my/agent--server-request (name timeout output form sentinel)
  "Evaluate FORM on the worker asynchronously, writing its reply to OUTPUT."
  (let ((default-directory (expand-file-name "~/")))
    (make-process
     :name name :buffer output
     :command (list "timeout" timeout "ssh" "-qT"
                    "-o" "BatchMode=yes" "-o" "ConnectTimeout=5"
                    my/agent-dashboard-server-host (my/agent--server-command form))
     :coding 'utf-8-unix :connection-type 'pipe :noquery t
     :sentinel sentinel)))

(defun my/agent--server-eval (form callback)
  "Fetch a data value for FORM and call CALLBACK with it and a success flag."
  (let ((output (generate-new-buffer " *Agent server reply*")))
    (condition-case nil
        (my/agent--server-request
         "agent-server-eval" "20s" output form
         (lambda (process _event)
           (when (memq (process-status process) '(exit signal))
             (unwind-protect
                 (let ((result (when (zerop (process-exit-status process))
                                 (condition-case nil
                                     (with-current-buffer output
                                       (goto-char (point-min))
                                       (let* ((read-circle nil)
                                              (value (read (current-buffer))))
                                         (skip-chars-forward " \t\r\n")
                                         (when (eobp) (cons t value))))
                                   (error nil)))))
                   (funcall callback (cdr result) (car result)))
               (kill-buffer output)))))
      (file-error
       (kill-buffer output)
       (funcall callback nil nil)))))

(defun my/agent--dashboard-all-entries ()
  "Return local rows followed by the server section and its snapshot rows."
  (append
   (my/agent--dashboard-group (my/agent--dashboard-entries))
   (when my/agent-dashboard-server-host
     (cons
      (list 'server-heading
            (vector " " (format "Server (%s)%s" my/agent-dashboard-server-host
                                (pcase my/agent--server-snapshot
                                  ('loading " — Loading…")
                                  ('unavailable " — Unavailable")
                                  ('nil " — No jobs")
                                  (_ "")))
                    "" "" "" ""))
      (when (consp my/agent--server-snapshot)
        (my/agent--dashboard-group
         (mapcar
          (lambda (row)
            (seq-let (workspace label status agent idle sort-key id parent) row
              (list (list 'server workspace (or id (unless workspace agent)))
                    (vector (propertize " " 'my/agent-row-key id 'my/agent-parent-key parent)
                            (replace-regexp-in-string "[\r\n]" " " (or workspace label))
                            (my/agent--dashboard-status status)
                            (propertize (or idle " ") 'my/agent-idle-order (or sort-key 1.0e+INF))
                            (propertize my/agent-dashboard-server-host 'my/agent-server-id id)
                            (replace-regexp-in-string "[\r\n]" " " (or agent ""))))))
          my/agent--server-snapshot)))))))

(defun my/agent--dashboard-group (rows)
  "Annotate ROWS with their ancestry for printing and sorting."
  (let* ((by-key (make-hash-table :test #'equal))
         (nodes (cl-loop for row in rows
                         for index from 0
                         for cols = (copy-sequence (cadr row))
                         for node = (cons index cols)
                         for key = (get-text-property 0 'my/agent-row-key (aref cols 0))
                         when key do (puthash key node by-key)
                         collect node)))
    (cl-loop for row in rows
             for node in nodes
             for cols = (cadr row)
             for path = (list node)
             for parent = (get-text-property 0 'my/agent-parent-key (aref cols 0))
             do (while-let ((ancestor (gethash parent by-key))
                            ((not (memq ancestor path))))
                  (push ancestor path)
                  (setq parent (get-text-property 0 'my/agent-parent-key (aref (cdr ancestor) 0))))
             do (aset cols 0 (propertize (aref cols 0) 'my/agent-row-path path))
             when (cdr path)
             do (aset cols 1 (concat (make-string (* 2 (1- (length path))) ?\s) "↳ By the way"))
             and do (aset cols 5 (string-remove-prefix "By the way: " (aref cols 5)))))
  rows)

(defun my/agent--dashboard-section (id)
  "Return the display order of the section containing ID."
  (cond ((eq id 'server-heading) 1)
        ((eq (car-safe id) 'server) 2)
        (t 0)))

(defun my/agent--dashboard-less-p (column a b)
  "Compare dashboard rows A and B by COLUMN, keeping pinned rows first."
  (let* ((section-a (my/agent--dashboard-section (car a)))
         (section-b (my/agent--dashboard-section (car b))))
    (cond
     ((/= section-a section-b)
      (if (cdr tabulated-list-sort-key) (> section-a section-b) (< section-a section-b)))
     ((eq (car a) 'server-heading) nil)
     (t
      (let ((path-a (get-text-property 0 'my/agent-row-path (aref (cadr a) 0)))
            (path-b (get-text-property 0 'my/agent-row-path (aref (cadr b) 0)))
            (reverse (cdr tabulated-list-sort-key)))
        (while (and path-a path-b (eq (car path-a) (car path-b)))
          (setq path-a (cdr path-a) path-b (cdr path-b)))
        (cond
         ((not path-a) (and path-b (not reverse)))
         ((not path-b) reverse)
         ((my/agent--dashboard-columns-less-p column (cdar path-a) (cdar path-b)) t)
         ((my/agent--dashboard-columns-less-p column (cdar path-b) (cdar path-a)) nil)
         (t (if reverse (> (caar path-a) (caar path-b)) (< (caar path-a) (caar path-b))))))))))

(defun my/agent--dashboard-columns-less-p (column cols-a cols-b)
  "Compare COLS-A and COLS-B by COLUMN, keeping pinned rows first."
  (let* ((pinned-a (equal (aref cols-a 0) "*"))
         (pinned-b (equal (aref cols-b 0) "*"))
         (value-a (aref cols-a column))
         (value-b (aref cols-b column)))
    (cond
     ((not (eq pinned-a pinned-b))
      ;; Tabulated List swaps the arguments when reversing a column's sort.
      (if (cdr tabulated-list-sort-key) pinned-b pinned-a))
     ((= column 3)
      (< (get-text-property 0 'my/agent-idle-order value-a)
         (get-text-property 0 'my/agent-idle-order value-b)))
     (t (string< value-a value-b)))))

(defun my/agent--dashboard-print-row (id columns)
  "Print a row, adding space after pinned rows and before the server heading."
  (if (eq id 'server-heading)
      (progn
        (unless (bobp)
          (put-text-property (1- (point)) (point) 'line-spacing 0.4))
        (insert (propertize (concat " " (aref columns 1) "\n") 'face 'bold
                            'tabulated-list-id id)))
    (when-let* (((and (not (bobp))
                      (not (cdr (get-text-property 0 'my/agent-row-path (aref columns 0))))
                      (not (equal (aref columns 0) "*"))))
                (previous (tabulated-list-get-entry (1- (point))))
                (root (or (cdar (get-text-property 0 'my/agent-row-path (aref previous 0)))
                          previous))
                ((equal (aref root 0) "*")))
      (put-text-property (1- (point)) (point) 'line-spacing 0.4))
    (tabulated-list-print-entry id columns)))

(defconst my/agent--dashboard-format
  `[(" " 1 nil)
    ("Workspace" 34 ,(apply-partially #'my/agent--dashboard-less-p 1))
    ("Status" 8 ,(apply-partially #'my/agent--dashboard-less-p 2))
    ("Idle" 5 ,(apply-partially #'my/agent--dashboard-less-p 3))
    ("Server" 6 nil)
    ("Agent" 0 nil)])

(define-derived-mode my/agent-dashboard-mode tabulated-list-mode "Agents"
  "Agents of all workspaces. RET visits, p pins, x stops, D opens Magit."
  (setq tabulated-list-format my/agent--dashboard-format
        tabulated-list-sort-key '("Idle" . nil)
        tabulated-list-printer #'my/agent--dashboard-print-row
        tabulated-list-padding 1)
  (tabulated-list-init-header))

(defun my/agent--dashboard-redraw ()
  "Redraw the dashboard from the local rows and the latest server snapshot."
  (when-let* ((buf (get-buffer my/agent-dashboard-buffer-name)))
    (with-current-buffer buf
      (when (derived-mode-p 'my/agent-dashboard-mode)
        ;; A dashboard buffer can outlive a live reload of this file.
        (unless (= (length tabulated-list-format) (length my/agent--dashboard-format))
          (setq tabulated-list-format my/agent--dashboard-format)
          (tabulated-list-init-header))
        (setq tabulated-list-entries #'my/agent--dashboard-all-entries)
        (tabulated-list-print t)))))

(defun my/agent-dashboard-refresh ()
  "Refresh the sessions dashboard, keeping point."
  (interactive)
  (my/agent--server-fetch)
  (my/agent--dashboard-redraw))

(defun my/agent-dashboard-show ()
  "Show and refresh the sessions dashboard here, without selecting it."
  (let ((buf (get-buffer-create my/agent-dashboard-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'my/agent-dashboard-mode)
        (my/agent-dashboard-mode)))
    (my/agent-dashboard-refresh)
    (save-selected-window
      (display-buffer buf '((display-buffer-reuse-window
                             display-buffer-in-side-window)
                            (side . bottom)
                            (slot . 0)
                            (window-height . 8)
                            (preserve-size . (nil . t))
                            (dedicated . t))))))

(defun my/agent-dashboard ()
  "Toggle the sessions dashboard."
  (interactive)
  (if-let* ((win (get-buffer-window my/agent-dashboard-buffer-name)))
      (delete-window win)
    (select-window (my/agent-dashboard-show))))

(defun my/agent--server-visit (workspace)
  "Open the live server terminal at WORKSPACE, or at the server dashboard."
  (let ((default-directory (expand-file-name "~/"))
        ;; The daemon can start before the graphical session.
        (environment (or (frame-parameter nil 'environment) process-environment)))
    (server-with-environment environment
        '("DISPLAY" "WAYLAND_DISPLAY" "XAUTHORITY" "QT_QPA_PLATFORM")
      (set-process-query-on-exit-flag
       (start-process
        "agent-server-terminal" nil "konsole" "--hold" "-e"
        "ssh" "-t" "-o" "ConnectTimeout=5" my/agent-dashboard-server-host
        (my/agent--server-command
         `(if (and ,workspace (+workspace-exists-p ,workspace))
              (progn (+workspace-switch ,workspace) (my/agent--ensure-layout))
            (select-window (my/agent-dashboard-show)))
         t))
       nil))))

(defun my/agent--dashboard-local-id ()
  "Return the local row ID at point, or explain why it cannot be used."
  (let ((id (tabulated-list-get-id)))
    (pcase (my/agent--dashboard-section id)
      (1 (user-error "No agent here"))
      (2 (user-error "Use RET to manage this job in the server Emacs"))
      (_ (or id (user-error "No agent here"))))))

(defun my/agent-dashboard-visit ()
  "Jump to the workspace and agent of the row at point."
  (interactive)
  (if (eq (car-safe (tabulated-list-get-id)) 'server)
      (my/agent--server-visit (cadr (tabulated-list-get-id)))
    (pcase-let ((`(,dir . ,buf) (my/agent--dashboard-local-id)))
      (when-let* ((name (my/agent--workspace-for dir)))
        (+workspace-switch name)
        (my/agent--ensure-layout))
      (when buf
        (select-window (my/agent--show-agent buf))))))

(defun my/agent-dashboard-toggle-pin ()
  "Pin or unpin the dashboard row at point."
  (interactive)
  (let* ((id (my/agent--dashboard-local-id))
         (entry (tabulated-list-get-entry))
         (marker (aref entry 0))
         (workspace (get-text-property 0 'my/agent-workspace marker))
         (pinned (not (equal marker "*"))))
    (if workspace
        (let ((persp (persp-get-by-name workspace)))
          (unless (perspective-p persp)
            (user-error "Workspace no longer exists"))
          (set-persp-parameter 'my/agent-dashboard-pinned pinned persp))
      (let ((buf (cdr id)))
        (unless (buffer-live-p buf)
          (user-error "Agent buffer no longer exists"))
        (with-current-buffer buf
          (setq my/agent-dashboard-pinned pinned))))
    (my/agent-dashboard-refresh)))

(defun my/agent-dashboard-stop ()
  "Stop the agent of the row at point; its conversation is kept."
  (interactive)
  (pcase-let ((`(,dir . ,buf) (my/agent--dashboard-local-id)))
    (unless buf (user-error "No agent runs in %s" dir))
    (when (y-or-n-p (format "Stop %s? " (buffer-name buf)))
      (my/agent--stop (list buf))
      (my/agent-dashboard-refresh))))

(declare-function my/session-save-quietly "sessions")

(defun my/agent--clear (buf workspace)
  "Clear exited agent BUF, or stop and clear it if idle, in WORKSPACE."
  (let ((persp (and workspace (persp-get-by-name workspace))))
    (unless (buffer-live-p buf)
      (user-error "No agent on this row"))
    (if (my/agent--live-p buf)
        (progn
          (unless (eq (agent-shell-status :shell-buffer buf) 'ready)
            (user-error "Only idle or exited agents can be cleared"))
          (when-let* (((perspective-p persp))
                      (id (agent-shell-session-id :shell-buffer buf)))
            (set-persp-parameter 'my/agent-conversation
                                 (cons (buffer-local-value 'my/agent--backend buf) id)
                                 persp))
          (my/agent--stop (list buf))
          (when (buffer-live-p buf)
            (user-error "The agent could not be stopped")))
      (with-current-buffer buf
        (setq my/agent-dashboard-cleared t)))
    (when persp
      (set-persp-parameter 'my/agent-dashboard-cleared t persp)
      (my/session-save-quietly))))

(defun my/agent--clear-server-buffer (id)
  "Clear the agent identified by ID, checking its current state on the worker."
  (condition-case err
      (let* ((entry (seq-find (lambda (row)
                                (when-let* ((buf (cdar row)))
                                  (equal id (buffer-local-value 'my/agent--dashboard-id buf))))
                              (my/agent--dashboard-entries)))
             (buf (cdar entry)))
        (unless buf
          (user-error "The server session changed; refresh the dashboard"))
        (my/agent--clear buf (get-text-property 0 'my/agent-workspace (aref (cadr entry) 0)))
        "Server agent cleared")
    (user-error (error-message-string err))))

(defun my/agent-dashboard-clear ()
  "Clear the selected idle or exited agent, locally or on the worker."
  (interactive)
  (let ((entry (tabulated-list-get-entry)))
    (if (eq (car-safe (tabulated-list-get-id)) 'server)
        (let ((id (get-text-property 0 'my/agent-server-id (aref entry 4))))
          (unless (member (aref entry 2) '("ready" "exited"))
            (user-error "Only idle or exited agents can be cleared"))
          (unless id
            (user-error "The worker needs the updated dashboard config; then refresh"))
          (my/agent--server-eval
           `(my/agent--clear-server-buffer ,id)
           (lambda (reply ok)
             (message "%s" (if (and ok (stringp reply)) reply "Could not clear the server agent"))
             (my/agent--server-fetch))))
      (my/agent--clear (cdr (my/agent--dashboard-local-id))
                       (get-text-property 0 'my/agent-workspace (aref entry 0)))
      (my/agent--dashboard-redraw))))

(defun my/agent-dashboard-magit ()
  "Open Magit for the checkout of the row at point."
  (interactive)
  (magit-status-setup-buffer (car (my/agent--dashboard-local-id))))

(map! :map my/agent-dashboard-mode-map
      :n "RET" #'my/agent-dashboard-visit
      :n "gr"  #'my/agent-dashboard-refresh
      :n "h"   #'my/agent-history
      :n "p"   #'my/agent-dashboard-toggle-pin
      :n "x"   #'my/agent-dashboard-stop
      :n "C"   #'my/agent-dashboard-clear
      :n "D"   #'my/agent-dashboard-magit
      :n "q"   #'quit-window)

;; Refresh it on a timer while it's visible.
(defvar my/agent-dashboard-refresh-seconds 10
  "How often the visible sessions dashboard is refreshed.")

(defvar my/agent-dashboard-timer nil)

(defun my/agent-dashboard-refresh-visible ()
  "Refresh the sessions dashboard if a window shows it."
  (when (get-buffer-window my/agent-dashboard-buffer-name t)
    (with-demoted-errors "Dashboard refresh: %S"
      (my/agent-dashboard-refresh))))

(when (timerp my/agent-dashboard-timer)
  (cancel-timer my/agent-dashboard-timer))
(setq my/agent-dashboard-timer
      (run-with-timer my/agent-dashboard-refresh-seconds
                      my/agent-dashboard-refresh-seconds
                      #'my/agent-dashboard-refresh-visible))

;;;; Workspaces

;; Doom opens symlinks as their real file, so a task file linked into a
;; worktree looks like it belongs to the main checkout. Each workspace
;; therefore records its checkout as a workspace parameter, which is saved
;; and restored with the session.

(defun my/agent--workspace-dir (&optional name)
  "Return the checkout recorded for workspace NAME (default: current), or nil."
  (when-let* ((persp (if name (persp-get-by-name name) (get-current-persp)))
              ((perspective-p persp))
              (dir (persp-parameter 'my/agent-dir persp)))
    (file-name-as-directory dir)))

(defun my/agent--set-workspace-dir (dir)
  "Record DIR as the current workspace's checkout."
  (set-persp-parameter 'my/agent-dir (expand-file-name dir)))

(defun my/agent--current-dir ()
  "Return the Git checkout the current workspace is about.
Use the workspace's recorded checkout; fall back to the selected window's
buffer."
  (require 'magit)
  (or (my/agent--workspace-dir)
      (with-current-buffer (window-buffer (selected-window))
        (magit-toplevel))
      (user-error "Can't tell which Git checkout this workspace is for")))

(defun my/agent--workspace-for (dir)
  "Return the name of the workspace whose checkout is DIR, or nil."
  (seq-find (lambda (name)
              (when-let* ((d (my/agent--workspace-dir name)))
                (file-equal-p d dir)))
            (+workspace-list-names)))

(defun my/agent--fetch (&rest args)
  "Fetch in `default-directory', with ARGS; return non-nil on success.
Fails at once rather than wait for a passphrase or a dead network."
  (let ((process-environment
         (append '("GIT_SSH_COMMAND=ssh -o BatchMode=yes -o ConnectTimeout=5"
                   "GIT_TERMINAL_PROMPT=0")
                 process-environment)))
    (message "Fetching...")
    (zerop (apply #'magit-call-git "fetch" args))))

(defun my/agent--make-workspace (name dir)
  "Create workspace NAME for checkout DIR without switching to it.
Return the workspace."
  (let ((persp (+workspace-new name)))
    (set-persp-parameter 'my/agent-dir (expand-file-name dir) persp)
    persp))

(defun my/agent--task-start-point ()
  "Return the task base commit from the main checkout.
Use the fetched upstream if it can fast-forward HEAD; otherwise use HEAD."
  (let ((head (or (magit-rev-parse "HEAD")
                  (user-error "Make an initial commit before starting a task"))))
    (or (when-let* ((branch (magit-get-current-branch))
                    (remote (magit-get "branch" branch "remote")))
          (if (not (my/agent--fetch remote))
              (progn (message "Couldn't fetch %s; starting from local HEAD" remote)
                     nil)
            (when-let* ((upstream (magit-rev-parse "@{upstream}"))
                        ((magit-git-success "merge-base" "--is-ancestor" head upstream)))
              upstream)))
        head)))

;; PRs here are squash-merged: the branch's own commits never reach main, so
;; an ancestry test alone calls every finished task unmerged. A squash is
;; found by squashing the branch ourselves and looking for the same patch.
(defun my/agent--merged-p (target &optional rev)
  "Non-nil if REV (default HEAD) is in TARGET, merged as is or squashed."
  (let ((rev (or rev "HEAD")))
    (or (magit-git-success "merge-base" "--is-ancestor" rev target)
        (when-let* ((base (magit-git-string "merge-base" rev target))
                    (squashed (magit-git-string "commit-tree"
                                                (concat rev "^{tree}")
                                                "-p" base "-m" "squash check"
                                                "--no-gpg-sign")))
          (string-prefix-p "-" (or (magit-git-string "cherry" target squashed)
                                   ""))))))

;;; Commands

(defun my/agent-task ()
  "Start a new task: branch + worktree + workspace + agent.
The worktree goes in the repo's .worktrees/ folder. Describe the task in
the Org file that opens next to the agent."
  (interactive)
  (require 'magit)
  (let* ((root (my/agent--repo-root))
         (default-directory root)
         (repo (my/agent--repo-name root))
         (branch (my/agent--read-task-name))
         (workspace (format "%s:%s" repo branch))
         (path nil))
    (when (+workspace-exists-p workspace)
      (user-error "Workspace %s already exists; jump to it with SPC j j" workspace))
    (setq path (my/agent--create-worktree root branch (my/agent--task-start-point)))
    (my/agent--make-workspace workspace path)
    (+workspace-switch workspace)
    (delete-other-windows)
    (find-file (my/agent--create-task-file root path branch))
    (my/agent--start-in path)
    (my/agent--ensure-layout)))

;;;; Dispatched tasks

(defvar my/agent-dispatch-prefix "dispatch-"
  "Prefix of the worktree folders `my/agent-task-start' creates.")

(defvar my/session-worker-p
  (and (daemonp)
       (file-exists-p "/.dockerenv")
       (member (downcase (or (getenv "AGENT_DISPATCH_ENABLED") ""))
               '("true" "yes" "1")))
  "Non-nil in the dispatch-enabled worker daemon.")

(defvar my/session-worker-restored-p nil
  "Non-nil after the worker's saved workspaces are ready.")

(defvar my/agent-dispatch-idle-hours 3
  "Hours an idle dispatched agent must be untouched to count as finished.
More than the 2 h after which an idle `watch-pr' ends by itself.")

(defun my/agent--dispatch-name (prompt)
  "Return a worktree folder name for PROMPT, e.g. dispatch-watch-pr-12-1213-0905."
  (let* ((text (replace-regexp-in-string
                "\\`/\\([^: ]+:\\)?\\|[^ ]*/\\|\\.md\\_>" "" prompt))
         (slug (replace-regexp-in-string "[^a-z0-9]+" "-" (downcase text))))
    (format "%s%s-%s" my/agent-dispatch-prefix
            (string-trim (truncate-string-to-width slug 30) "-+" "-+")
            (format-time-string "%m%d-%H%M%S"))))

(defun my/agent--discard (path workspace)
  "Undo a failed `my/agent-task-start': its agent, WORKSPACE and worktree PATH."
  (my/agent--stop (append (my/agent--buffers path t t)
                          (my/agent--buffers path nil t)))
  (when (+workspace-exists-p workspace)
    (+workspace-kill workspace))
  (magit-call-git "worktree" "remove" "--force" path))

(defun my/agent-task-start (repo prompt &optional permission-mode)
  "Start an agent on PROMPT in a new worktree of REPO, without asking.
The worktree, REPO/.worktrees/dispatch-..., is detached at a fresh
origin/main; its workspace is created without switching to it.
PERMISSION-MODE \"auto\" grants the agent every permission it asks for,
also when resumed. Signal an error, after removing what was made, when the
agent doesn't start. Return the workspace name. agentfiles dispatch calls
it through emacsclient, passing REPO and PROMPT in `server-eval-args-left'
\(see README.md)."
  (when (and my/session-worker-p (not my/session-worker-restored-p))
    (error "The worker's saved workspaces have not been restored"))
  (require 'magit)
  (unless (member permission-mode '(nil "auto"))
    (error "Unsupported permission mode %s (only \"auto\")" permission-mode))
  (let* ((default-directory (file-name-as-directory (expand-file-name repo)))
         (root (my/agent--repo-root))
         (default-directory root)
         (name (my/agent--dispatch-name prompt))
         (workspace (format "%s:%s" (my/agent--repo-name root) name))
         path)
    (with-demoted-errors "Dispatch cleanup: %S"
      (my/agent-dispatch-cleanup root))
    (unless (my/agent--fetch "origin")
      (error "Couldn't fetch origin in %s" root))
    (setq path (my/agent--create-worktree root name "origin/main" t))
    (condition-case err
        (let ((persp (my/agent--make-workspace workspace path)))
          (set-persp-parameter 'my/agent-auto (and permission-mode t) persp)
          (my/agent--launch path nil t)
          (when (my/agent--await (list path))
            (error "The agent didn't start in %s: %s" path
                   (or (my/agent--exit-reason path) "no reason shown")))
          (my/agent--send (car (my/agent--session-buffers path)) prompt)
          (dolist (buf (cons (dired-noselect path)
                             (my/agent--session-buffers path)))
            (persp-add-buffer buf persp nil nil))
          (message "Dispatched %s in workspace %s" prompt workspace)
          workspace)
      (error (my/agent--discard path workspace)
             (signal (car err) (cdr err))))))

(defun my/agent--shown-workspaces ()
  "Return the names of the workspaces shown in a frame."
  (mapcar (lambda (frame) (safe-persp-name (get-frame-persp frame)))
          (frame-list)))

(defun my/agent--pushed-p (dir)
  "Non-nil if DIR has no changes and no commit missing from every remote."
  (let ((default-directory dir))
    (and (null (magit-git-lines "status" "--porcelain"))
         (null (magit-git-lines "rev-list" "HEAD" "--not" "--remotes")))))

(defun my/agent-dispatch-cleanup (&optional root)
  "Remove the dispatched tasks of ROOT (default: this repo) that finished.
Finished: its agent exited, or has been idle `my/agent-dispatch-idle-hours'.
Removed: its agent, workspace, worktree and the local branch checked out
there, when nothing in it is uncommitted or unpushed and no frame shows the
workspace. Return the removed worktrees."
  (interactive)
  (require 'magit)
  (let* ((root (or root (my/agent--repo-root)))
         (default-directory root)
         (prefix (concat "worktree "
                         (file-name-as-directory
                          (expand-file-name my/agent-worktrees-dir root))
                         my/agent-dispatch-prefix))
         (shown (my/agent--shown-workspaces))
         removed kept)
    (dolist (line (magit-git-lines "worktree" "list" "--porcelain"))
      (when (string-prefix-p prefix line)
        (let* ((dir (file-name-as-directory (substring line 9)))
               (running (my/agent--buffers dir t t))
               (idle (unless (seq-some (lambda (buf)
                                         (buffer-local-value 'my/agent--side-chat buf))
                                       running)
                       (my/agent--idle-seconds dir)))
               (workspace (my/agent--workspace-for dir)))
          (when (or (not running)
                    (and idle (> idle (* 3600 my/agent-dispatch-idle-hours))))
            (if (or (member workspace shown) (not (my/agent--pushed-p dir)))
                (push dir kept)
              (let ((branch (let ((default-directory dir))
                              (magit-get-current-branch))))
                (my/agent--stop (append running (my/agent--buffers dir nil t)))
                (my/agent-history-archive dir)
                (when workspace (+workspace-kill workspace))
                (if (not (zerop (magit-call-git "worktree" "remove" dir)))
                    (push dir kept)
                  ;; Every commit of it is on a remote (`my/agent--pushed-p').
                  (when branch (magit-call-git "branch" "-D" branch))
                  (push dir removed))))))))
    (when (or removed kept (called-interactively-p 'any))
      (message "Dispatched tasks: %d removed%s" (length removed)
               (if kept
                   (format "; kept (shown, unpushed or locked): %s"
                           (mapconcat #'abbreviate-file-name kept ", "))
                 "")))
    removed))

;; A lost session file (e.g. after a Doom upgrade rebuilt .local) leaves task
;; worktrees on disk with no workspace. This brings one back.
(defun my/agent-open ()
  "Reopen an existing task worktree: workspace + agent, conversation continued."
  (interactive)
  (let* ((root (my/agent--repo-root))
         (default-directory root)
         (repo (my/agent--repo-name root))
         (base (file-name-as-directory
                (expand-file-name my/agent-worktrees-dir root)))
         (branches
          (cl-loop for line in (magit-git-lines "worktree" "list" "--porcelain")
                   when (string-prefix-p (concat "worktree " base) line)
                   collect (substring line (length (concat "worktree " base)))))
         (open (seq-remove (lambda (b) (+workspace-exists-p (format "%s:%s" repo b)))
                           branches))
         (branch (if open
                     (completing-read "Reopen task: " open nil t)
                   (user-error "No task worktree without a workspace in %s" repo)))
         (path (my/agent--worktree-path root branch)))
    (+workspace-switch (format "%s:%s" repo branch) t)
    (my/agent--set-workspace-dir path)
    (delete-other-windows)
    (if-let* ((task (my/agent--task-file path)))
        (find-file task)
      (dired path))
    (unless (my/agent--session-buffers path)
      (my/agent--start-in path (my/agent--conversation path)))
    (my/agent--ensure-layout)))

(defun my/agent-resume (&optional fresh)
  "Start the agent for the current workspace's checkout, and select it.
One already running there is restarted, after asking. Its conversation is
continued (else the workspace's last one); with prefix FRESH
\(\\[universal-argument]), a new one is started instead."
  (interactive "P")
  (let* ((dir (my/agent--current-dir))
         (running (my/agent--session-buffers dir))
         (conversation (unless fresh (my/agent--conversation dir))))
    (when running
      (unless (my/agent--yes-p (format "Restart the agent in %s?" dir))
        (user-error "Cancelled"))
      (my/agent--stop running))
    (when-let* ((win (get-buffer-window (my/agent--start-in dir conversation))))
      (select-window win))))

(defun my/agent-pick ()
  "Pick an earlier conversation for the current workspace's checkout.
Stops the agent running there first, after asking."
  (interactive)
  (let* ((dir (my/agent--current-dir))
         (running (my/agent--session-buffers dir)))
    (when running
      (unless (y-or-n-p "Stop the running agent and pick another conversation? ")
        (user-error "Cancelled"))
      (my/agent--stop running))
    (let* ((default-directory dir)
           (buf (agent-shell--start :config (my/agent--config)
                                    :cwd dir
                                    :no-focus t
                                    :new-session t
                                    :session-strategy 'prompt)))
      (with-current-buffer buf
        (setq my/agent--backend my/agent-backend
              my/agent-auto-approve (my/agent--workspace-auto-p dir)
              my/agent--status-since (float-time)))
      (select-window (my/agent--show-agent buf)))))

(defun my/agent-magit ()
  "Open Magit for the current workspace's checkout.
Unlike SPC g g, this is right even when the task file is focused."
  (interactive)
  (magit-status-setup-buffer (my/agent--current-dir)))

(defun my/agent-tree ()
  "Show the file tree for the current workspace's checkout only.
Unlike SPC o p, this never falls back to the main checkout."
  (interactive)
  (require 'treemacs)
  (with-current-buffer (dired-noselect (my/agent--current-dir))
    (treemacs-add-and-display-current-project-exclusively)))

;; The one layout check, run wherever the layout may have changed: files in
;; the middle, agent right, file tree left, sessions dashboard at the bottom.

(defun my/agent--free-file-windows ()
  "Take the panels out of the selected frame's file windows; return their names.
Each window shows the last file it showed instead, else the checkout."
  (let ((windows (window-list nil 'nomini))
        freed)
    ;; Nothing but panels: the selected one becomes the file window.
    (unless (seq-remove (lambda (win) (window-parameter win 'window-side)) windows)
      (set-window-parameter (selected-window) 'window-side nil)
      (set-window-parameter (selected-window) 'window-slot nil))
    (dolist (win windows)
      (let ((panel (window-buffer win)))
        (when (and (not (window-parameter win 'window-side))
                   (my/agent--panel-buffer-p panel))
          ;; A dashboard in a split: close it rather than leave an extra
          ;; file window.
          (if (and (equal (buffer-name panel) my/agent-dashboard-buffer-name)
                   (window-deletable-p win))
              (delete-window win)
            (set-window-dedicated-p win nil)
            (set-window-buffer
             win
             (or (seq-find (lambda (buf)
                             (and (buffer-live-p buf)
                                  (not (my/agent--panel-buffer-p buf))))
                           (mapcar #'car (window-prev-buffers win)))
                 (dired-noselect (or (my/agent--workspace-dir)
                                     default-directory)))))
          (push (buffer-name panel) freed))))
    freed))

(defun my/agent--ensure-layout ()
  "Bring the selected frame to the task layout, keeping focus.
Leave zoom, give the file windows back to files, and show the task's
agent, file tree and sessions dashboard in their panels."
  (my/zoom--end)
  (save-selected-window
    (with-demoted-errors "Agent layout: %S"
      ;; Say so: something put a panel there, and that is a bug to find.
      (when-let* ((freed (my/agent--free-file-windows)))
        (message "Layout repaired: a file window showed %s"
                 (string-join freed ", ")))
      (when-let* ((dir (my/agent--workspace-dir))
                  (agent (car (my/agent--session-buffers dir)))
                  ((not (get-buffer-window agent))))
        (my/agent--show-agent agent))
      (my/agent--show-tree)))
  (my/agent-dashboard-show))

(defun my/agent--show-tree ()
  "Show this workspace's file tree, reusing it (and its open folders) if it exists."
  (require 'treemacs)
  (pcase (treemacs-current-visibility)
    ('visible nil)
    ('exists (treemacs-select-window))
    (_ (my/agent-tree))))

;; Treemacs keeps the tree of a finished task, and asks what to do about the
;; missing worktree the next time it loads: in the middle of the session
;; restore. Quitting that prompt ends the restore before the agents are
;; resumed. Drop such a tree without asking.
(defvar treemacs-missing-project-action)
(setq treemacs-missing-project-action 'remove)

(defun my/agent--treemacs-find-file-node-a (find-node path &optional project)
  "Skip stale file node lookups when PATH has no PROJECT in this tree."
  ;; Filewatch timers and Git sentinels can revisit a path after its project
  ;; has gone away. Treemacs otherwise dereferences the missing project.
  (when-let* ((project (or project (treemacs--find-project-for-path path))))
    (funcall find-node path project)))

(after! treemacs
  (advice-add 'treemacs-find-file-node :around #'my/agent--treemacs-find-file-node-a))

;; Saved layouts leave out side windows (see sessions.el), so redraw the
;; panels whenever a task or home workspace becomes current.
(defun my/agent-ensure-layout-h (&optional type)
  "Check the layout when switching to a workspace that has a checkout."
  (when (and (eq type 'frame) (my/agent--workspace-dir))
    (my/agent--ensure-layout)))

(add-hook 'persp-activated-functions #'my/agent-ensure-layout-h 90)

(defun my/agent-layout ()
  "Bring back this workspace's layout: files, agent, file tree and dashboard."
  (interactive)
  (my/agent--ensure-layout))

(defvar my/zoom--saved nil
  "Alist of ((FRAME . WORKSPACE) . WINDOW-CONFIGURATION) for `my/zoom-toggle'.")

(defun my/zoom--end ()
  "Leave zoom in the selected frame's workspace; return non-nil if it was on."
  (when-let* ((saved (assoc (cons (selected-frame) (+workspace-current-name))
                            my/zoom--saved)))
    (setq my/zoom--saved (delq saved my/zoom--saved))
    (set-window-configuration (cdr saved))
    t))

(defun my/zoom-toggle ()
  "Show only the current window, full frame; run again to restore the layout.
Unlike SPC w m m, this also works from side windows such as the agent."
  (interactive)
  (unless (my/zoom--end)
    (push (cons (cons (selected-frame) (+workspace-current-name))
                (current-window-configuration))
          my/zoom--saved)
    (let ((ignore-window-parameters t))
      (delete-other-windows))))

;; A workspace left while zoomed on a panel had that panel saved as its file
;; window, locked to it: back there, files opened in a new frame.
(defun my/zoom-end-h (&optional type)
  "Leave zoom before the selected frame's workspace is switched away from."
  (when (eq type 'frame)
    (my/zoom--end)))

(add-hook 'persp-before-deactivate-functions #'my/zoom-end-h)

(defun my/agent--restore-p (workspace dir)
  "Non-nil if WORKSPACE needs its agent in DIR restored."
  (and (not (persp-parameter 'my/agent-dashboard-cleared
                             (persp-get-by-name workspace)))
       (not (my/agent--session-buffers dir))))

(defun my/agent-resume-all ()
  "Restore task and repo home workspace panels and resume uncleared agents."
  (interactive)
  (let ((origin (+workspace-current-name))
        started skipped)
    (dolist (name (+workspace-list-names))
      (when-let* ((dir (my/agent--workspace-dir name))
                  ((file-directory-p dir)))
        (+workspace-switch name)
        (condition-case nil
            (progn
              (when (my/agent--restore-p name dir)
                (my/agent--launch dir (my/agent--conversation dir name))
                (push (cons name dir) started))
              (my/agent--ensure-layout))
          (error (push name skipped)))))
    ;; One wait for all of them, then a new conversation wherever resuming
    ;; failed.
    (dolist (dir (my/agent--await (mapcar #'cdr started)))
      (let ((name (car (rassoc dir started))))
        (+workspace-switch name)
        (condition-case nil
            (progn (my/agent--launch-fresh dir)
                   (my/agent--ensure-layout))
          (error (push name skipped)
                 (setq started (rassq-delete-all dir started))))))
    (+workspace-switch origin)
    (message "Resumed %d agent(s)%s" (length started)
             (if skipped
                 (format "; failed: %s" (string-join (nreverse skipped) ", "))
               ""))))

(defun my/agent-home ()
  "Open the repo's home workspace (main checkout) with an agent for questions.
Switch the agent to plan mode (its mode setting), so it doesn't edit main."
  (interactive)
  (require 'magit)
  (let* ((root (my/agent--repo-root))
         (default-directory root)
         (workspace (or (my/agent--workspace-for root)
                        (format "%s:%s" (my/agent--repo-name root)
                                (or (magit-get-current-branch) "home"))))
         ;; Opening a project already made a workspace named after it: turn
         ;; that one into the home workspace instead of adding a second.
         (plain (file-name-nondirectory (directory-file-name root)))
         (reuse (and (not (+workspace-exists-p workspace))
                     (equal (+workspace-current-name) plain)
                     (not (my/agent--workspace-dir)))))
    (if reuse
        (+workspace-rename plain workspace)
      (+workspace-switch workspace t))
    (my/agent--set-workspace-dir root)
    (unless (my/agent--session-buffers root)
      (unless reuse
        (delete-other-windows)
        (dired root))
      (my/agent--start-in root))
    (my/agent--ensure-layout)))

(defun my/agent-scratch ()
  "Jump to the scratch workspace, starting its agent if needed."
  (interactive)
  (make-directory my/agent-scratch-dir t)
  (+workspace-switch "scratch" t)
  (unless (my/agent--session-buffers my/agent-scratch-dir)
    (delete-other-windows)
    (find-file (expand-file-name "notes.org" my/agent-scratch-dir))
    (my/agent--start-in my/agent-scratch-dir)))

(defun my/agent--yes-p (prompt)
  "Ask PROMPT, yes by default: RET or y is yes, n is no."
  (let ((read-char-choice-use-read-key t))
    (memq (read-char-choice (concat prompt " [Y/n] ") '(?y ?Y ?n ?N ?\r))
          '(?y ?Y ?\r))))

(defvar +workspaces-main)

(defun my/agent-finish ()
  "Finish the current task after merging it.
Stops its agent, removes the worktree and closes the workspace.
The task file stays in the main repo's task folder."
  (interactive)
  (require 'magit)
  (let* ((dir (my/agent--current-dir))
         (main (let ((default-directory dir)) (my/agent--repo-root)))
         (workspace (+workspace-current-name))
         (next (or (and (+workspace-exists-p +workspace--last)
                        (not (equal +workspace--last workspace))
                        +workspace--last)
                   (car (remove workspace (+workspace-list-names)))
                   +workspaces-main))
         branch head merged)
    (when (file-equal-p dir main)
      (user-error "This is the main checkout, not a task worktree"))
    (when (+workspace--protected-p workspace)
      (user-error "Can't close workspace %s" workspace))
    (when-let* ((others (seq-filter #'frame-live-p
                                    (remq (selected-frame)
                                          (persp-frames-with-persp (get-frame-persp))))))
      (user-error "Workspace %s is open in %d other Emacs frame(s); switch them away or close them with C-x 5 0 first"
                  workspace (length others)))
    (let ((task (my/agent--task-file dir)))
      (dolist (buffer (buffer-list))
        (when-let* ((file (buffer-file-name buffer))
                    ((buffer-modified-p buffer))
                    ((or (string-prefix-p (file-name-as-directory dir) file)
                         (and task (file-equal-p task file)))))
          (user-error "Save or discard changes to %s first" (buffer-name buffer)))))
    (let ((default-directory dir))
      (let ((changed (delete-dups (append (magit-staged-files)
                                          (magit-unstaged-files)
                                          (magit-untracked-files)))))
        (when changed
          (user-error "Commit or discard first (SPC j g): %s"
                      (string-join changed ", "))))
      (setq branch (magit-get-current-branch)
            head (magit-rev-parse "HEAD")))
    ;; Merged means: in the main checkout, or in its upstream as last fetched
    ;; (a PR merged on GitHub that hasn't been pulled yet).
    (let ((default-directory main))
      (my/agent--fetch)
      (setq merged (or (my/agent--merged-p "HEAD" head)
                       (when-let* ((upstream (magit-rev-parse "@{upstream}")))
                         (my/agent--merged-p upstream head)))))
    (unless (y-or-n-p
             (format "Finish %s: stop agent and remove worktree%s? " workspace
                     (cond ((and merged branch) (format ", delete branch %s" branch))
                           (branch (format ", keep unmerged branch %s" branch))
                           ((not merged) " (detached HEAD is unmerged)")
                           (t ""))))
      (user-error "Cancelled"))
    ;; Tear down the watcher and leave the worktree before deleting its directory.
    (my/agent--stop (append (my/agent--buffers dir t t)
                            (my/agent--buffers dir nil t)))
    (my/agent-history-archive dir)
    (when-let* ((tree (and (featurep 'treemacs) (treemacs-get-local-buffer))))
      (kill-buffer tree))
    (+workspace-switch next t)
    (unless (let ((default-directory main))
              (zerop (magit-call-git "worktree" "remove" dir)))
      (+workspace-switch workspace)
      (user-error "git worktree remove failed; see the Magit process buffer"))
    (+workspace-kill workspace)
    ;; Git's -d refuses squash merges. Delete only the tip we checked.
    (let* ((default-directory main)
           (deleted (and merged branch
                         (equal head (magit-rev-parse (concat "refs/heads/" branch)))
                         (zerop (magit-call-git "branch" "-D" branch)))))
      (my/session-save-quietly)
      (my/agent--dashboard-redraw)
      (message "Task %s finished%s" workspace
               (if (and branch (not deleted)) (format "; kept branch %s" branch) "")))))

(defun my/ask (question)
  "Ask QUESTION once, without a session. The answer shows in *ask*.
Runs in the current project, so the agent can read its files."
  (interactive "sAsk: ")
  (require 'ansi-color)
  (let ((dir (or (doom-project-root) default-directory))
        (buf (get-buffer-create "*ask*")))
    (with-current-buffer buf
      (special-mode)
      (setq default-directory dir)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "Q: " question "\n\n"))
      (when (fboundp 'evil-local-set-key)
        (evil-local-set-key 'normal (kbd "q") #'quit-window)
        (evil-local-set-key 'motion (kbd "q") #'quit-window)))
    (let ((default-directory dir))
      (make-process
       :name "ask"
       :buffer buf
       :command (append my/ask-program (list question))
       :filter (lambda (proc text)
                 (when (buffer-live-p (process-buffer proc))
                   (with-current-buffer (process-buffer proc)
                     (let ((inhibit-read-only t))
                       (goto-char (point-max))
                       (insert (ansi-color-apply text))))))
       :sentinel #'ignore))
    (pop-to-buffer buf)))

;;; Keys

(map! :leader
      (:prefix-map ("j" . "agents")
       :desc "New task"                  "n" #'my/agent-task
       :desc "Reopen task worktree"      "o" #'my/agent-open
       :desc "Finish task"               "f" #'my/agent-finish
       :desc "Magit for this task"       "g" #'my/agent-magit
       :desc "File tree for this task"   "e" #'my/agent-tree
       :desc "Restore task layout"       "l" #'my/agent-layout
       :desc "Zoom window (toggle)"      "z" #'my/zoom-toggle
       :desc "Resume or restart agent"   "r" #'my/agent-resume
       :desc "Resume all agents"         "R" #'my/agent-resume-all
       :desc "By the way"                "b" #'my/agent-btw
       :desc "Codex chat"                "C" #'my/agent-codex
       :desc "Pick a past conversation"  "p" #'my/agent-pick
       :desc "Repo home (questions)"     "h" #'my/agent-home
       :desc "Clean up dispatched tasks" "c" #'my/agent-dispatch-cleanup
       :desc "Scratch agent"             "s" #'my/agent-scratch
       :desc "Ask once"                  "a" #'my/ask
       :desc "Sessions dashboard"        "d" #'my/agent-dashboard
       :desc "Conversation history"     "H" #'my/agent-history
       :desc "Jump to workspace"         "j" #'+workspace/switch-to))
