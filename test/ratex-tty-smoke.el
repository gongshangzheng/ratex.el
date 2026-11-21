;;; ratex-tty-smoke.el --- Interactive fixture for the PTY smoke test -*- lexical-binding: t; -*-

(require 'ratex)
(require 'org)

(setq ratex-tty-preview t
      ratex-tty-inline-style 'baseline
      ratex-auto-download-backend nil
      ratex-backend-root default-directory
      ratex-font-size 15.0
      ratex-render-color "white")

(defvar ratex-tty-smoke--label 0)

(defun ratex-tty-smoke--wait (ready)
  (let ((deadline (+ (float-time) 3)))
    (while (and (not (funcall ready)) (< (float-time) deadline))
      (redisplay t)
      (sit-for 0.01))
    (unless (funcall ready)
      (error "TTY smoke test timed out at phase %d" ratex-tty-smoke--label))))

(defun ratex-tty-smoke--ready (count)
  (if-let* ((view (gethash (selected-window) ratex-tty--views)))
      (and (not (ratex-tty--view-baseline-dirty view))
           (= count (cl-count-if #'ratex-tty--preview-overlay
                                 (hash-table-values (ratex-tty--view-previews view)))))
    (zerop count)))

(defun ratex-tty-smoke--snapshot (label count)
  (setq ratex-tty-smoke--label label)
  (ratex-tty-smoke--wait (lambda () (ratex-tty-smoke--ready count)))
  ;; A resize can leave an update queued for the next redisplay.
  (redisplay t)
  (sit-for 0.03)
  (ratex-tty-smoke--wait (lambda () (ratex-tty-smoke--ready count)))
  (send-string-to-terminal (format "RATEX-SCREEN:%d:" label))
  (redraw-display)
  (redisplay t)
  (sit-for 0.03)
  (send-string-to-terminal (format "RATEX-END:%d:" label)))

(defun ratex-tty-smoke--resize (width)
  (send-string-to-terminal (format "RATEX-RESIZE:%d:" width))
  (ratex-tty-smoke--wait (lambda () (= (frame-width) width)))
  (ratex-tty--schedule (selected-window) t))

(switch-to-buffer (get-buffer-create "*RaTeX TTY smoke*"))
(org-mode)
(org-indent-mode 1)
(setq truncate-lines nil)
(insert "* Smoke test\n\n")
(let ((pad (make-string 45 ?连)))
  (insert "前一矩阵 \\(\\begin{pmatrix}1&2\\\\3&4\\end{pmatrix}\\) 后一甲。" pad
          " 前二矩阵 \\(\\begin{pmatrix}5&6\\\\7&8\\end{pmatrix}\\) 后二乙。" pad
          " 前三矩阵 \\(\\begin{pmatrix}9&0\\\\1&2\\end{pmatrix}\\) 后三丙。\n\n"))
(goto-char (point-min))
(ratex-mode 1)
(ratex-tty-smoke--snapshot 1 3)
(ratex-tty-smoke--resize 38)
(ratex-tty-smoke--snapshot 2 3)
(ratex-tty-smoke--resize 80)
(ratex-tty-smoke--snapshot 3 3)
(let ((fragment (cadr (ratex-fragments-in-buffer))))
  (goto-char (+ 4 (plist-get fragment :begin))))
(ratex-handle-post-command)
(ratex-tty-smoke--snapshot 4 2)
(goto-char (point-min))
(ratex-handle-post-command)
(ratex-tty-smoke--snapshot 5 3)
(switch-to-buffer "*scratch*")
(ratex-tty-smoke--snapshot 6 0)

(switch-to-buffer (get-buffer-create "*RaTeX TTY sum*"))
(org-mode)
(org-indent-mode 1)
(setq truncate-lines t)
(insert "* Sum with preceding inline math\n\n"
        "这样，\\(A\\operatorname{adj}(A)\\) 的第 \\((i,j)\\) 项就是 \\(\\sum_k a_{ik}C_{jk}\\)。若 "
        (make-string 100 ?连) "\n")
(goto-char (point-min))
(ratex-mode 1)
(ratex-tty-smoke--snapshot 7 3)
(kill-emacs)
