;;; ratex-core.el --- Process management for ratex.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: ratex.el contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (jsonrpc "1.0.24"))
;; Keywords: tex, math, tools

;;; Commentary:

;; Core backend process management for ratex.el.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defcustom ratex-backend-binary
  (concat "backend/target/release/ratex-editor-backend"
          (if (eq system-type 'windows-nt) ".exe" ""))
  "Path to the backend binary managed by ratex.el.

If relative, it is resolved from `ratex-backend-root' when set, otherwise from
the discovered ratex.el installation root."
  :type 'string)

(defcustom ratex-backend-root nil
  "Absolute path to the ratex.el repository root.

Set this when auto-detection cannot reliably find the backend location."
  :type '(choice (const :tag "Auto detect" nil)
                 directory))

(defcustom ratex-auto-download-backend t
  "When non-nil, download the backend automatically if needed before startup."
  :type 'boolean)

(defcustom ratex-backend-release-repo "gongshangzheng/ratex.el"
  "GitHub repository that hosts backend release binaries."
  :type 'string)

(defcustom ratex-backend-version "0.1.1"
  "Release version of the backend binary this ratex.el expects.

The download URL pins this version instead of following the latest release, so
a matching release must exist (`v<version>' tag with the platform assets).  It
must stay in sync with the `version' field of `backend/Cargo.toml'; a test
asserts that."
  :type 'string)

(defvar ratex--backend-reported-version nil
  "Version string reported by the running backend, or nil when unknown.")

(defvar ratex--version-mismatch-handled nil
  "Non-nil once a version mismatch was acted upon for the current process.")

(defvar ratex--version-redownload-done nil
  "Non-nil once a mismatched backend was re-downloaded in this session.")

(defvar ratex--process nil)
(defvar ratex--process-buffer " *ratex-backend*")
(defvar ratex--pending (make-hash-table :test #'eql))
(defvar ratex--next-id 0)
(defvar ratex--read-buffer "")
(defvar ratex-timing-enabled (and (getenv "RATEX_TIMING") t)
  "Non-nil when backend and batch timings are reported to the echo area.
Silent unless the `RATEX_TIMING' environment variable is set.")
(defvar ratex--startup-warned nil)
(defvar ratex--startup-callbacks nil)
(defvar ratex--download-in-progress nil)

(defun ratex-root ()
  "Return the installed root directory of ratex.el."
  (or (and ratex-backend-root
           (file-name-as-directory (expand-file-name ratex-backend-root)))
      (ratex--discover-root)
      (error "Could not determine ratex.el root; set `ratex-backend-root'")))

(defun ratex-backend-live-p ()
  "Return non-nil when the backend process is alive."
  (and ratex--process (process-live-p ratex--process)))

(defun ratex--backend-platform-supported-p ()
  "Return non-nil when a backend binary exists for this platform."
  (memq system-type '(gnu/linux darwin windows-nt)))

(defun ratex--fail-pending-requests (reason)
  "Fail every pending backend request with REASON.

Requests must never be left pending: a stuck request makes the formula
waiting for it unrenderable for the rest of the session."
  (let ((pending ratex--pending)
        (response (list (cons 'ok :false)
                        (cons 'error (or reason "backend request failed")))))
    (setq ratex--pending (make-hash-table :test #'eql))
    (maphash (lambda (_id callback)
               (condition-case err
                   (funcall callback response)
                 (error
                  (display-warning
                   'ratex
                   (format "RaTeX: request failure handler errored: %s"
                           (error-message-string err))
                   :error))))
             pending)))

(defun ratex-start-backend (&optional callback)
  "Start the backend process if needed.

When CALLBACK is non-nil, invoke it with the live process once startup
succeeds.  Startup failures fail every pending request instead of leaving
it waiting forever."
  (cond
   ((ratex-backend-live-p)
    (when callback
      (funcall callback ratex--process))
    ratex--process)
   (ratex--download-in-progress
    (when callback
      (push callback ratex--startup-callbacks))
    nil)
   ((not (ratex--backend-platform-supported-p))
    (let ((reason (format "RaTeX backend is not available for %s" system-type)))
      (ratex--warn reason)
      (ratex--fail-pending-requests reason)
      nil))
   ((ratex--backend-ready-p)
    (condition-case err
        (progn
          (ratex--launch-backend)
          (when callback
            (funcall callback ratex--process))
          ratex--process)
      (error
       (if ratex-auto-download-backend
           (progn
             (ratex--delete-backend-binary)
             (when callback
               (push callback ratex--startup-callbacks))
             (ratex--download-backend-async))
         (let ((reason (error-message-string err)))
           (ratex--warn (format "RaTeX backend launch failed: %s" reason))
           (ratex--fail-pending-requests reason)
           nil)))))
   (ratex-auto-download-backend
    (when callback
      (push callback ratex--startup-callbacks))
    (ratex--download-backend-async)
    nil)
   (t
    (ratex--warn "RaTeX backend binary is missing. Run `M-x ratex-download-backend`.")
    (ratex--fail-pending-requests "RaTeX backend binary is missing")
    nil)))

(defun ratex-stop-backend ()
  "Stop the backend process."
  (interactive)
  (when (ratex-backend-live-p)
    (delete-process ratex--process))
  (setq ratex--process nil))

(defun ratex-download-backend ()
  "Download the backend binary of `ratex-backend-version' from GitHub Releases."
  (interactive)
  (if ratex--download-in-progress
      (message "RaTeX backend download already in progress.")
    (setq ratex--version-redownload-done nil)
    (ratex--download-backend-async)))

(defun ratex--download-backend-async ()
  "Start an asynchronous download of the backend binary."
  (require 'url)
  (let* ((binary (ratex--backend-binary-path))
         (directory (file-name-directory binary))
         (url (ratex--backend-download-url)))
    (setq ratex--startup-warned nil)
    (setq ratex--download-in-progress t)
    (make-directory directory t)
    (message "Downloading RaTeX backend from %s..." url)
    (url-retrieve
     url
     (lambda (status)
       (let ((callbacks (nreverse ratex--startup-callbacks))
             (temp-file (make-temp-file
                         "ratex-backend-"
                         nil
                         (if (eq system-type 'windows-nt) ".exe" ""))))
         (setq ratex--startup-callbacks nil)
         (setq ratex--download-in-progress nil)
         (unwind-protect
             (if (or (not status)
                     (plist-get status :error))
                 (let* ((err (plist-get status :error))
                        (reason (if err
                                    (error-message-string err)
                                  "unknown error")))
                   (ratex--warn
                    (format "RaTeX backend download failed: %s" reason))
                   (ratex--fail-pending-requests
                    (format "RaTeX backend download failed: %s" reason)))
               (goto-char (point-min))
               (re-search-forward "\r?\n\r?\n" nil t)
               (ratex--write-url-response-body temp-file)
               (ratex--validate-backend-file temp-file url)
               (rename-file temp-file binary t)
               (unless (eq system-type 'windows-nt)
                 (set-file-modes binary #o755))
               (message "RaTeX backend downloaded to %s" binary)
               (condition-case err
                   (ratex--launch-backend)
                 (error
                  (let ((reason (error-message-string err)))
                    (ratex--warn
                     (format "RaTeX backend launch failed: %s" reason))
                    (ratex--fail-pending-requests reason)
                    (setq callbacks nil))))
               (dolist (cb callbacks)
                 (when (ratex-backend-live-p)
                   (funcall cb ratex--process))))
           (when (file-exists-p temp-file)
             (delete-file temp-file)))))
     nil t)))

(defcustom ratex-backend-build-command
  '("cargo" "build" "--release" "--manifest-path" "backend/Cargo.toml")
  "Command used to build the backend binary locally.

The default matches the GitHub Actions release build."
  :type '(repeat string))

(defvar ratex--build-process nil)
(defvar ratex--build-buffer " *ratex-backend-build*")

(defun ratex-build-backend ()
  "Build the backend binary locally using cargo.
This is intended for developers who want to compile from source
instead of downloading a pre-built binary."
  (interactive)
  (when (ratex--build-in-progress-p)
    (error "A backend build is already in progress"))
  (let* ((root (ratex-root))
         (default-directory root)
         (program (car ratex-backend-build-command))
         (args (cdr ratex-backend-build-command)))
    (message "Building RaTeX backend...")
    (setq ratex--build-process
          (make-process
           :name "ratex-backend-build"
           :buffer ratex--build-buffer
           :command (cons program args)
           :coding 'utf-8-unix
           :connection-type 'pipe
           :noquery t
           :sentinel
           (lambda (_proc event)
             (unless (process-live-p ratex--build-process)
               (let ((success (= (process-exit-status ratex--build-process) 0)))
                 (setq ratex--build-process nil)
                 (if success
                     (message "RaTeX backend build finished.")
                   (ratex--warn "RaTeX backend build failed.")))))))))

(defun ratex--build-in-progress-p ()
  "Return non-nil if a backend build is in progress."
  (and ratex--build-process (process-live-p ratex--build-process)))

(defun ratex-request (payload callback)
  "Send PAYLOAD to backend and invoke CALLBACK with parsed response."
  (let ((id (cl-incf ratex--next-id))
        (origin-buffer (current-buffer))
        (data nil))
    (setq data (append (list (cons 'id id)) payload))
    (puthash
     id
     (lambda (response)
       (when (buffer-live-p origin-buffer)
         (with-current-buffer origin-buffer
           (funcall callback response))))
     ratex--pending)
    (ratex-start-backend
     (lambda (proc)
       (when (process-live-p proc)
         (process-send-string proc (concat (json-encode data) "\n")))))
    id))

(defun ratex-ping (callback)
  "Ping the backend and invoke CALLBACK with the response."
  (ratex-request '((type . "ping")) callback))

(defun ratex-request-batch (payloads callback)
  "Send PAYLOADS to the backend as one `render_batch' request.

Each payload is a render request without an id; ids are assigned here.  The
backend answers one line for the whole batch, and every item of that answer
repeats the id it was sent with, so CALLBACK receives (RESULTS . IDS): RESULTS
holds the per-item responses and IDS the ids in payload order."
  (let* ((ids (mapcar (lambda (_payload) (cl-incf ratex--next-id)) payloads))
         (batch-id (cl-incf ratex--next-id))
         (origin-buffer (current-buffer))
         (items (vconcat
                 (cl-mapcar (lambda (id payload) (cons (cons 'id id) payload))
                            ids payloads)))
         (data (list (cons 'id batch-id)
                     (cons 'type "render_batch")
                     (cons 'items items))))
    (puthash
     batch-id
     (lambda (response)
       (when (buffer-live-p origin-buffer)
         (with-current-buffer origin-buffer
           (funcall callback (cons (alist-get 'results response) ids)))))
     ratex--pending)
    (ratex-start-backend
     (lambda (proc)
       (when (process-live-p proc)
         (process-send-string proc (concat (json-encode data) "\n")))))
    batch-id))

(defun ratex--process-filter (_proc chunk)
  "Process backend output CHUNK."
  (setq ratex--read-buffer (concat ratex--read-buffer chunk))
  (let (line)
    (while (string-match "\n" ratex--read-buffer)
      (setq line (substring ratex--read-buffer 0 (match-beginning 0)))
      (setq ratex--read-buffer (substring ratex--read-buffer (match-end 0)))
      (unless (string-empty-p line)
        (ratex--dispatch-line line)))))

(defun ratex--dispatch-line (line)
  "Dispatch one backend output LINE.

Malformed output means the protocol is broken: report it and fail what is
pending instead of dropping the response silently."
  (let* ((json-object-type 'alist)
         (json-key-type 'symbol)
         (json-array-type 'list)
         (json-false :false)
         (parsed (condition-case err
                     (cons 'ok (json-read-from-string line))
                   (error (cons 'error err)))))
    (if (eq (car parsed) 'ok)
        (let* ((data (cdr parsed))
               (id (alist-get 'id data))
               (callback (gethash id ratex--pending)))
          (cond
           ((alist-get 'timing data)
            (when ratex-timing-enabled
              (message "ratex-timing backend %s" (string-trim line))))
           (callback
            (remhash id ratex--pending)
            (funcall callback data))))
      (let ((reason (format "malformed backend response: %s"
                            (truncate-string-to-width line 120))))
        (display-warning 'ratex (format "RaTeX %s" reason) :error)
        (ratex--fail-pending-requests reason)))))

(defun ratex--process-sentinel (proc event)
  "Handle backend PROC EVENT."
  (unless (process-live-p proc)
    (ratex--fail-pending-requests (string-trim event))
    (setq ratex--process nil)))

(defun ratex--launch-backend ()
  "Launch the backend binary."
  (let ((binary (ratex--backend-binary-path))
        (default-directory (ratex-root)))
    (unless (file-exists-p binary)
      (error "RaTeX backend binary does not exist: %s" binary))
    (ratex--validate-backend-file binary)
    (setq ratex--read-buffer "")
    (setq ratex--process
          (make-process
           :name "ratex-backend"
           :buffer ratex--process-buffer
           :command (list binary)
           :coding 'utf-8-unix
           :connection-type 'pipe
           :noquery t
           :filter #'ratex--process-filter
           :sentinel #'ratex--process-sentinel))
    (ratex--check-backend-version)))

(defun ratex-backend-version-matches-p (reported)
  "Return non-nil when REPORTED matches `ratex-backend-version'."
  (and (stringp reported)
       (string= (string-trim reported) ratex-backend-version)))

(defun ratex--check-backend-version ()
  "Ping the running backend and act when its version is not the expected one."
  (ratex-ping
   (lambda (response)
     (when (eq (alist-get 'ok response) t)
       (let ((reported (alist-get 'version response)))
         (setq ratex--backend-reported-version reported)
         (when (not (ratex-backend-version-matches-p reported))
           (ratex--handle-version-mismatch reported)))))))

(defun ratex--handle-version-mismatch (reported)
  "Act when the backend REPORTED a version other than `ratex-backend-version'.

With `ratex-auto-download-backend' the pinned release replaces the running
binary; otherwise the mismatch is reported visibly.  At most one automatic
re-download happens per session, so a release that still does not match cannot
loop."
  (if (not ratex-auto-download-backend)
      (ratex--warn
       (format "RaTeX backend version %s does not match required %s; run M-x ratex-download-backend to install %s"
               (or reported "unknown") ratex-backend-version ratex-backend-version))
    (if ratex--version-redownload-done
        (ratex--warn
         (format "RaTeX backend version %s still does not match required %s after re-download"
                 (or reported "unknown") ratex-backend-version))
      (setq ratex--version-redownload-done t)
      (message "RaTeX backend %s does not match required %s; downloading %s..."
               (or reported "unknown") ratex-backend-version ratex-backend-version)
      (ratex-stop-backend)
      (ratex--download-backend-async))))

(defun ratex--backend-ready-p ()
  "Return non-nil if the backend binary exists and looks executable."
  (let ((binary (ratex--backend-binary-path)))
    (and (file-exists-p binary)
         (ratex--backend-file-valid-p binary))))

(defun ratex--delete-backend-binary ()
  "Delete the current backend binary when it exists."
  (let ((binary (ratex--backend-binary-path)))
    (when (file-exists-p binary)
      (delete-file binary))))

(defun ratex--warn (message-text)
  "Show MESSAGE-TEXT once per startup failure burst."
  (unless ratex--startup-warned
    (setq ratex--startup-warned t)
    (display-warning 'ratex message-text :warning)))

(defun ratex-diagnose-backend ()
  "Show the current backend resolution state."
  (interactive)
  (let* ((root (condition-case err
                   (ratex-root)
                 (error (format "ERROR: %s" (error-message-string err)))))
         (binary (condition-case err
                     (ratex--backend-binary-path)
                   (error (format "ERROR: %s" (error-message-string err)))))
         (download-url (condition-case err
                           (ratex--backend-download-url)
                         (error (format "ERROR: %s" (error-message-string err)))))
         (valid (condition-case err
                    (ratex--backend-file-valid-p binary)
                  (error (format "ERROR: %s" (error-message-string err)))))
         (message-text
          (format
           (concat "ratex root: %s\n"
                   "backend binary: %s\n"
                   "binary exists: %s\n"
                   "binary valid: %s\n"
                   "expected version: %s\n"
                   "reported version: %s\n"
                   "auto download: %s\n"
                   "release repo: %s\n"
                   "download url: %s")
           root
           binary
           (and (stringp binary) (file-exists-p binary))
           valid
           ratex-backend-version
           (or ratex--backend-reported-version "unknown")
           ratex-auto-download-backend
           ratex-backend-release-repo
           download-url)))
    (if (called-interactively-p 'interactive)
        (message "%s" message-text)
      message-text)))

(defun ratex--backend-binary-path ()
  "Return the absolute path of the backend binary."
  (let ((binary ratex-backend-binary))
    (if (file-name-absolute-p binary)
        binary
      (expand-file-name binary (ratex-root)))))

(defun ratex--write-url-response-body (path)
  "Write the current `url-retrieve' response body to PATH as raw bytes."
  (let ((body-start (point))
        (coding-system-for-write 'no-conversion))
    (write-region body-start (point-max) path nil 'silent)))

(defun ratex--backend-download-url ()
  "Return the pinned-version GitHub Release URL for the platform backend."
  (format "https://github.com/%s/releases/download/v%s/%s"
          ratex-backend-release-repo
          ratex-backend-version
          (ratex--backend-asset-name)))

(defun ratex--backend-asset-name ()
  "Return the release asset name for the current platform."
  (cond
   ((eq system-type 'gnu/linux) "ratex-editor-backend-linux")
   ((eq system-type 'darwin) "ratex-editor-backend-macos")
   ((eq system-type 'windows-nt) "ratex-editor-backend-windows.exe")
   (t
    (error "Unsupported system type for RaTeX backend: %S" system-type))))

(defun ratex--backend-file-valid-p (path)
  "Return non-nil when PATH looks like a valid executable for this platform."
  (and (stringp path)
       (file-exists-p path)
       (not (file-directory-p path))
       (> (file-attribute-size (file-attributes path)) 2)
       (let ((coding-system-for-read 'no-conversion))
         (with-temp-buffer
           (set-buffer-multibyte nil)
           (insert-file-contents-literally path nil 0 4)
           (cond
            ((eq system-type 'windows-nt)
             (string-prefix-p "MZ" (buffer-string)))
            ((eq system-type 'gnu/linux)
             (equal (buffer-string) "\177ELF"))
            ((eq system-type 'darwin)
             (member (buffer-string)
                     '("\317\372\355\376"
                       "\316\372\355\376"
                       "\376\355\372\317"
                       "\376\355\372\316"
                       "\312\376\272\276")))
            (t (error "Unsupported system type for RaTeX backend: %S"
                      system-type)))))))

(defun ratex--validate-backend-file (path &optional source-url)
  "Signal an error when PATH is not a valid backend executable.

When SOURCE-URL is non-nil, include it in the error message."
  (unless (ratex--backend-file-valid-p path)
    (let ((details (condition-case nil
                       (let ((coding-system-for-read 'utf-8-unix))
                         (with-temp-buffer
                           (insert-file-contents path nil 0 120)
                           (string-trim (buffer-string))))
                     (error nil))))
      (error
       (concat
        "Downloaded backend is not a valid "
        (pcase system-type
          ('windows-nt "Windows executable")
          ('gnu/linux "ELF executable")
          ('darwin "macOS executable")
          (_ "executable"))
        (when source-url
          (format " from %s" source-url))
        (when (and details (not (string-empty-p details)))
          (format "; file starts with: %S" details)))))))

(defun ratex--discover-root ()
  "Discover the ratex.el root directory."
  (let ((candidates
         (delq nil
               (mapcar
                #'ratex--candidate-root
                (list load-file-name
                      (locate-library "ratex-core.el")
                      (locate-library "ratex.el")
                      (buffer-file-name))))))
    (seq-find #'ratex--valid-root-p candidates)))

(defun ratex--candidate-root (path)
  "Return a possible ratex root for PATH."
  (when path
    (let* ((full (expand-file-name path))
           (dir (file-name-directory full)))
      (cond
       ((not dir) nil)
       ((ratex--valid-root-p (ratex--straight-repo-root dir))
        (ratex--straight-repo-root dir))
       ((string-match-p "/lisp/?\\'" dir)
        (file-name-directory (directory-file-name dir)))
       ((file-directory-p full)
        full)
       (t
        (or (locate-dominating-file dir "lisp/ratex.el")
            (locate-dominating-file dir "backend/Cargo.toml")))))))

(defun ratex--straight-repo-root (path)
  "Return a straight.el repo root mapped from PATH, or nil."
  (when (string-match "\\(.*/straight\\)/build/\\([^/]+\\)/" path)
    (let* ((base (match-string 1 path))
           (pkg (match-string 2 path))
           (repos (expand-file-name "repos" base))
           (candidate-a (expand-file-name pkg repos))
           (candidate-b (expand-file-name (concat pkg ".el") repos)))
      (cond
       ((ratex--valid-root-p candidate-a) candidate-a)
       ((ratex--valid-root-p candidate-b) candidate-b)
       (t nil)))))

(defun ratex--valid-root-p (path)
  "Return non-nil when PATH looks like a valid ratex.el root."
  (and path
       (file-exists-p (expand-file-name "lisp/ratex.el" path))
       (file-directory-p (expand-file-name "lisp" path))))

(provide 'ratex-core)

;;; ratex-core.el ends here
