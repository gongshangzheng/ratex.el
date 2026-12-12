# Internals

Implementation notes for `ratex.el`. Everything here is about *how* it works;
for what the package does and how to use it, see the [README](../README.md).

## Repository layout

- `vendor/ratex-core`: upstream RaTeX git submodule (parser, layout, SVG output)
- `backend/`: the Rust process Emacs talks to (`backend/src/main.rs`)
- `lisp/`: the Emacs package
  - `ratex-core.el`: backend process management, download, diagnostics
  - `ratex-math-detect.el`: fragment detection
  - `ratex-overlays.el`: overlays and display styles
  - `ratex-render.el`: shared rendering client and GUI preview scheduler
  - `ratex-tty.el`: opt-in Ghostty display and per-window placement tracking
  - `ratex.el`: minor mode and hooks
- `bin/`: helper scripts
- `test/`: ERT tests (`emacs -Q --batch -L lisp -l test/ratex-tests.el -l test/ratex-tty-tests.el -f ert-run-tests-batch-and-exit`) and a Neomacs pseudoterminal smoke test (`python3 test/ratex-tty-smoke.py`, requiring Neomacs, `rsvg-convert`, and the local release backend)
- `docs/`: this file and the development plan

## Backend binary

The backend is a single Rust binary that speaks JSONL over stdin/stdout: one
request per line, one response per line, multiplexed by `id`. `ratex.el` keeps
one long-lived process.

Two request kinds render formulas: `render` answers a single formula and
`render_batch` takes an `items` array and answers an `results` array whose
entries repeat the id they were sent with, so a failing formula only fails its
own entry. The visible-region drain sends one `render_batch` per idle turn.

Rendering runs on `min(4, available_parallelism()/2)` worker threads. Jobs are
queued per worker by the reader thread, which keeps `ping` immediate, and every
response line is written under one stdout lock. The parsed-response cache stays
behind a single mutex: the critical section is a map lookup plus a response
clone, while rendering is orders of magnitude longer, and per-worker caches
would store the same formulas once per worker. A worker panic aborts the
process (`panic = "abort"`), which fails every pending front-end request instead
of leaving a batch answer incomplete.

Setting `RATEX_TIMING` in the environment makes the backend emit
`{"timing":true,...}` lines with render and total microseconds per request and
per batch, and makes the front end report batch dispatch-to-response time.
Without it nothing extra is emitted.

Binary resolution order (`lisp/ratex-core.el`):

1. `ratex-backend-binary` — absolute path, or relative to `ratex-backend-root`
2. `ratex-backend-root`, when set
3. auto-discovery from `load-file-name` / `locate-library`, including straight.el
   build directories (`straight/build/<pkg>` → `straight/repos/<pkg>`)

If no usable binary is found, the matching asset of the latest GitHub Release is
downloaded to `backend/target/release/ratex-editor-backend`
(`ratex-backend-release-repo`, `ratex-auto-download-backend`). Downloaded files
are validated by magic bytes before they are made executable; a failed download
or launch fails all pending requests instead of leaving them hanging.

Building from source instead of downloading:

```bash
git clone --recurse-submodules https://github.com/gongshangzheng/ratex.el.git
cd ratex.el
cargo build --release --manifest-path backend/Cargo.toml
```

`M-x ratex-build-backend` runs the same command
(`ratex-backend-build-command`).

## GUI rendering schedule

GUI rendering is driven by window visibility, not by a whole-buffer sweep:

- `post-command-hook` compares `point`, `window-start` and
  `buffer-chars-modified-tick`. A moved window start schedules the job at once;
  a changed tick with an unchanged start (typing) schedules it after
  `ratex-visible-render-delay` (0.2 s); a moved point alone schedules nothing.
- `window-scroll-functions` schedules the same job for programmatic scrolling
  (timers, `follow-mode`, restoring a saved window start). It cannot compute the
  visible range there — `window-end` is not valid inside that hook.
- The job (`ratex--render-visible`) is idempotent: it returns immediately when
  the visible range and the buffer tick are unchanged. It renders at most
  `ratex-visible-render-chunk` formulas per idle turn and continues in later
  idle turns.
- Formulas are considered already rendered when an overlay carries the current
  text scale and the current render cache key (font size, padding, colour, font
  directory). Buffer positions are not part of that identity: an edit earlier in
  the line moves every later formula without changing it, so the existing
  overlay is moved to the new range and re-keyed instead of being requested and
  replaced. Pruning compares the overlay's current bounds with the text it was
  rendered from for the same reason.
- `M-x ratex-render-buffer` runs the same pipeline over the whole buffer in
  chunks; it is cancelled by any edit or by `ratex-cancel-render-buffer`.

Backend requests are deduplicated per render cache key: identical formulas share
one request and all waiters are displayed when the response arrives. Cache
entries are bounded by `ratex-render-cache-size` (LRU; default 256) together with
their native GUI images.

## Terminal previews

Each eligible TTY window keeps its own visible preview set. Moving point with
an unchanged viewport updates only the formula being entered or left. The
scheduler requests SVG through the shared client and shares identical raster
jobs across windows. It runs at most four `rsvg-convert` processes and keeps
an LRU cache of up to 256 PNGs (8 MiB), so revisiting a formula does not need
another process. The scheduler checks whether a window still wants the formula
before placing an asynchronous result.
By default, the rasterizer uses a multiline display string if an inline
formula would be too small in one row. The compact style always uses one
row without inserting line breaks; only the terminal's normal wrapping
applies. The experimental baseline style walks screen rows through the
last tall formula on each visible source line. It keeps formulas indivisible
and uses window-local overlays at row boundaries to reserve rows above and
below. The text itself remains in the buffer.
Window-scoped overlays supply composed Kitty placeholder cells, so images
move with redisplay instead of using fixed screen coordinates.
When a preview leaves the viewport, is edited, or loses its window, RaTeX
removes that overlay and deletes only its own image ID. The display path
never modifies the buffer text or tries to enable native images in a TTY.

## Fragment detection

Sources of truth are `\(...\)` and `\[...\]`. For the fragment at point the
search walks back to the nearest opening delimiter and pairs it with the first
following closing delimiter; if that pair ends before point (or the opening has
no closing delimiter), no earlier opening can contain point, so the lookup stops.
This keeps the cost independent of how many formulas precede point. Detection
skips escaped delimiters and code contexts (Org `src`/`example`/`verbatim`,
Markdown fenced blocks).

## Rendering input vs. document text

`ratex-render-strip-patterns` (default: `\label`) is applied when building the
request payload *and* the render cache key, so a formula keeps rendering the same
way when only a label changes. The fragment content, the buffer text and any
exported LaTeX are never modified. A fragment that becomes empty after stripping
is not sent to the backend at all.

## Other internal knobs

- `ratex-visible-render-chunk`: formulas rendered per idle turn (default 12)
- `ratex-visible-render-delay`: idle debounce for typing (default 0.2 s)
- `ratex-render-cache-size`: LRU size for rendered responses and images (default 256)
- `ratex-posframe-poshandler`: placement function for the posframe preview
- `ratex-theme-change-refresh-scope`: `all` / `current` / `nil`
