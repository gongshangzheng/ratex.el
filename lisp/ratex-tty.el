;;; ratex-tty.el --- Ghostty display for RaTeX -*- lexical-binding: t; -*-

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ratex-render)

(defvar ratex-mode)

(defcustom ratex-tty-preview nil
  "Whether to preview LaTeX formulas in Ghostty.
Requires a true-colour, UTF-8 terminal and `rsvg-convert'."
  :type 'boolean
  :group 'ratex)

(defcustom ratex-tty-cell-size '(10 . 20)
  "Approximate Ghostty cell (WIDTH . HEIGHT) in pixels for image layout.
Adjust this if the terminal uses a substantially different font size or
cell aspect ratio.  Emacs reports character counts, not TTY pixel sizes."
  :type '(cons (integer :tag "Width") (integer :tag "Height"))
  :group 'ratex)

(defcustom ratex-tty-inline-style 'readable
  "How to display tall or wide inline formulas in a terminal.
`baseline' aligns tall formulas with surrounding prose on their screen
row.  When a row cannot be aligned safely, it uses `readable' layout.  `readable'
puts large formulas on their own visual rows at their original position.
`compact' fits inline formulas into one row, even when very small.
These settings do not change standalone display formulas or GUI previews."
  :type '(choice (const :tag "Baseline-align tall inline formulas" baseline)
                 (const :tag "Readable, allow multiple rows" readable)
                 (const :tag "Compact, always one row" compact))
  :group 'ratex)

(cl-defstruct (ratex-tty--preview (:constructor ratex-tty--make-preview))
  fragment signature raster-job overlay image-id columns style baseline-row grid flow-display)

(cl-defstruct (ratex-tty--view (:constructor ratex-tty--make-view))
  buffer terminal signature active-fragment previews converter baseline-lines baseline-dirty)

(cl-defstruct (ratex-tty--raster-job (:constructor ratex-tty--make-raster-job))
  key svg converter layout waiters process)

(defconst ratex-tty--raster-cache-limit (* 8 1024 1024))
(defconst ratex-tty--raster-concurrency 4)
(defvar ratex-tty--raster-cache (make-hash-table :test #'equal))
(defvar ratex-tty--raster-cache-order nil)
(defvar ratex-tty--raster-cache-bytes 0)
(defvar ratex-tty--raster-jobs (make-hash-table :test #'equal))
(defvar ratex-tty--raster-queue nil)
(defvar ratex-tty--raster-running 0)

(defvar ratex-tty--views (make-hash-table :test #'eq))
(defvar ratex-tty--pending (make-hash-table :test #'eq))
(defvar ratex-tty--timer nil)
(defvar ratex-tty--image-id (random #xffffff))
(defvar ratex-tty--hooks-installed nil)

;; The first 64 entries of Kitty's rowcolumn-diacritics.txt.  They are
;; protocol data, not arbitrary combining marks; the order matters.
(defconst ratex-tty--diacritics
  [#x305 #x30d #x30e #x310 #x312 #x33d #x33e #x33f #x346 #x34a #x34b #x34c
   #x350 #x351 #x352 #x357 #x35b #x363 #x364 #x365 #x366 #x367 #x368 #x369
   #x36a #x36b #x36c #x36d #x36e #x36f #x483 #x484 #x485 #x486 #x487 #x592
   #x593 #x594 #x595 #x597 #x598 #x599 #x59c #x59d #x59e #x59f #x5a0 #x5a1
   #x5a8 #x5a9 #x5ab #x5ac #x5af #x5c4 #x610 #x611 #x612 #x613 #x614 #x615
   #x616 #x617 #x618 #x619])

(defun ratex-tty--terminal-p (frame)
  "Whether FRAME has an eligible Ghostty terminal."
  (and (not noninteractive)
       (not (display-graphic-p frame))
       (eq t (frame-visible-p frame))
       (let ((term (or (tty-type frame) "")))
         (and (not (string-match-p "\\`\\(?:screen\\|tmux\\)" term))
              (not (getenv "TMUX"))
              (not (getenv "STY"))
              (or (string-match-p "ghostty" term)
                  ;; TERM_PROGRAM describes the initial tty, not a daemon client.
                  (and (not (daemonp))
                       (string-prefix-p "xterm" term)
                       (equal (getenv "TERM_PROGRAM") "ghostty")))))
       (>= (display-color-cells frame) #x1000000)
       (eq (coding-system-base (terminal-coding-system frame)) 'utf-8)))

(defun ratex-tty--eligible-p (window)
  "Whether WINDOW may show Kitty placeholders for its current buffer."
  (and (window-live-p window)
       (not (window-minibuffer-p window))
       (with-current-buffer (window-buffer window)
         (and (bound-and-true-p ratex-mode) ratex-tty-preview
              (ratex-tty--terminal-p (window-frame window))
              (not (cl-some (lambda (other) (display-graphic-p (window-frame other)))
                            (get-buffer-window-list (current-buffer) 'never t)))))))

(defun ratex-tty--block-p (fragment)
  "Whether FRAGMENT is display math with no other text on its boundary lines."
  (and (equal (plist-get fragment :open) "\\[")
       (save-excursion
         (goto-char (plist-get fragment :begin))
         (skip-chars-backward " \t" (line-beginning-position))
         (bolp))
       (save-excursion
         (goto-char (plist-get fragment :end))
         (skip-chars-forward " \t" (line-end-position))
         (eolp))))

(defun ratex-tty--placement-text (id columns rows &optional indent)
  "Return terminal grid text for ID, aligning extra rows under INDENT."
  (let ((face `(:foreground ,(format "#%06x" id) :weight normal :inverse-video nil)))
    (propertize
     (mapconcat
      (lambda (row)
        (mapconcat
         (lambda (column)
           ;; GNU Emacs otherwise emits these marks with intervening spaces.
           (compose-string (string #x10eeee (aref ratex-tty--diacritics row)
                                   (aref ratex-tty--diacritics column))))
         (number-sequence 0 (1- columns)) ""))
      (number-sequence 0 (1- rows)) (concat "\n" (make-string (or indent 0) ?\s)))
     'face face)))

(defun ratex-tty--upload (terminal id png columns rows)
  "Transmit binary PNG as virtual placement ID on TERMINAL."
  (let* ((encoded (base64-encode-string png t))
         (length (length encoded)))
    (cl-loop for offset from 0 below length by 4096
             for end = (min length (+ offset 4096))
             for more = (if (< end length) 1 0)
             do (send-string-to-terminal
                 (concat "\e_G"
                         (if (zerop offset)
                             (format "a=T,f=100,q=2,U=1,i=%d,p=1,c=%d,r=%d,m=%d"
                                     id columns rows more)
                           (format "m=%d,q=2" more))
                         ";" (substring encoded offset end) "\e\\")
                 terminal))))

(defun ratex-tty--drop (view key)
  "Delete only the preview owned by VIEW at KEY."
  (let* ((table (ratex-tty--view-previews view))
         (preview (gethash key table)))
    (remhash key table)
    (when preview
      (when (and (ratex-tty--preview-overlay preview)
                 (or (eq ratex-tty-inline-style 'baseline)
                     (ratex-tty--view-baseline-lines view)))
        (setf (ratex-tty--view-baseline-dirty view) t))
      (let ((overlay (ratex-tty--preview-overlay preview))
            (id (ratex-tty--preview-image-id preview))
            (terminal (ratex-tty--view-terminal view)))
        (when overlay
          (overlay-put overlay 'ratex-tty-fragment nil)
          (delete-overlay overlay))
        (ratex-tty--unwait-raster preview)
        (when (and id (terminal-live-p terminal))
          (send-string-to-terminal (format "\e_Ga=d,d=I,i=%d,q=2\e\\" id)
                                   terminal))))))

(defun ratex-tty--forget (window)
  "Release WINDOW's preview data and terminal images."
  (when-let* ((view (gethash window ratex-tty--views)))
    (remhash window ratex-tty--views)
    (ratex-tty--clear-baselines view)
    (maphash (lambda (key _) (ratex-tty--drop view key))
             (ratex-tty--view-previews view))))

(defun ratex-tty--forget-buffer ()
  "Release all previews belonging to the current buffer."
  (maphash (lambda (window view)
             (when (eq (ratex-tty--view-buffer view) (current-buffer))
               (ratex-tty--forget window)))
           ratex-tty--views))

(defun ratex-tty--viewport (window)
  "Return WINDOW's viewport in the current buffer."
  (cons (max (point-min) (window-start window))
        (min (point-max) (or (window-end window t) (point-max)))))

(defun ratex-tty--kind (fragment)
  "Return the terminal layout kind of FRAGMENT, or nil if unsupported."
  (cond ((ratex-tty--block-p fragment) 'block)
        ((and (equal (plist-get fragment :open) "\\(")
              (not (string-match-p "\n" (plist-get fragment :content))))
         'inline)))

(defun ratex-tty--target-p (fragment window viewport &optional placed)
  "Whether FRAGMENT can replace text in WINDOW inside VIEWPORT.
If already PLACED, allow its last image rows to be clipped by the viewport."
  (let ((begin (plist-get fragment :begin))
        (end (plist-get fragment :end)))
    (and (<= (car viewport) begin)
         (ratex--fragment-valid-p fragment)
         (if placed (pos-visible-in-window-p begin window t) (<= end (cdr viewport)))
         (not (ratex--fragment-contains-p fragment (window-point window)))
         (not (invisible-p begin))
         (not (invisible-p (1- end)))
         (ratex-tty--kind fragment)
         (not (string-empty-p (ratex--render-latex fragment))))))

(defun ratex-tty--layout (response signature)
  "Return (COLS ROWS WIDTH HEIGHT PAGE-WIDTH PAGE-HEIGHT TOP STYLE) or nil.
By default, use multiple rows if one row would be unreadable.
The compact style always fits inline math into one row."
  (pcase-let* ((`((,_latex ,font-size ,padding . ,_) ,scale ,columns ,cw ,ch ,_indent ,kind ,_window-width ,block-columns) signature)
               (width (* scale (+ (* font-size (alist-get 'width response)) (* 2 padding))))
               (height (* scale (+ (* font-size (alist-get 'height response)) (* 2 padding))))
               (inline-ratio (min 1.0 (/ (* columns cw) (max 1.0 width))
                                  (/ ch (max 1.0 height))))
               (compact (eq (nth 10 signature) 'compact))
               (style (cond ((eq kind 'block) 'block)
                            ((or compact (>= inline-ratio 0.55)) 'inline)
                            (t 'flow)))
               (available (cond ((eq style 'flow) block-columns)
                                ;; Let the terminal wrap a compact image at the
                                ;; right edge rather than adding a forced break.
                                ((and compact (eq style 'inline)) (max 1 columns))
                                (t columns)))
               (max-rows (if (eq style 'inline) 1 (length ratex-tty--diacritics))))
    (when (> available 0)
      (let* ((ratio (min 1.0 (/ (* available cw) (max 1.0 width))
                         (/ (* max-rows ch) (max 1.0 height))))
             (w (min (* available cw) (max 1 (ceiling (* width ratio)))))
             (h (min (* max-rows ch) (max 1 (ceiling (* height ratio)))))
             (cols (ceiling w cw))
             (rows (ceiling h ch))
             (page-h (* rows ch)))
        (list cols rows w h (* cols cw) page-h (/ (- page-h h) 2) style)))))

(defun ratex-tty--columns (fragment window)
  "Return columns available for FRAGMENT without wrapping in WINDOW.
Baseline layout measures the whole row later, after all formula sources have
been replaced.  Do not size those previews from transient screen positions."
  (save-excursion
    (goto-char (plist-get fragment :begin))
    (let* ((prefix (or (get-char-property (point) 'line-prefix window) line-prefix))
           (prefix-width (if (stringp prefix) (string-width prefix) 0))
           (text-width (1- (window-max-chars-per-line window)))
           (column (+ (current-column) prefix-width))
           ;; On wrapped lines the absolute buffer column can exceed the window.
           (inline (eq (ratex-tty--kind fragment) 'inline))
           (baseline (and inline (eq ratex-tty-inline-style 'baseline)))
           (position (and inline (not baseline) (pos-visible-in-window-p (point) window t)))
           (screen-column (and (consp position) (car position)))
           (available (if baseline text-width
                        (- text-width (if (integerp screen-column) screen-column column)))))
      (min (length ratex-tty--diacritics) available
           (if inline
               (string-width (buffer-substring-no-properties (point) (plist-get fragment :end)))
             available)))))

(defun ratex-tty--signature-for (fragment window)
  "Return FRAGMENT's render key and layout inputs for WINDOW."
  (save-excursion
    (goto-char (plist-get fragment :begin))
    (list (ratex--cache-key fragment (window-frame window)) ratex--scale
          (ratex-tty--columns fragment window)
          (car ratex-tty-cell-size) (cdr ratex-tty-cell-size)
          (if (ratex-tty--block-p fragment) (current-column) (current-indentation))
          (ratex-tty--kind fragment) (window-body-width window)
          (min (length ratex-tty--diacritics)
               (- (window-max-chars-per-line window) 1 (current-indentation)
                  (let ((prefix (or (get-char-property (line-beginning-position) 'line-prefix window)
                                    line-prefix)))
                    (if (stringp prefix) (string-width prefix) 0))))
          (ratex-tty--flow-breaks fragment)
          ratex-tty-inline-style)))

(defun ratex-tty--current-p (window view key preview)
  "Whether PREVIEW still belongs to WINDOW and matches its source and layout."
  (and (eq view (gethash window ratex-tty--views))
       (eq preview (gethash key (ratex-tty--view-previews view)))
       (ratex-tty--eligible-p window)
       (eq (ratex-tty--view-buffer view) (window-buffer window))
       (with-current-buffer (window-buffer window)
         (let ((fragment (ratex-tty--preview-fragment preview)))
           (and (zerop (window-hscroll window))
                (ratex-tty--target-p fragment window (ratex-tty--viewport window))
                (ratex-tty--same-layout-p (ratex-tty--preview-signature preview)
                                          (ratex-tty--signature-for fragment window)))))))

(defun ratex-tty--same-layout-p (old new)
  "Whether a pending or placed preview remains valid between OLD and NEW.
Replacing earlier inline formulas changes their neighbours' screen columns.
Keep existing images stable when that is the only change."
  (if (and (eq (nth 6 old) 'inline) (eq (nth 6 new) 'inline))
      (and (equal (seq-take old 2) (seq-take new 2))
           (equal (nthcdr 3 old) (nthcdr 3 new)))
    (equal old new)))

(defun ratex-tty--flow-breaks (fragment)
  "Return whether there is prose before and after FRAGMENT on its line."
  (save-excursion
    (goto-char (plist-get fragment :begin))
    (skip-chars-backward " \t" (line-beginning-position))
    (let ((before (not (bolp))))
      (goto-char (plist-get fragment :end))
      (skip-chars-forward " \t" (line-end-position))
      (cons before (not (eolp))))))

(defun ratex-tty--flow-text (cells indent breaks)
  "Put CELLS on their own visual rows between surrounding prose."
  (let ((spaces (make-string indent ?\s)))
    (concat (when (car breaks) (concat "\n" spaces))
            cells
            (when (cdr breaks) (concat "\n" spaces)))))

(defun ratex-tty--place (window view preview png columns rows &optional style)
  "Replace PREVIEW's formula visually with PNG in WINDOW.
For STYLE `flow', break the surrounding prose around the image."
  (with-current-buffer (ratex-tty--view-buffer view)
    (let* ((fragment (ratex-tty--preview-fragment preview))
           (id (setq ratex-tty--image-id (1+ (mod ratex-tty--image-id #xffffff))))
           (overlay (make-overlay (plist-get fragment :begin) (plist-get fragment :end)))
           (signature (ratex-tty--preview-signature preview))
           (indent (nth 5 signature))
           (cells (ratex-tty--placement-text id columns rows indent)))
      (setf (ratex-tty--preview-image-id preview) id
            (ratex-tty--preview-overlay preview) overlay
            (ratex-tty--preview-columns preview) columns
            (ratex-tty--preview-style preview) style)
      (overlay-put overlay 'window window)
      (overlay-put overlay 'evaporate t)
      (overlay-put overlay 'ratex-tty-fragment fragment)
      (ratex-tty--upload (ratex-tty--view-terminal view) id png columns rows)
      ;; `after-string' drops Kitty's combining marks in Neomacs.  A
      ;; replacing `display' string keeps the row and column marks intact.
      (overlay-put overlay 'display
                   (if (eq style 'flow)
                       (setf (ratex-tty--preview-flow-display preview)
                             (ratex-tty--flow-text cells indent (nth 9 signature)))
                     (setf (ratex-tty--preview-flow-display preview) cells)))
      (when (ratex-tty--preview-baseline-row preview)
        (setf (ratex-tty--preview-grid preview)
              (split-string (ratex-tty--placement-text id columns rows) "\n")))
      (when (eq (nth 10 signature) 'baseline)
        (setf (ratex-tty--view-baseline-dirty view) t)
        (ratex-tty--schedule window)))))

(defun ratex-tty--baseline-row (response layout signature)
  "Map RESPONSE's SVG baseline to a terminal row in LAYOUT."
  (let* ((font-size (nth 1 (car signature)))
         (padding (nth 2 (car signature)))
         (height (alist-get 'height response))
         (baseline (or (alist-get 'baseline response) (/ height 2.0)))
         (y (+ (nth 6 layout)
               (* (nth 3 layout)
                  (/ (+ padding (* font-size baseline))
                     (max 1.0 (+ (* 2 padding) (* font-size height))))))))
    (max 0 (min (1- (nth 1 layout)) (floor (max 0 (- y 0.001)) (nth 4 signature))))))

(defun ratex-tty--clear-baselines (view)
  "Remove VIEW's auxiliary line overlays and restore its normal image layout."
  (when (ratex-tty--view-baseline-lines view)
    (mapc #'delete-overlay (ratex-tty--view-baseline-lines view))
    (setf (ratex-tty--view-baseline-lines view) nil)
    (maphash (lambda (_ preview)
               (when (ratex-tty--preview-flow-display preview)
                 (let ((overlay (ratex-tty--preview-overlay preview))
                       (display (ratex-tty--preview-flow-display preview)))
                   (unless (eq display (overlay-get overlay 'display))
                     (overlay-put overlay 'display display)))))
             (ratex-tty--view-previews view))))

(defun ratex-tty--plain-cell-width (position window)
  "Return the cell width at POSITION, or nil for ambiguous redisplay."
  (let ((char (char-after position))
        (display (get-char-property position 'display window)))
    (when (and char (>= char 32) (not (<= 127 char 159))
               (not (get-char-property position 'invisible window))
               (not (get-char-property position 'composition window)))
      (cond ((not display) (char-width char))
            ;; Org list markers can use a replacing display string. Count
            ;; it only when it replaces a single source character.
            ((and (stringp display) (not (string-match-p "[[:cntrl:]]" display))
                  (or (= position (point-min))
                      (not (eq display (get-char-property (1- position) 'display window))))
                  (not (eq display (get-char-property (1+ position) 'display window))))
             (string-width display))))))

(defun ratex-tty--baseline-plan (window start end previews)
  "Return (POSITIONS TOP BOTTOM STOP FIRST LAST REST) for a screen row.
FIRST and LAST describe anchors, REST is the remaining list of PREVIEWS.
STOP can be before the source newline.  Keep images atomic when wrapping."
  (let ((cursor start) (column 0) positions (top 0) (bottom 0)
        first last
        (prefix (or (get-char-property start 'line-prefix window) line-prefix))
        (available (1- (window-max-chars-per-line window))))
    (catch 'unsupported
      (unless (and (or (null prefix) (stringp prefix))
                   (save-excursion
                     (goto-char start)
                     (not (eq (current-bidi-paragraph-direction) 'right-to-left))))
        (throw 'unsupported nil))
      (when (stringp prefix) (cl-decf available (string-width prefix)))
      (while (< cursor end)
        (let* ((preview (car previews))
               (overlay (and preview (ratex-tty--preview-overlay preview)))
               (image (and overlay (= cursor (overlay-start overlay))))
               (next (if image (overlay-end overlay) (1+ cursor)))
               (width (if image
                          (and (or (ratex-tty--preview-grid preview)
                                   (eq (ratex-tty--preview-style preview) 'inline))
                               (<= next end) (ratex-tty--preview-columns preview))
                        (ratex-tty--plain-cell-width cursor window))))
          (unless width (throw 'unsupported nil))
          (when (> (+ column width) available)
            (if (> cursor start) (setq end cursor) (throw 'unsupported nil)))
          (when (< cursor end)
            (let ((anchor (if image preview cursor)))
              (unless first (setq first anchor))
              (setq last anchor))
            (when image
              (let ((grid (ratex-tty--preview-grid preview))
                    (baseline (ratex-tty--preview-baseline-row preview)))
                (when grid
                  (push (cons column preview) positions)
                  (setq top (max top baseline)
                        bottom (max bottom (- (length grid) baseline 1)))))
              (pop previews))
            (cl-incf column width)
            (setq cursor next))))
      (when (and first last
                 ;; Splitting a composed cluster at an overlay boundary is
                 ;; unsafe; let the regular readable display handle it.
                 (or (not (integerp first)) (> (char-width (char-after first)) 0))
                 (or (not (integerp last)) (> (char-width (char-after last)) 0))
                 (or (= end (point-max)) (not (eq (char-after end) ?\n))
                     (and (not (get-char-property end 'display window))
                          (not (get-char-property end 'invisible window)))))
        (list (nreverse positions) top bottom end first last previews)))))

(defun ratex-tty--baseline-plans (window start end previews)
  "Plan screen rows from START through the last tall formula before END."
  (let (plans)
    (catch 'unsupported
      (while (and (< start end) (cl-some #'ratex-tty--preview-grid previews))
        (let ((plan (ratex-tty--baseline-plan window start end previews)))
          (unless plan (throw 'unsupported (nreverse plans)))
          (push plan plans)
          (setq start (nth 3 plan) previews (nth 6 plan))))
      (nreverse plans))))

(defun ratex-tty--baseline-slice (row positions)
  "Compose auxiliary ROW using column-aligned image slices from POSITIONS."
  (let ((column 0) pieces)
    (dolist (entry positions)
      (let* ((preview (cdr entry))
             (grid (ratex-tty--preview-grid preview))
             (index (+ row (ratex-tty--preview-baseline-row preview))))
        (when (<= 0 index (1- (length grid)))
          (push (make-string (- (car entry) column) ?\s) pieces)
          (push (nth index grid) pieces)
          (setq column (+ (car entry) (ratex-tty--preview-columns preview))))))
    (apply #'concat (nreverse pieces))))

(defun ratex-tty--baseline-decoration (view window start end display)
  "Replace the anchor character in START..END with transient DISPLAY."
  (let ((overlay (make-overlay start end nil t nil)))
    (overlay-put overlay 'window window)
    (overlay-put overlay 'evaporate t)
    (overlay-put overlay 'display display)
    (push overlay (ratex-tty--view-baseline-lines view))))

(defun ratex-tty--baseline-anchor (view window anchor prefix suffix)
  "Attach PREFIX and SUFFIX to a text or image ANCHOR without changing source."
  (if (integerp anchor)
      (let ((text (get-char-property anchor 'display window)))
        (ratex-tty--baseline-decoration
         view window anchor (1+ anchor)
         (concat prefix (propertize (if (stringp text) (copy-sequence text)
                                      (buffer-substring anchor (1+ anchor))) 'cursor t) suffix)))
    (let ((overlay (ratex-tty--preview-overlay anchor)))
      (overlay-put overlay 'display (concat prefix (overlay-get overlay 'display) suffix)))))

(defun ratex-tty--apply-baseline-plan (view window _start end plan)
  "Use PLAN's stacked slices around the real text of a screen row."
  (pcase-let ((`(,positions ,top ,bottom ,_ ,first ,last ,_) plan))
    (dolist (entry positions)
      (let ((preview (cdr entry)))
        (overlay-put (ratex-tty--preview-overlay preview) 'display
                     (nth (ratex-tty--preview-baseline-row preview)
                          (ratex-tty--preview-grid preview)))))
    (let* ((newline (eq (char-after end) ?\n))
           (above (when (> top 0)
                    (concat (mapconcat (lambda (row) (ratex-tty--baseline-slice row positions))
                                       (number-sequence (- top) -1) "\n") "\n")))
           (below (when (or (> bottom 0) (and (not newline) (< end (point-max))))
                    (concat "\n" (when (> bottom 0)
                                   (mapconcat (lambda (row) (ratex-tty--baseline-slice row positions))
                                              (number-sequence 1 bottom) "\n"))
                            (when (and (> bottom 0) (< end (point-max))) "\n")))))
      (cond
       ((and above below (not newline) (eq first last))
        (ratex-tty--baseline-anchor view window first above below))
       (t
        (when above (ratex-tty--baseline-anchor view window first above nil))
        (when below
          (if newline
              (ratex-tty--baseline-decoration view window end (1+ end) below)
            (ratex-tty--baseline-anchor view window last nil below))))))))

(defun ratex-tty--refresh-baselines (window view)
  "Align tall previews in VIEW without making normal cursor motion rescan text."
  (when (ratex-tty--view-baseline-dirty view)
    (setf (ratex-tty--view-baseline-dirty view) nil)
    (ratex-tty--clear-baselines view)
    (when (eq ratex-tty-inline-style 'baseline)
      (let ((groups (make-hash-table :test #'eql)))
        (save-excursion
          (maphash
           (lambda (_ preview)
             (when-let* ((overlay (ratex-tty--preview-overlay preview))
                         (start (overlay-start overlay)))
               (when (<= (window-start window) start)
                 (goto-char start)
                 (push preview (gethash (line-beginning-position) groups)))))
           (ratex-tty--view-previews view))
          (maphash
           (lambda (start previews)
             (when (cl-some #'ratex-tty--preview-grid previews)
               (goto-char start)
               (let* ((end (line-end-position))
                      (from (max start (window-start window)))
                      (sorted (sort previews (lambda (a b)
                                               (< (overlay-start (ratex-tty--preview-overlay a))
                                                  (overlay-start (ratex-tty--preview-overlay b)))))))
                 (dolist (plan (ratex-tty--baseline-plans window from end sorted))
                   (ratex-tty--apply-baseline-plan view window from (nth 3 plan) plan)))))
           groups))))))

(defun ratex-tty--raster-cache-get (key)
  "Return the cached PNG for KEY, updating recency."
  (when-let* ((png (gethash key ratex-tty--raster-cache)))
    (setq ratex-tty--raster-cache-order (cons key (delete key ratex-tty--raster-cache-order)))
    png))

(defun ratex-tty--raster-cache-put (key png)
  "Cache PNG for KEY, bounded by both bytes and entry count."
  (let ((size (length png)))
    (when (<= size ratex-tty--raster-cache-limit)
      (when-let* ((previous (gethash key ratex-tty--raster-cache)))
        (cl-decf ratex-tty--raster-cache-bytes (length previous))
        (setq ratex-tty--raster-cache-order (delete key ratex-tty--raster-cache-order)))
      (puthash key png ratex-tty--raster-cache)
      (cl-incf ratex-tty--raster-cache-bytes size)
      (push key ratex-tty--raster-cache-order)
      (while (or (> ratex-tty--raster-cache-bytes ratex-tty--raster-cache-limit)
                 (> (hash-table-count ratex-tty--raster-cache) 256))
        (let ((old (car (last ratex-tty--raster-cache-order))))
          (setq ratex-tty--raster-cache-order (butlast ratex-tty--raster-cache-order))
          (cl-decf ratex-tty--raster-cache-bytes (length (gethash old ratex-tty--raster-cache)))
          (remhash old ratex-tty--raster-cache))))))

(defun ratex-tty--rasterize (window view key preview response converter)
  "Reuse or asynchronously convert RESPONSE's SVG for PREVIEW."
  (when-let* ((layout (ratex-tty--layout response (ratex-tty--preview-signature preview))))
    (pcase-let* ((`(,columns ,rows . ,_) layout)
                 (style (nth 7 layout))
                 (svg (alist-get 'svg response))
                 ;; Placement style and source position do not affect PNG bytes.
                 (raster-key (list (secure-hash 'sha256 svg) (seq-take layout 7) converter))
                 (png (ratex-tty--raster-cache-get raster-key)))
      (when (and (eq style 'flow) (> rows 1)
                 (eq (nth 10 (ratex-tty--preview-signature preview)) 'baseline))
        (setf (ratex-tty--preview-baseline-row preview)
              (ratex-tty--baseline-row response layout (ratex-tty--preview-signature preview))))
      (if png
          (ratex-tty--place window view preview png columns rows style)
        (let ((job (or (gethash raster-key ratex-tty--raster-jobs)
                       (let ((job (ratex-tty--make-raster-job
                                   :key raster-key :svg svg :converter converter :layout layout)))
                         (puthash raster-key job ratex-tty--raster-jobs)
                         (setq ratex-tty--raster-queue (nconc ratex-tty--raster-queue (list job)))
                         job))))
          (setf (ratex-tty--preview-raster-job preview) job)
          (push (list window view key preview style) (ratex-tty--raster-job-waiters job))
          (ratex-tty--drain-rasters))))))

(defun ratex-tty--unwait-raster (preview)
  "Remove PREVIEW's interest in a queued or running raster job."
  (when-let* ((job (ratex-tty--preview-raster-job preview)))
    (setf (ratex-tty--preview-raster-job preview) nil
          (ratex-tty--raster-job-waiters job)
          (cl-delete preview (ratex-tty--raster-job-waiters job) :key (lambda (entry) (nth 3 entry))))
    (unless (or (ratex-tty--raster-job-waiters job) (ratex-tty--raster-job-process job))
      (remhash (ratex-tty--raster-job-key job) ratex-tty--raster-jobs)
      (setq ratex-tty--raster-queue (delq job ratex-tty--raster-queue)))))

(defun ratex-tty--drain-rasters ()
  "Start pending SVG conversions without exceeding the process limit."
  (while (and ratex-tty--raster-queue (< ratex-tty--raster-running ratex-tty--raster-concurrency))
    (let ((job (pop ratex-tty--raster-queue)))
      (cl-incf ratex-tty--raster-running)
      (ratex-tty--start-converter job))))

(defun ratex-tty--finish-raster (job png error-text)
  "Complete JOB, giving current waiters PNG or reporting ERROR-TEXT."
  (let ((key (ratex-tty--raster-job-key job)))
    (when (eq job (gethash key ratex-tty--raster-jobs))
      (remhash key ratex-tty--raster-jobs)
      (cl-decf ratex-tty--raster-running)
      (unwind-protect
          (progn
            (when png (ratex-tty--raster-cache-put key png))
            (dolist (entry (nreverse (ratex-tty--raster-job-waiters job)))
              (pcase-let ((`(,window ,view ,fragment-key ,preview ,style) entry))
                (setf (ratex-tty--preview-raster-job preview) nil)
                (when (ratex-tty--current-p window view fragment-key preview)
                  (if png
                      (let ((layout (ratex-tty--raster-job-layout job)))
                        (ratex-tty--place window view preview png (car layout) (cadr layout) style))
                    (with-current-buffer (ratex-tty--view-buffer view)
                      (ratex--notify-error error-text)))))))
        (setf (ratex-tty--raster-job-waiters job) nil)
        (ratex-tty--drain-rasters)))))

(defun ratex-tty--start-converter (job)
  "Run the asynchronous converter for JOB."
  (pcase-let* ((`(,_columns ,_rows ,w ,h ,page-w ,page-h ,top . ,_)
                (ratex-tty--raster-job-layout job))
               (output (generate-new-buffer " *ratex-tty-png*"))
               (stderr (generate-new-buffer " *ratex-tty-stderr*"))
               (default-directory temporary-file-directory)
               (process nil))
    (with-current-buffer output (set-buffer-multibyte nil))
    (condition-case err
        (progn
          (setq process
                (make-process
                 :name "ratex-tty-raster" :buffer output :stderr stderr
                 :connection-type 'pipe :coding '(binary . utf-8-unix) :noquery t
                 :command (list (ratex-tty--raster-job-converter job) "--format=png" "--keep-aspect-ratio"
                                (format "--width=%d" w) (format "--height=%d" h)
                                (format "--top=%d" top)
                                (format "--page-width=%d" page-w) (format "--page-height=%d" page-h))
                 :sentinel
                 (lambda (proc _event)
                   (when (memq (process-status proc) '(exit signal failed))
                     (unwind-protect
                         (if (zerop (process-exit-status proc))
                             (ratex-tty--finish-raster job (with-current-buffer output (buffer-string)) nil)
                           (ratex-tty--finish-raster
                            job nil (format "TTY SVG conversion failed (%s): %s"
                                            (process-exit-status proc)
                                            (with-current-buffer stderr (string-trim (buffer-string))))))
                       (kill-buffer output)
                       (kill-buffer stderr))))))
          (when-let* ((stderr-process (get-buffer-process stderr)))
            (set-process-query-on-exit-flag stderr-process nil))
          (setf (ratex-tty--raster-job-process job) process)
          (process-send-string process (ratex-tty--raster-job-svg job))
          (process-send-eof process))
      (error
       (when process
         (set-process-sentinel process #'ignore)
         (when (process-live-p process) (delete-process process)))
       (kill-buffer output)
       (kill-buffer stderr)
       (ratex-tty--finish-raster job nil (format "TTY SVG conversion failed: %s" (error-message-string err)))))))

(defun ratex-tty--request (fragment window view converter)
  "Queue FRAGMENT for WINDOW and reuse unchanged previews in VIEW."
  (let* ((key (ratex--fragment-key fragment))
         (signature (ratex-tty--signature-for fragment window))
         (table (ratex-tty--view-previews view))
         (previous (gethash key table)))
    (unless (and previous (ratex-tty--same-layout-p (ratex-tty--preview-signature previous) signature))
      (ratex-tty--drop view key)
      (when (or (> (nth 2 signature) 0)
                (and (eq (nth 6 signature) 'inline) (> (nth 8 signature) 0)))
        (let ((preview (ratex-tty--make-preview :fragment fragment :signature signature)))
          (puthash key preview table)
          (ratex--request-fragment-response
           fragment (window-frame window) (list 'tty window key)
           (lambda (response)
             (when (ratex-tty--current-p window view key preview)
               (if (ratex--response-ok-p response)
                   (ratex-tty--rasterize window view key preview response converter)
                 (ratex--notify-error
                  (format "render failed: %s" (alist-get 'error response))))))))))))

(defun ratex-tty--update (window force)
  "Reconcile WINDOW's preview placements with its viewport and point."
  (if (not (ratex-tty--eligible-p window))
      (ratex-tty--forget window)
    (with-current-buffer (window-buffer window)
      (let* ((view (gethash window ratex-tty--views))
             (converter (or (and view (not force)
                                 (eq (ratex-tty--view-buffer view) (current-buffer))
                                 (ratex-tty--view-converter view))
                            (let ((default-directory temporary-file-directory))
                              (executable-find "rsvg-convert")))))
        (when (and view (not (eq (ratex-tty--view-buffer view) (current-buffer))))
          (ratex-tty--forget window)
          (setq view nil))
        (cond
         ((not converter)
          (ratex-tty--forget window)
          (ratex--notify-error "TTY preview needs rsvg-convert"))
         ((not (and (natnump (car ratex-tty-cell-size)) (> (car ratex-tty-cell-size) 0)
                    (natnump (cdr ratex-tty-cell-size)) (> (cdr ratex-tty-cell-size) 0)))
          (ratex-tty--forget window)
          (ratex--notify-error "ratex-tty-cell-size must contain two positive integers"))
         ((not (zerop (window-hscroll window))) (ratex-tty--forget window))
         (t
          (unless view
            (setq view (ratex-tty--make-view :buffer (current-buffer)
                                            :terminal (frame-terminal (window-frame window))
                                            :previews (make-hash-table :test #'equal)))
            (puthash window view ratex-tty--views))
          (setf (ratex-tty--view-converter view) converter)
          (let* ((viewport (ratex-tty--viewport window))
                 (signature (list viewport (window-body-width window) (buffer-modified-tick)
                                  ratex--scale ratex-tty-cell-size ratex-tty-inline-style
                                  (ratex--cache-key nil (window-frame window))))
                 (position (window-point window))
                 (table (ratex-tty--view-previews view))
                 (old (ratex-tty--view-active-fragment view))
                 (active (or (and old (ratex--fragment-contains-p old position)
                                  (ratex--fragment-valid-p old) old)
                             (ratex-tty--active-at-point position window table))))
            (setf (ratex-tty--view-active-fragment view) active)
            (if (and (not force) (equal signature (ratex-tty--view-signature view)))
                ;; Only the formula being entered or left can change.
                (unless (equal old active)
                  (when active (ratex-tty--drop view (ratex--fragment-key active)))
                  (when (and old (ratex-tty--target-p old window viewport))
                    (ratex-tty--request old window view converter)))
              (setf (ratex-tty--view-signature view) signature)
              (when (or (ratex-tty--view-baseline-lines view)
                        (eq ratex-tty-inline-style 'baseline))
                (setf (ratex-tty--view-baseline-dirty view) t))
              (let ((targets (make-hash-table :test #'equal))
                    (fragments (ratex-fragments-in-buffer (car viewport) (cdr viewport))))
                (dolist (fragment fragments)
                  (if (ratex--fragment-contains-p fragment position)
                      (setf (ratex-tty--view-active-fragment view) fragment)
                    (when (ratex-tty--target-p fragment window viewport)
                      (puthash (ratex--fragment-key fragment) fragment targets))))
                (maphash
                 (lambda (key preview)
                   (let* ((overlay (ratex-tty--preview-overlay preview))
                          (fragment (ratex-tty--preview-fragment preview))
                          (matches (or (gethash key targets)
                                       (and (overlayp overlay) (overlay-buffer overlay)
                                            (ratex-tty--target-p fragment window viewport t)))))
                     (unless (and matches (or (not force) overlay)
                                  (ratex-tty--same-layout-p (ratex-tty--preview-signature preview)
                                                            (ratex-tty--signature-for fragment window)))
                       (ratex-tty--drop view key)))) table)
                (dolist (fragment fragments)
                  (let ((key (ratex--fragment-key fragment)))
                    (when (and (gethash key targets) (not (gethash key table)))
                      (ratex-tty--request fragment window view converter))))))
            (ratex-tty--refresh-baselines window view))))))))

(defun ratex-tty--active-at-point (position window table)
  "Return the displayed or pending formula at POSITION in WINDOW."
  (or (cl-loop for overlay in (overlays-at position)
               for fragment = (overlay-get overlay 'ratex-tty-fragment)
               when (and fragment (eq window (overlay-get overlay 'window))
                         (ratex--fragment-valid-p fragment))
               return fragment)
      (catch 'active
        (maphash (lambda (_ preview)
                   (let ((fragment (ratex-tty--preview-fragment preview)))
                     (when (and (not (ratex-tty--preview-overlay preview))
                                (ratex--fragment-contains-p fragment position)
                                (ratex--fragment-valid-p fragment))
                       (throw 'active fragment))))
                 table)
        nil)))

(defun ratex-tty--drain ()
  "Update queued windows outside redisplay."
  (setq ratex-tty--timer nil)
  (let ((pending ratex-tty--pending))
    (setq ratex-tty--pending (make-hash-table :test #'eq))
    (maphash #'ratex-tty--update pending)))

(defun ratex-tty--schedule (window &optional force)
  "Schedule a check for WINDOW after scrolling, editing or configuration changes."
  (when (or (gethash window ratex-tty--views) (ratex-tty--eligible-p window))
    (ratex-tty--install-hooks)
    (puthash window (or force (gethash window ratex-tty--pending)) ratex-tty--pending)
    (unless (timerp ratex-tty--timer)
      (setq ratex-tty--timer (run-at-time 0 nil #'ratex-tty--drain)))))

(defun ratex-tty--window-state-changed (frame)
  "Reconcile old placements and schedule newly displayed windows on FRAME."
  (maphash (lambda (window _) (ratex-tty--schedule window)) ratex-tty--views)
  ;; A GUI window being added or removed can change eligibility on another frame.
  (dolist (candidate (if (display-graphic-p frame) (frame-list) (list frame)))
    (unless (display-graphic-p candidate)
      (dolist (window (window-list candidate 'never))
        (ratex-tty--schedule window)))))

(defun ratex-tty--changed (&rest _args)
  "Schedule a preview check when the current buffer has been edited."
  (when ratex-tty-preview
    (dolist (window (get-buffer-window-list (current-buffer) 'never t))
      (ratex-tty--schedule window))))

(defun ratex-tty--resume (terminal)
  "Re-upload images when TERMINAL resumes after being suspended."
  (when-let* ((frame (tty-top-frame terminal)))
    (dolist (window (window-list frame 'never))
      (ratex-tty--forget window)
      (ratex-tty--schedule window))))

(defun ratex-tty--delete-frame (frame)
  "Release the placements owned by FRAME before it is deleted."
  (maphash (lambda (window _) (when (eq frame (window-frame window)) (ratex-tty--forget window)))
           ratex-tty--views))

(defun ratex-tty--clear-all (&rest _args)
  "Release all terminal placements before Emacs exits."
  (maphash (lambda (window _) (ratex-tty--forget window)) ratex-tty--views))

(defun ratex-tty--install-hooks ()
  "Install global display hooks once, when terminal previews are requested."
  (unless ratex-tty--hooks-installed
    (setq ratex-tty--hooks-installed t)
    (add-hook 'window-state-change-functions #'ratex-tty--window-state-changed)
    (add-hook 'delete-frame-functions #'ratex-tty--delete-frame)
    (add-hook 'resume-tty-functions #'ratex-tty--resume)
    (add-hook 'kill-emacs-hook #'ratex-tty--clear-all)))

(provide 'ratex-tty)

;;; ratex-tty.el ends here
