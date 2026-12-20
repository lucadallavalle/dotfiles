;;; functions/history.el -*- lexical-binding: t; -*-

(require 'json)
(require 'tabulated-list)

(defun my/agent-history--checkout-key (dir)
  "Return the archive key for checkout DIR."
  (secure-hash 'sha256 (file-truename (directory-file-name dir))))

(defun my/agent-history--transcripts (dir)
  "List the agent-shell transcript files under checkout DIR."
  (let ((path (expand-file-name ".agent-shell/transcripts" dir)))
    (when (file-directory-p path)
      (directory-files path t "\\.md\\'"))))

(defun my/agent-history-archive (dir)
  "Preserve DIR's transcripts before removing its worktree."
  (when-let* ((files (my/agent-history--transcripts dir))
              (archive (doom-profile-data-dir
                        t "agent-history" "transcripts"
                        (my/agent-history--checkout-key dir))))
    (with-file-modes #o700 (make-directory archive t))
    (dolist (file files)
      (when (and (file-regular-p file) (not (file-symlink-p file)))
        (let ((temp (make-temp-file (expand-file-name ".transcript-" archive))))
          (unwind-protect
              (progn
                (copy-file file temp t t)
                (set-file-modes temp #o600)
                (rename-file temp (expand-file-name (file-name-nondirectory file) archive) t))
            (when (file-exists-p temp) (delete-file temp))))))))

(defun my/agent-history--files ()
  "Return local active and archived transcript paths."
  (let* ((archive (doom-profile-data-dir t "agent-history" "transcripts"))
         (dirs (delete-dups
                (delq nil
                      (append (mapcar #'my/agent--workspace-dir (+workspace-list-names))
                              (when (featurep 'agent-shell)
                                (mapcar (lambda (buf)
                                          (buffer-local-value 'default-directory buf))
                                        (agent-shell-buffers)))
                              (bound-and-true-p projectile-known-projects))))))
    (delete-dups
     (append (when (file-directory-p archive)
               (directory-files-recursively archive "\\.md\\'"))
             (mapcan (lambda (dir)
                       (unless (file-remote-p dir)
                         (my/agent-history--transcripts dir)))
                     dirs)))))

(defun my/agent-history--field (name end)
  "Read the JSON-quoted frontmatter field NAME before END."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward (concat "^" name ": \\(\".*\"\\)$") end t)
      (ignore-errors (json-parse-string (match-string-no-properties 1))))))

(defun my/agent-history--legacy-id (file)
  "Identify a transcript FILE without a session ID, including after archival."
  (let* ((dir (file-name-directory file))
         (parent (file-name-directory (directory-file-name dir)))
         (checkout (file-name-directory (directory-file-name parent)))
         (archive (file-name-as-directory
                   (doom-profile-data-dir t "agent-history" "transcripts")))
         (key (if (equal parent archive)
                  (file-name-nondirectory (directory-file-name dir))
                (my/agent-history--checkout-key checkout))))
    (concat key ":" (file-name-nondirectory file))))

(defun my/agent-history--describe (file query)
  "Describe transcript FILE if it matches literal QUERY."
  (condition-case nil
      (when (and (file-regular-p file) (not (file-symlink-p file)))
        (with-temp-buffer
          (insert-file-contents file nil 0 (and (string-empty-p query) 8192))
          (let ((case-fold-search t))
            (when (or (string-empty-p query) (search-forward query nil t))
              (goto-char (point-min))
              (let* ((end (when (looking-at "---\n") (search-forward "\n---\n" nil t)))
                     (cwd (or (and end (my/agent-history--field "working_directory" end))
                              ""))
                     (agent (and end (my/agent-history--field "agent" end)))
                     (id (and end (my/agent-history--field "session_id" end)))
                     (title (when (re-search-forward "^## User ([^\n]*)\n+" nil t)
                              (string-trim (buffer-substring-no-properties
                                            (point) (line-end-position))))))
                (vector (if id (concat agent ":" id) (my/agent-history--legacy-id file))
                        file cwd
                        (if (and title (not (string-empty-p title)))
                            (truncate-string-to-width title 160)
                          (file-name-base file))
                        (float-time (file-attribute-modification-time
                                     (file-attributes file)))))))))
    (file-error nil)))

(defun my/agent-history--index (query)
  "Return transcript rows whose text contains QUERY, a literal string."
  (delq nil (mapcar (lambda (file) (my/agent-history--describe file query))
                    (my/agent-history--files))))

(defun my/agent-history--read-transcript (file)
  "Return the text of FILE if it belongs to local History."
  (unless (and (member file (my/agent-history--files))
               (file-regular-p file) (not (file-symlink-p file)))
    (user-error "Transcript is no longer available; refresh History"))
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defvar my/agent-history--pins 'unread)
(defvar-local my/agent-history--query "")
(defvar-local my/agent-history--local nil)
(defvar-local my/agent-history--server nil)
(defvar-local my/agent-history--request nil)

(defun my/agent-history--pin-file ()
  "Return the file storing conversation pins."
  (doom-profile-data-dir t "agent-history" "pins.el"))

(defun my/agent-history--load-pins ()
  "Load pinned conversation IDs once."
  (when (eq my/agent-history--pins 'unread)
    (setq my/agent-history--pins
          (when (file-readable-p (my/agent-history--pin-file))
            (with-temp-buffer
              (insert-file-contents (my/agent-history--pin-file))
              (let* ((read-circle nil)
                     (pins (read (current-buffer))))
                (unless (and (proper-list-p pins)
                             (seq-every-p (lambda (id)
                                            (and (consp id) (stringp (car id))
                                                 (stringp (cdr id))))
                                          pins))
                  (error "Invalid History pins"))
                pins))))))

(defun my/agent-history--render ()
  "Show pinned conversations first, newest first within each group."
  (let ((seen (make-hash-table :test #'equal))
        pinned entries)
    (dolist (source (list (cons "Local" my/agent-history--local)
                          (cons my/agent-dashboard-server-host my/agent-history--server)))
      (dolist (row (sort (copy-sequence (cdr source))
                         (lambda (a b) (> (aref a 4) (aref b 4)))))
        (seq-let (id file cwd title time) row
          (let* ((key (cons (car source) id))
                 (pin (member key my/agent-history--pins)))
            (unless (gethash key seen)
              (puthash key t seen)
              (let ((entry (list key
                                 (vector (if pin "*" " ")
                                         (format-time-string "%F %H:%M" time)
                                         (car source)
                                         (propertize (replace-regexp-in-string "[[:cntrl:]]" " " title)
                                                     'my/agent-history-file file)
                                         (replace-regexp-in-string "[[:cntrl:]]" " " cwd)))))
                (if pin (push entry pinned) (push entry entries))))))))
    (setq tabulated-list-entries
          (append (sort pinned #'my/agent-history--newer-p)
                  (sort entries #'my/agent-history--newer-p)))
    (tabulated-list-print t)))

(defun my/agent-history--newer-p (a b)
  (string> (aref (cadr a) 1) (aref (cadr b) 1)))

(defun my/agent-history-refresh ()
  "Refresh History without starting or changing any agent."
  (interactive)
  (my/agent-history--load-pins)
  (let ((buffer (current-buffer))
        (request (list my/agent-history--query)))
    (setq my/agent-history--request request
          my/agent-history--local (my/agent-history--index my/agent-history--query)
          my/agent-history--server nil
          header-line-format (when my/agent-dashboard-server-host " Loading server history…"))
    (my/agent-history--render)
    (when my/agent-dashboard-server-host
      (my/agent--server-eval
       `(my/agent-history--index ,my/agent-history--query)
       (lambda (rows ok)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (eq request my/agent-history--request)
               (if (and ok (proper-list-p rows)
                        (seq-every-p
                         (lambda (row)
                           (pcase row
                             (`[,(pred stringp) ,(pred stringp) ,(pred stringp)
                                ,(pred stringp) ,(pred numberp)] t)))
                         rows))
                   (setq my/agent-history--server rows header-line-format nil)
                 (setq header-line-format " Server history unavailable — g r to retry"))
               (my/agent-history--render)))))))))

(defun my/agent-history-search (query)
  "Search full transcript text for QUERY; an empty search clears the filter."
  (interactive (list (read-string "Search transcripts (empty clears): "
                                  my/agent-history--query)))
  (setq my/agent-history--query query)
  (my/agent-history-refresh))

(defun my/agent-history-pin ()
  "Toggle the selected conversation's persistent pin."
  (interactive)
  (let* ((id (or (tabulated-list-get-id) (user-error "No conversation here")))
         (pins (if (member id my/agent-history--pins)
                   (remove id my/agent-history--pins)
                 (cons id my/agent-history--pins)))
         (file (my/agent-history--pin-file)))
    (with-file-modes #o700 (make-directory (file-name-directory file) t))
    (let ((temp (make-temp-file (concat file "-"))))
      (unwind-protect
          (progn
            (with-temp-file temp (prin1 pins (current-buffer)))
            (rename-file temp file t))
        (when (file-exists-p temp) (delete-file temp))))
    (setq my/agent-history--pins pins)
    (my/agent-history--render)))

(defun my/agent-history--show-transcript (text)
  "Display TEXT in a read-only buffer without visiting a file."
  (let ((buffer (get-buffer-create "*Agent Transcript*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text)
        (goto-char (point-min))
        (special-mode)))
    (pop-to-buffer buffer)))

(defun my/agent-history-open ()
  "Read the selected conversation without starting its agent."
  (interactive)
  (let* ((id (or (tabulated-list-get-id) (user-error "No conversation here")))
         (title (aref (tabulated-list-get-entry) 3))
         (file (get-text-property 0 'my/agent-history-file title))
         (buffer (current-buffer)))
    (if (equal (car id) "Local")
        (my/agent-history--show-transcript (my/agent-history--read-transcript file))
      (message "Loading server transcript…")
      (my/agent--server-eval
       `(my/agent-history--read-transcript ,file)
       (lambda (text ok)
         (if (and ok (stringp text))
             (when (eq (window-buffer (selected-window)) buffer)
               (my/agent-history--show-transcript text))
           (message "Server transcript unavailable; refresh History")))))))

(define-derived-mode my/agent-history-mode tabulated-list-mode "Agent History"
  "Browse and search agent-shell transcripts without starting agents."
  (setq tabulated-list-format [(" " 1 nil) ("Updated" 16 nil)
                               ("Where" 8 nil) ("Conversation" 52 nil) ("Checkout" 0 nil)]
        tabulated-list-padding 1)
  (tabulated-list-init-header))

(map! :map my/agent-history-mode-map
      :n "RET" #'my/agent-history-open
      :n "/"   #'my/agent-history-search
      :n "p"   #'my/agent-history-pin
      :n "gr"  #'my/agent-history-refresh
      :n "h"   #'quit-window
      :n "q"   #'quit-window)

(defun my/agent-history ()
  "Open the read-only conversation history."
  (interactive)
  (pop-to-buffer (get-buffer-create "*Agent History*"))
  (unless (derived-mode-p 'my/agent-history-mode)
    (my/agent-history-mode))
  (my/agent-history-refresh))
