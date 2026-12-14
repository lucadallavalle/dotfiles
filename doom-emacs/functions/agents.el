;;; functions/agents.el -*- lexical-binding: t; -*-
;;
;; Agent workflow for Doom Emacs + ai-code + Magit.
;;
;;   One task = one branch + one worktree + one Doom workspace + one agent.
;;
;; Works with whichever ai-code backend is selected (Claude Code now, Pi later).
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

(defvar my/agent-scratch-dir (expand-file-name "~/scratch/")
  "Folder used by the throwaway scratch agent.")

(defvar my/ask-program '("claude" "-p")
  "Command used by `my/ask'. The question is appended as the last argument.
For Pi, use \\='(\"pi\" \"-p\").")

;; ai-code is unpinned and most of these are internal: warn at load time when
;; an upgrade removed one, rather than failing later in the middle of a task.
(defconst my/agent-ai-code-internals
  '(ai-code--set-session-project-root
    ai-code--worktree-create-and-link-task-file
    ai-code-backends-infra--display-buffer-in-side-window
    ai-code-backends-infra--sync-session-registry
    ai-code-backends-infra--toggle-or-create-session
    ai-code-backends-infra-session-directory
    ai-code-cli-resume
    ai-code-cli-start
    ai-code-session-buffer
    ai-code-session-dashboard
    ai-code-session-dashboard--session-at-point
    ai-code-session-dashboard-kill-session
    ai-code-session-dashboard-open-diff
    ai-code-session-dashboard-refresh
    ai-code-session-dashboard-visit
    ai-code-session-get
    ai-code-session-refresh
    ai-code-session-repo-root)
  "The ai-code functions this file calls.")

(defun my/agent-check-internals ()
  "Warn about functions in `my/agent-ai-code-internals' that no longer exist."
  (dolist (feature '(ai-code-git ai-code-session ai-code-backends-infra))
    (require feature nil t))
  (when-let* ((missing (seq-remove #'fboundp my/agent-ai-code-internals)))
    (display-warning
     'my/agent
     (format "ai-code no longer defines: %s (used in functions/agents.el)"
             (mapconcat #'symbol-name missing ", ")))))

(after! ai-code (my/agent-check-internals))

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
  "Return the repository name for ROOT, the way ai-code names it."
  (let ((name (file-name-nondirectory (directory-file-name root))))
    (if (string-suffix-p ".git" name) (substring name 0 -4) name)))

(defvar my/agent-worktrees-dir ".worktrees"
  "Folder inside each repo's main checkout that holds its task worktrees.")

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
    ;; Worktrees and ai-code's task files stay out of Git.
    (my/agent--exclude root
                       (concat "/" my/agent-worktrees-dir "/")
                       "/.ai.code.files/")
    (make-directory (file-name-directory (directory-file-name path)) t)
    (unless (zerop (cond (detach (magit-call-git "worktree" "add" "--detach"
                                                 path start-point))
                         ((magit-branch-p branch)
                          (magit-call-git "worktree" "add" path branch))
                         (t (magit-call-git "worktree" "add" "-b" branch
                                            path start-point))))
      (user-error "git worktree add failed; see the *magit-process* buffer"))
    path))

(defun my/agent--create-task-file (root path branch)
  "Offer to create an ai-code task file for BRANCH, linked into PATH.
The real file lives in ROOT/.ai.code.files/ so it outlives the worktree."
  (when (and (fboundp 'ai-code--worktree-create-and-link-task-file)
             (y-or-n-p "Create a task file for this task? "))
    (ai-code--worktree-create-and-link-task-file root path branch)))

(defun my/agent--read-branch (start-point)
  "Read a valid new branch name, starting at START-POINT."
  (let (name)
    (while (not name)
      (let ((input (read-string (format "Task branch (from %s): " start-point))))
        (if (magit-git-success "check-ref-format" "--branch" input)
            (setq name input)
          (message "Invalid branch name: %s" input)
          (sit-for 1))))
    name))

(defun my/agent--buffers (dir live)
  "Return the ai-code agent buffers rooted at DIR that are LIVE, or exited."
  (let ((target (file-name-as-directory (file-truename dir))))
    (cl-remove-if-not
     (lambda (buf)
       ;; Only agents have a session prefix. Without this test any buffer
       ;; with a process in DIR passes for one: ai-code falls back to
       ;; `default-directory', and the real agent is then never started.
       (when-let* (((buffer-local-value
                     'ai-code-backends-infra--session-prefix buf))
                   ((eq (not live)
                        (not (process-live-p (get-buffer-process buf)))))
                   (owner (ignore-errors
                            (ai-code-backends-infra-session-directory buf))))
         (string= (file-name-as-directory (file-truename owner)) target)))
     (buffer-list))))

(defun my/agent--session-buffers (dir)
  "Return live ai-code agent buffers whose session is rooted at DIR."
  (my/agent--buffers dir t))

;; ai-code keeps the terminal of an agent that exited with an error and
;; counts it as a running one: the next start asks for an instance name, and
;; vterm names the new terminal NAME<2> while ai-code tracks NAME.
(defun my/agent-clear-dead-buffers-a (working-dir &rest _)
  "Kill the buffers of exited agents in WORKING-DIR before one starts there."
  (let ((kill-buffer-query-functions nil))
    (mapc #'kill-buffer (my/agent--buffers working-dir nil))))

(advice-add 'ai-code-backends-infra--toggle-or-create-session
            :before #'my/agent-clear-dead-buffers-a)

;; Everything that depends on the backend is in this table, so moving to
;; another one means adding an entry. Without an entry, or without a key,
;; the generic behaviour applies (noted per key). A constant, so that loading
;; this file again applies an edit to it.
(defconst my/agent-backend-specs
  '((claude-code
     :switches ai-code-claude-code-program-switches
     :continue ("--continue")
     :resume ("--resume" "%s")
     :conversations my/agent--claude-conversations
     :before-continue my/agent--claude-stop-background
     :permission-mode ("--permission-mode" "%s")
     :idle-seconds my/agent--claude-idle-seconds)
    (pi
     :switches ai-code-pi-program-switches
     :continue ("--continue")))
  "How each ai-code backend continues a conversation without its picker.
Each entry is (BACKEND . PLIST):
  :switches         variable holding the CLI's switches.
  :continue         switches continuing the newest conversation in the
                    directory; none: ai-code's resume picker.
  :resume           switches resuming one conversation, %s being its id;
                    none: :continue.
  :conversations    function returning ((PID . ID) ...) for the running
                    agents; none: conversations aren't recorded.
  :before-continue  function called with the directory before continuing
                    its newest conversation, or picking one.
  :permission-mode  switches setting the permission mode, %s being it;
                    none: `my/agent-task-start' refuses one.
  :idle-seconds     function returning how long the agent in a directory
                    has waited for input, nil while it works; none: a
                    dispatched task is finished only once its agent exits.
A prompt is passed as the last argument.")

(defun my/agent--backend (key)
  "Return KEY of the selected backend's entry in `my/agent-backend-specs'."
  (plist-get (alist-get ai-code-selected-backend my/agent-backend-specs) key))

(defvar my/agent-start-wait 3
  "Seconds a continued agent must stay alive to count as started.
Claude Code takes about 1.6 to give up on --continue or a missing --resume.")

;;;; Claude Code

(defun my/agent--claude-sessions (&rest args)
  "Return Claude Code's live sessions as alists; ARGS go to `claude agents'."
  (ignore-errors
    (with-temp-buffer
      (apply #'call-process (bound-and-true-p ai-code-claude-code-program)
             nil '(t nil) nil "agents" "--json" args)
      (goto-char (point-min))
      (json-parse-buffer :object-type 'alist :array-type 'list))))

(defun my/agent--claude-conversations ()
  "Return ((PID . SESSION-ID) ...) for the running Claude Code sessions."
  (delq nil (mapcar (lambda (s) (let-alist s
                                  (and .pid .sessionId (cons .pid .sessionId))))
                    (my/agent--claude-sessions))))

;; In Claude Code, left arrow on an empty prompt opens the agent view and
;; moves the conversation to a background session. That session outlives
;; the terminal, and --continue then exits at once.
(defun my/agent--claude-idle-seconds (dir)
  "Return the seconds since the idle Claude Code agent in DIR last wrote its
conversation, or nil when it is busy or unknown."
  (when-let* ((buf (car (my/agent--session-buffers dir)))
              (pid (process-id (get-buffer-process buf)))
              (session (seq-find (lambda (s) (equal (alist-get 'pid s) pid))
                                 (my/agent--claude-sessions)))
              ((equal (alist-get 'status session) "idle"))
              (id (alist-get 'sessionId session))
              (file (car (file-expand-wildcards
                          (expand-file-name
                           (format "projects/*/%s.jsonl" id)
                           (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude"))))))
    (float-time (time-since (file-attribute-modification-time
                             (file-attributes file))))))

(defun my/agent--claude-stop-background (dir)
  "Stop Claude Code's background sessions in DIR; they block --continue.
Their conversations are kept."
  (let ((target (file-name-as-directory (file-truename dir))))
    (dolist (session (my/agent--claude-sessions "--cwd" target))
      (let-alist session
        (when (and (equal .kind "background") .id .cwd
                   (string= (file-name-as-directory (file-truename .cwd))
                            target))
          (message "Stopping background session %s (%s)" .id .name)
          (call-process (bound-and-true-p ai-code-claude-code-program)
                        nil nil nil "stop" .id))))))

;;;; Conversations

(defun my/agent--before-continue (dir)
  "Prepare DIR for continuing a conversation, as the backend needs."
  (when-let* ((fn (my/agent--backend :before-continue)))
    (funcall fn dir)))

;; Continuing takes the newest conversation in the directory, wherever it
;; ran: a chat opened in a terminal there, or one picked in another agent,
;; would replace the workspace's own after a restart. Each workspace
;; therefore records the conversation its agent runs, and resumes that one.
(defun my/agent--running-conversation (dir &optional conversations)
  "Return (BACKEND . ID) of the conversation the agent in DIR runs, or nil.
CONVERSATIONS is the backend's ((PID . ID) ...), fetched if nil."
  (when-let* ((fn (my/agent--backend :conversations))
              (buf (car (my/agent--session-buffers dir)))
              (pid (process-id (get-buffer-process buf)))
              (id (alist-get pid (or conversations (funcall fn)))))
    (cons ai-code-selected-backend id)))

(defun my/agent-record-conversations (&rest _)
  "Record on each workspace the conversation its agent runs.
Saved with the session; a workspace whose agent isn't running keeps the
conversation recorded before."
  (when-let* ((fn (my/agent--backend :conversations))
              (conversations (funcall fn)))
    (dolist (persp (delq nil (persp-persps)))
      (when-let* ((dir (persp-parameter 'my/agent-dir persp))
                  (conversation (my/agent--running-conversation
                                 dir conversations)))
        (set-persp-parameter 'my/agent-conversation conversation persp)))))

(add-hook 'persp-before-save-state-to-file-functions
          #'my/agent-record-conversations)

;; `systemctl --user stop emacs' signals the agents together with Emacs, so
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
                    (persp-parameter 'my/agent-conversation persp))))
    (or (cdr (my/agent--running-conversation dir))
        (and (consp recorded)
             (eq (car recorded) ai-code-selected-backend)
             (cdr recorded))
        t)))

(defun my/agent--workspace-switches (dir)
  "Return the switches recorded on DIR's workspace (see `my/agent-task-start')."
  (when-let* ((name (my/agent--workspace-for dir)))
    (persp-parameter 'my/agent-switches (persp-get-by-name name))))

(defun my/agent--launch (dir continue &optional extra)
  "Start an agent rooted at DIR, without checking that it stays up.
CONTINUE t continues the newest conversation in DIR; a string resumes the
conversation with that id. See `my/agent-backend-specs'. The switches
recorded on DIR's workspace, then EXTRA, are added to the CLI's switches."
  (with-current-buffer (dired-noselect dir)
    (let* ((var (my/agent--backend :switches))
           (resume (when continue
                     (if-let* (((stringp continue))
                               (spec (my/agent--backend :resume)))
                         (mapcar (lambda (a) (format a continue)) spec)
                       (my/agent--backend :continue))))
           (added (append (my/agent--workspace-switches dir) extra))
           (args (append resume added)))
      ;; A conversation resumed by id needs no preparation: in Claude Code,
      ;; background sessions are copies with their own ids, maybe busy.
      (when (eq continue t)
        (my/agent--before-continue dir))
      (cond ((not args) (if continue (ai-code-cli-resume) (ai-code-cli-start)))
            ((and var (boundp var))
             (cl-progv (list var) (list (append (symbol-value var) args))
               (ai-code-cli-start)))
            ((and continue (not added)) (ai-code-cli-resume))
            (t (error "Backend %s has no :switches in `my/agent-backend-specs'"
                      ai-code-selected-backend))))))

(defun my/agent--await (dirs)
  "Wait `my/agent-start-wait' seconds; return the DIRS left without an agent."
  (let ((deadline (+ (float-time) my/agent-start-wait))
        failed)
    ;; Stop early only once every one of them has exited.
    (while (and (< (length (setq failed (seq-remove #'my/agent--session-buffers
                                                    dirs)))
                   (length dirs))
                (< (float-time) deadline))
      (accept-process-output nil 0.1))
    failed))

(defun my/agent--exit-reason (dir)
  "Return the start of the exited agent's terminal in DIR, or nil."
  (when-let* ((dead (car (my/agent--buffers dir nil)))
              (text (with-current-buffer dead
                      (string-trim (buffer-substring-no-properties
                                    (point-min) (min (point-max) 200)))))
              ((not (string-empty-p text))))
    text))

(defun my/agent--launch-fresh (dir)
  "Start a new conversation in DIR after continuing one there failed."
  (let ((why (my/agent--exit-reason dir)))
    (my/agent--launch dir nil)
    (unless (my/agent--session-buffers dir)
      (user-error "The agent didn't start in %s" dir))
    (message "New conversation in %s: %s" dir
             (or why "continuing failed"))))

(defun my/agent--start-in (dir &optional resume)
  "Start an agent rooted at DIR.
With RESUME, continue a conversation (see `my/agent--launch'), or start a
new one when that fails."
  (my/agent--launch dir resume)
  (cond ((and resume (my/agent--await (list dir)))
         (my/agent--launch-fresh dir))
        ((not (my/agent--session-buffers dir))
         (user-error "The agent didn't start in %s" dir))))

(defun my/agent-dashboard-show ()
  "Show and refresh the sessions dashboard here, without selecting it."
  (require 'ai-code-session)
  (if (get-buffer-window ai-code-session-dashboard-buffer-name)
      (with-current-buffer ai-code-session-dashboard-buffer-name
        (ai-code-session-dashboard-refresh))
    (save-selected-window (ai-code-session-dashboard))))

;; Without this, opening a frame or switching workspace swaps the dashboard
;; for the Doom dashboard: its buffer belongs to no workspace, and its window
;; accepts any buffer. Only its own panel is locked: a locked file window
;; leaves files nowhere to open but a new frame.
(defun my/agent-dashboard-dedicate-a (&rest _)
  "Make the sessions dashboard's panel show nothing but the dashboard."
  (when-let* ((win (get-buffer-window ai-code-session-dashboard-buffer-name))
              ((window-parameter win 'window-side)))
    (set-window-dedicated-p win t)))

(advice-add 'ai-code-session-dashboard :after #'my/agent-dashboard-dedicate-a)

;; ai-code (since #618) shows the dashboard in a plain bottom split. The
;; layout check and saved layouts expect a side window: put it back in one.
(defvar ai-code-session-dashboard--display-action)
(with-eval-after-load 'ai-code-session
  (if (not (boundp 'ai-code-session-dashboard--display-action))
      (display-warning 'my/agent "ai-code no longer defines \
ai-code-session-dashboard--display-action: the dashboard may break the layout")
    (setq ai-code-session-dashboard--display-action
          '((display-buffer-reuse-window display-buffer-in-side-window)
            (side . bottom)
            (slot . 0)
            (window-height . fit-window-to-buffer)
            (preserve-size . (nil . t))))))

(defun my/agent--task-file (dir)
  "Return the task file linked into worktree DIR, or nil."
  (seq-find #'file-symlink-p (directory-files dir t "\\.org\\'")))

;; ai-code ties a task file to its worktree with a buffer-local setting made
;; when the file is created. It's lost when the file is reopened (e.g. after a
;; session restore), and prompts sent from the file would then go to the main
;; checkout. Re-tie it whenever a task file is opened.
(defun my/agent-bind-task-file-h ()
  "Tie a task file to the worktree it is linked into, if any."
  (when (and buffer-file-name
             (string-match-p "/\\.ai\\.code\\.files/[^/]+\\.org\\'"
                             buffer-file-name))
    (ignore-errors
      (require 'magit)
      (require 'ai-code)
      (let ((name (file-name-nondirectory buffer-file-name)))
        (when-let* ((dir (seq-find
                          (lambda (dir)
                            (let ((link (expand-file-name name dir)))
                              (and (file-symlink-p link)
                                   (file-equal-p link buffer-file-name))))
                          (mapcar #'car (cdr (magit-list-worktrees))))))
          (ai-code--set-session-project-root dir))))))

(add-hook 'find-file-hook #'my/agent-bind-task-file-h)

;; ai-code cleans up a dead agent by buffer name, so an agent started under a
;; name that was just freed can be dropped from the session list while it
;; runs. Put every live agent back before the list is read.
(defun my/agent-register-missing-a (&rest _)
  "Add live agent buffers missing from ai-code's session list back to it."
  (when (fboundp 'ai-code-backends-infra--sync-session-registry)
    (dolist (buf (buffer-list))
      (when-let* ((prefix (buffer-local-value
                           'ai-code-backends-infra--session-prefix buf))
                  (proc (get-buffer-process buf))
                  ((process-live-p proc))
                  ((not (ai-code-session-get buf)))
                  (dir (ai-code-backends-infra-session-directory buf)))
        (ai-code-backends-infra--sync-session-registry buf dir prefix)))))

(advice-add 'ai-code-session-refresh :before #'my/agent-register-missing-a)

;; ai-code never refreshes the dashboard by itself, so do it on a timer while
;; it's visible.
(defvar my/agent-dashboard-refresh-seconds 10
  "How often the visible sessions dashboard is refreshed.")

(defvar my/agent-dashboard-timer nil)

(defun my/agent-dashboard-refresh-visible ()
  "Refresh the sessions dashboard if a window shows it."
  (when-let* ((buf (get-buffer "*AI Code Sessions*"))
              ((get-buffer-window buf t)))
    (with-current-buffer buf
      (with-demoted-errors "Dashboard refresh: %S"
        (ai-code-session-dashboard-refresh)))))

(when (timerp my/agent-dashboard-timer)
  (cancel-timer my/agent-dashboard-timer))
(setq my/agent-dashboard-timer
      (run-with-timer my/agent-dashboard-refresh-seconds
                      my/agent-dashboard-refresh-seconds
                      #'my/agent-dashboard-refresh-visible))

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

(defun my/agent--offer-pull (root)
  "Offer to pull the main checkout ROOT when its upstream has new commits.
Never blocks: a failed fetch or pull is reported and the task goes on."
  (let ((default-directory root))
    (when-let* ((upstream (magit-git-string "rev-parse" "--abbrev-ref"
                                            "--symbolic-full-name" "@{upstream}")))
      (if (not (my/agent--fetch))
          (progn (message "Couldn't fetch %s; starting from what is here" upstream)
                 (sit-for 1.5))
        (let ((behind (string-to-number
                       (or (magit-git-string "rev-list" "--count"
                                             (concat "HEAD.." upstream))
                           "0"))))
          (when (and (> behind 0)
                     (y-or-n-p (format "%s is %d commit(s) behind %s. Pull first? "
                                       (or (magit-get-current-branch) "HEAD")
                                       behind upstream)))
            (unless (zerop (magit-call-git "merge" "--ff-only" upstream))
              (message "Couldn't fast-forward (local changes or diverged); pick %s as the start point instead"
                       upstream)
              (sit-for 2))))))))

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
The worktree goes in the repo's .worktrees/ folder. You're offered an
ai-code task file; describe the task there. The agent opens on the right."
  (interactive)
  (require 'magit)
  (require 'ai-code)
  (require 'ai-code-git)
  (let* ((root (my/agent--repo-root))
         (default-directory root)
         (repo (my/agent--repo-name root))
         (_ (my/agent--offer-pull root))
         (start (magit-read-starting-point "Start task from"))
         (branch (my/agent--read-branch start))
         (workspace (format "%s:%s" repo branch))
         (path nil))
    (when (+workspace-exists-p workspace)
      (user-error "Workspace %s already exists; jump to it with SPC j j" workspace))
    (setq path (my/agent--create-worktree root branch start))
    (my/agent--make-workspace workspace path)
    (+workspace-switch workspace)
    (delete-other-windows)
    (dired path)
    (my/agent--create-task-file root path branch)
    (delete-other-windows)
    (if-let* ((task (my/agent--task-file path)))
        (progn
          ;; The link into the worktree must not be committed either.
          (my/agent--exclude root (concat "/" (file-name-nondirectory task)))
          (find-file task))
      (dired path))
    (my/agent--start-in path)
    (my/agent--ensure-layout)))

;;;; Dispatched tasks

(defvar my/agent-dispatch-prefix "dispatch-"
  "Prefix of the worktree folders `my/agent-task-start' creates.")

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
  (let ((kill-buffer-query-functions nil))
    (mapc #'kill-buffer (append (my/agent--buffers path t)
                                (my/agent--buffers path nil))))
  (when (+workspace-exists-p workspace)
    (+workspace-kill workspace))
  (magit-call-git "worktree" "remove" "--force" path))

(defun my/agent-task-start (repo prompt &optional permission-mode)
  "Start an agent on PROMPT in a new worktree of REPO, without asking.
The worktree, REPO/.worktrees/dispatch-..., is detached at a fresh
origin/main; its workspace is created without switching to it. With
PERMISSION-MODE, the agent runs in that mode, also when resumed. Signal an
error, after removing what was made, when the agent doesn't start. Return
the workspace name. agentfiles dispatch calls it through emacsclient,
passing REPO and PROMPT in `server-eval-args-left' (see README.md)."
  (require 'magit)
  (require 'ai-code)
  (let* ((default-directory (file-name-as-directory (expand-file-name repo)))
         (root (my/agent--repo-root))
         (default-directory root)
         (name (my/agent--dispatch-name prompt))
         (workspace (format "%s:%s" (my/agent--repo-name root) name))
         (switches
          (when permission-mode
            (if-let* ((spec (my/agent--backend :permission-mode)))
                (mapcar (lambda (a) (format a permission-mode)) spec)
              (error "Backend %s has no permission mode" ai-code-selected-backend))))
         path)
    (with-demoted-errors "Dispatch cleanup: %S"
      (my/agent-dispatch-cleanup root))
    (unless (my/agent--fetch "origin")
      (error "Couldn't fetch origin in %s" root))
    (setq path (my/agent--create-worktree root name "origin/main" t))
    (condition-case err
        (let ((persp (my/agent--make-workspace workspace path)))
          (set-persp-parameter 'my/agent-switches switches persp)
          ;; ai-code shows a new agent in the selected frame: the one in use.
          (cl-letf (((symbol-function
                      'ai-code-backends-infra--display-buffer-in-side-window)
                     #'ignore))
            (my/agent--launch path nil (list prompt)))
          (when (my/agent--await (list path))
            (error "The agent didn't start in %s: %s" path
                   (or (my/agent--exit-reason path) "no reason shown")))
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
         (idle-fn (my/agent--backend :idle-seconds))
         (shown (my/agent--shown-workspaces))
         removed kept)
    (dolist (line (magit-git-lines "worktree" "list" "--porcelain"))
      (when (string-prefix-p prefix line)
        (let* ((dir (file-name-as-directory (substring line 9)))
               (running (my/agent--session-buffers dir))
               (idle (and running idle-fn (funcall idle-fn dir)))
               (workspace (my/agent--workspace-for dir)))
          (when (or (not running)
                    (and idle (> idle (* 3600 my/agent-dispatch-idle-hours))))
            (if (or (member workspace shown) (not (my/agent--pushed-p dir)))
                (push dir kept)
              (let ((branch (let ((default-directory dir))
                              (magit-get-current-branch)))
                    (kill-buffer-query-functions nil))
                (my/agent--stop running)
                (mapc #'kill-buffer (my/agent--buffers dir nil))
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
  (require 'ai-code)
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

(defun my/agent--stop (buffers)
  "Kill the agent BUFFERS and wait until their processes are gone.
A new agent's buffer gets the old one's name, and ai-code cleans up a dead
agent by buffer name: started too early, the new one is dropped from the
dashboard."
  (let ((procs (delq nil (mapcar #'get-buffer-process buffers)))
        (kill-buffer-query-functions nil)
        (tries 60))
    (mapc #'kill-buffer buffers)
    (while (and (seq-some #'process-live-p procs) (> (cl-decf tries) 0))
      (accept-process-output nil 0.05))
    (accept-process-output nil 0.05)))

(defun my/agent-resume (&optional fresh)
  "Start the agent for the current workspace's checkout.
One already running there is restarted, after asking. Its conversation is
continued (else the workspace's last one); with prefix FRESH
\(\\[universal-argument]), a new one is started instead."
  (interactive "P")
  (require 'ai-code)
  (let* ((dir (my/agent--current-dir))
         (running (my/agent--session-buffers dir))
         (conversation (unless fresh (my/agent--conversation dir))))
    (when running
      (unless (my/agent--yes-p (format "Restart the agent in %s?" dir))
        (user-error "Cancelled"))
      (my/agent--stop running))
    (my/agent--start-in dir conversation)))

(defun my/agent-pick ()
  "Pick an earlier conversation for the current workspace's checkout.
Stops the agent running there first, after asking."
  (interactive)
  (require 'ai-code)
  (let* ((dir (my/agent--current-dir))
         (running (my/agent--session-buffers dir)))
    (when running
      (unless (y-or-n-p "Stop the running agent and pick another conversation? ")
        (user-error "Cancelled"))
      (my/agent--stop running))
    ;; Picking a conversation that is still a background session makes
    ;; Claude Code exit, and the terminal closes.
    (my/agent--before-continue dir)
    (with-current-buffer (dired-noselect dir)
      (ai-code-cli-resume))))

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

(defun my/agent--panel-buffer-p (buffer)
  "Non-nil if BUFFER belongs in a panel: an agent, a file tree or the dashboard."
  (or (buffer-local-value 'ai-code-backends-infra--session-prefix buffer)
      (eq (buffer-local-value 'major-mode buffer) 'treemacs-mode)
      (equal (buffer-name buffer) ai-code-session-dashboard-buffer-name)))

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
          ;; A split ai-code made for the dashboard, maybe in a saved layout:
          ;; close it rather than leave an extra file window.
          (if (and (equal (buffer-name panel) ai-code-session-dashboard-buffer-name)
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
  (require 'ai-code-session)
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
        (ai-code-backends-infra--display-buffer-in-side-window agent))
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

(defun my/agent--workspace-for (dir)
  "Return the name of the workspace whose checkout is DIR, or nil."
  (seq-find (lambda (name)
              (when-let* ((d (my/agent--workspace-dir name)))
                (file-equal-p d dir)))
            (+workspace-list-names)))

(defun my/agent-dashboard-visit-a (fn &rest args)
  "Jump to the session's workspace instead of showing its buffer here.
Call FN with ARGS when the session has no workspace."
  (if-let* ((session (ai-code-session-dashboard--session-at-point))
            (root (ai-code-session-repo-root session))
            (name (my/agent--workspace-for root)))
      (progn
        (+workspace-switch name)
        (my/agent--ensure-layout)
        (when-let* ((win (get-buffer-window (ai-code-session-buffer session))))
          (select-window win)))
    (apply fn args)))

(advice-add 'ai-code-session-dashboard-visit :around #'my/agent-dashboard-visit-a)

;; Evil-friendly dashboard keys. ai-code binds its own k (kill) and g (refresh)
;; in normal state: unbind them so k moves the cursor and g stays a prefix.
(map! :after ai-code-session
      :map ai-code-session-dashboard-mode-map
      :n "k"   nil
      :n "g"   nil
      :n "RET" #'ai-code-session-dashboard-visit
      :n "gr"  #'ai-code-session-dashboard-refresh
      :n "x"   #'ai-code-session-dashboard-kill-session
      :n "D"   #'ai-code-session-dashboard-open-diff
      :n "q"   #'quit-window)

(defun my/agent-resume-all ()
  "Continue the agent in every task and repo home workspace, with its panels.
Runs after a session restore. The scratch workspace is skipped."
  (interactive)
  (require 'ai-code)
  (let ((origin (+workspace-current-name))
        started skipped)
    (dolist (name (+workspace-list-names))
      (when-let* ((dir (my/agent--workspace-dir name))
                  ((file-directory-p dir)))
        (+workspace-switch name)
        (condition-case nil
            (progn
              (unless (my/agent--session-buffers dir)
                (my/agent--launch dir (my/agent--conversation dir name))
                (push (cons name dir) started))
              (my/agent--ensure-layout))
          (error (push name skipped)))))
    ;; One wait for all of them, then a new conversation wherever continuing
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
Ask with `q' in the ai-code menu, or use plan mode, so it doesn't edit main."
  (interactive)
  (require 'magit)
  (require 'ai-code)
  (let* ((root (my/agent--repo-root))
         (default-directory root)
         (workspace (format "%s:%s" (my/agent--repo-name root)
                            (or (magit-get-current-branch) "home")))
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
  (require 'ai-code)
  (make-directory my/agent-scratch-dir t)
  (+workspace-switch "scratch" t)
  (unless (my/agent--session-buffers my/agent-scratch-dir)
    (delete-other-windows)
    (find-file (expand-file-name "notes.org" my/agent-scratch-dir))
    (my/agent--start-in my/agent-scratch-dir)))

(defun my/agent--close-workspace (name)
  "Kill workspace NAME and land in the previous one with its layout intact.
`+workspace/kill' replaces the selected window's buffer with the Doom
dashboard when it isn't a file buffer, which wrecks an agent or sessions
dashboard window."
  (let ((next (or (and (+workspace-exists-p +workspace--last)
                       (not (equal +workspace--last name))
                       +workspace--last)
                  (car (remove name (+workspace-list-names))))))
    (if (not next)
        (+workspace/kill name)
      (+workspace-kill name)
      (+workspace-switch next)
      (when (my/agent--workspace-dir)
        (my/agent--ensure-layout)))))

(defun my/agent--yes-p (prompt)
  "Ask PROMPT, yes by default: RET or y is yes, n is no."
  (let ((read-char-choice-use-read-key t))
    (memq (read-char-choice (concat prompt " [Y/n] ") '(?y ?Y ?n ?N ?\r))
          '(?y ?Y ?\r))))

(defun my/agent-finish ()
  "Finish the current task after merging it.
Stops its agent, removes the worktree and closes the workspace.
The task file stays in the main repo's .ai.code.files/."
  (interactive)
  (require 'magit)
  (let* ((dir (my/agent--current-dir))
         (default-directory dir)
         (main (my/agent--repo-root))
         (branch (magit-get-current-branch))
         (workspace (+workspace-current-name))
         (merged nil))
    (when (file-equal-p dir main)
      (user-error "This is the main checkout, not a task worktree"))
    ;; The linked task file is just a symlink; the real file stays in main.
    (let ((untracked (cl-remove-if
                      (lambda (f) (file-symlink-p (expand-file-name f dir)))
                      (magit-untracked-files))))
      (let ((changed (delete-dups (append (magit-staged-files)
                                          (magit-unstaged-files)
                                          untracked))))
        (when changed
          (user-error "Commit or discard first (SPC j g): %s"
                      (string-join changed ", ")))))
    ;; Merged means: in the main checkout, or in its upstream as last fetched
    ;; (a PR merged on GitHub that hasn't been pulled yet).
    (let ((targets (let ((default-directory main))
                     (my/agent--fetch)
                     (delq nil (list (magit-rev-parse "HEAD")
                                     (magit-git-string "rev-parse" "--verify"
                                                       "--quiet" "@{upstream}"))))))
      (setq merged (seq-some #'my/agent--merged-p targets))
      (unless merged
        (unless (y-or-n-p (format "%s is not merged into the main checkout or its upstream. Remove anyway? "
                                  branch))
          (user-error "Cancelled"))))
    (unless (my/agent--yes-p (format "Stop the agent and remove worktree %s?" dir))
      (user-error "Cancelled"))
    (let ((kill-buffer-query-functions nil))
      (mapc #'kill-buffer (my/agent--session-buffers dir)))
    (dolist (link (directory-files dir t "\\.org\\'"))
      (when (file-symlink-p link) (delete-file link)))
    (let ((default-directory main))
      (unless (zerop (magit-call-git "worktree" "remove" dir))
        (user-error "git worktree remove failed; see the *magit-process* buffer"))
      (when (and branch (my/agent--yes-p (format "Also delete branch %s?" branch)))
        ;; Git's own -d refuses a squash-merged branch; force it once we
        ;; know the work is on main.
        (unless (zerop (magit-call-git "branch" (if merged "-D" "-d") branch))
          (message "Branch %s not deleted (not fully merged?); use Magit b x" branch))))
    (my/agent--close-workspace workspace)
    (message "Task %s finished" workspace)))

(defun my/ask (question)
  "Ask QUESTION once, without a session. The answer shows in *ask*.
Runs in the current project, so the agent can read its files."
  (interactive "sAsk: ")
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
                       (insert text)))))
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
       :desc "Pick a past conversation"  "p" #'my/agent-pick
       :desc "Repo home (questions)"     "h" #'my/agent-home
       :desc "Clean up dispatched tasks" "c" #'my/agent-dispatch-cleanup
       :desc "Scratch agent"             "s" #'my/agent-scratch
       :desc "Ask once"                  "a" #'my/ask
       :desc "Sessions dashboard"        "d" #'ai-code-session-dashboard
       :desc "Jump to workspace"         "j" #'+workspace/switch-to))
