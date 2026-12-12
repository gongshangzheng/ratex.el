use std::collections::HashMap;
use std::io::{self, BufRead, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Instant;

use ratex_layout::{layout, to_display_list, LayoutOptions};
use ratex_parser::parser::parse;
use ratex_svg::{render_to_svg, SvgOptions};
use ratex_types::color::Color;
use serde::{Deserialize, Serialize};

#[derive(Debug, Deserialize)]
struct Request {
    id: u64,
    #[serde(rename = "type")]
    kind: Option<String>,
    latex: Option<String>,
    font_size: Option<f64>,
    padding: Option<f64>,
    color: Option<String>,
    embed_glyphs: Option<bool>,
    font_dir: Option<String>,
    items: Option<Vec<Request>>,
}

#[derive(Debug, Serialize, Clone)]
struct SuccessResponse {
    id: u64,
    ok: bool,
    svg: String,
    width: f64,
    height: f64,
    baseline: f64,
    cached: bool,
}

#[derive(Debug, Serialize)]
struct ErrorResponse {
    id: u64,
    ok: bool,
    error: String,
}

#[derive(Debug, Serialize)]
struct PingResponse {
    id: u64,
    ok: bool,
    version: &'static str,
    protocol: &'static str,
}

#[derive(Debug, Serialize)]
struct BatchResponse {
    id: u64,
    ok: bool,
    results: Vec<ItemResponse>,
}

#[derive(Debug, Serialize)]
#[serde(untagged)]
enum ItemResponse {
    Success(SuccessResponse),
    Error(ErrorResponse),
}

impl ItemResponse {
    fn id(&self) -> u64 {
        match self {
            ItemResponse::Success(response) => response.id,
            ItemResponse::Error(response) => response.id,
        }
    }
}

#[derive(Serialize)]
struct TimingRecord {
    timing: bool,
    id: u64,
    kind: &'static str,
    items: usize,
    render_us: u64,
    total_us: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct CacheKey {
    latex: String,
    font_size: u64,
    padding: u64,
    color: String,
    embed_glyphs: bool,
    font_dir: String,
}

struct Worker<W: Write> {
    out: Mutex<W>,
    cache: Mutex<HashMap<CacheKey, SuccessResponse>>,
    timing: bool,
}

type Shared<W> = Arc<Worker<W>>;
type Output = Shared<BufWriter<io::Stdout>>;

enum Job {
    Single(Request),
    BatchItem { item: Request, batch: Arc<Batch> },
}

struct Batch {
    id: u64,
    started: Instant,
    state: Mutex<BatchState>,
}

struct BatchState {
    remaining: usize,
    render_us: u64,
    results: Vec<ItemResponse>,
}

fn main() {
    let out: Output = Arc::new(Worker {
        out: Mutex::new(BufWriter::new(io::stdout())),
        cache: Mutex::new(HashMap::new()),
        timing: std::env::var_os("RATEX_TIMING").is_some(),
    });

    let workers = worker_count();
    let mut senders: Vec<Sender<Job>> = Vec::with_capacity(workers);
    let mut handles = Vec::with_capacity(workers);
    for _ in 0..workers {
        let (sender, receiver) = mpsc::channel::<Job>();
        senders.push(sender);
        let out = Arc::clone(&out);
        handles.push(thread::spawn(move || worker_loop(&receiver, &out)));
    }

    let stdin = io::stdin();
    let mut next_worker = 0usize;
    for line in stdin.lock().lines() {
        let line = match line {
            Ok(line) => line,
            Err(err) => {
                write_line(
                    &out,
                    &ErrorResponse {
                        id: 0,
                        ok: false,
                        error: format!("failed to read stdin: {err}"),
                    },
                );
                continue;
            }
        };

        if line.trim().is_empty() {
            continue;
        }

        let request = match serde_json::from_str::<Request>(&line) {
            Ok(request) => request,
            Err(err) => {
                write_line(
                    &out,
                    &ErrorResponse {
                        id: 0,
                        ok: false,
                        error: format!("invalid request JSON: {err}"),
                    },
                );
                continue;
            }
        };

        match request.kind.as_deref().unwrap_or("render") {
            "ping" => write_line(
                &out,
                &PingResponse {
                    id: request.id,
                    ok: true,
                    version: env!("CARGO_PKG_VERSION"),
                    protocol: "jsonl/v1",
                },
            ),
            "render" => dispatch(&senders, &mut next_worker, Job::Single(request)),
            "render_batch" => dispatch_batch(&out, &senders, &mut next_worker, request),
            other => {
                let id = request.id;
                write_line(
                    &out,
                    &ErrorResponse {
                        id,
                        ok: false,
                        error: format!("unsupported request type: {other}"),
                    },
                );
            }
        }
    }

    drop(senders);
    for handle in handles {
        let _ = handle.join();
    }
}

fn worker_count() -> usize {
    let parallelism = thread::available_parallelism()
        .map(|value| value.get())
        .unwrap_or(1);
    std::cmp::min(4, std::cmp::max(1, parallelism / 2))
}

fn dispatch(senders: &[Sender<Job>], next_worker: &mut usize, job: Job) {
    if senders.is_empty() {
        return;
    }
    let index = *next_worker % senders.len();
    *next_worker += 1;
    let _ = senders[index].send(job);
}

fn dispatch_batch<W: Write>(
    out: &Shared<W>,
    senders: &[Sender<Job>],
    next_worker: &mut usize,
    request: Request,
) {
    let items = match request.items {
        Some(items) if !items.is_empty() => items,
        _ => {
            write_line(
                out,
                &BatchResponse {
                    id: request.id,
                    ok: true,
                    results: Vec::new(),
                },
            );
            return;
        }
    };
    let batch = Arc::new(Batch {
        id: request.id,
        started: Instant::now(),
        state: Mutex::new(BatchState {
            remaining: items.len(),
            render_us: 0,
            results: Vec::with_capacity(items.len()),
        }),
    });
    for item in items {
        dispatch(
            senders,
            next_worker,
            Job::BatchItem {
                item,
                batch: Arc::clone(&batch),
            },
        );
    }
}

fn worker_loop<W: Write>(receiver: &Receiver<Job>, out: &Shared<W>) {
    while let Ok(job) = receiver.recv() {
        match job {
            Job::Single(request) => {
                let id = request.id;
                let started = Instant::now();
                let rendered = render_request(request, &out.cache);
                let total_us = elapsed_us(started);
                write_line(out, &rendered.response);
                if out.timing {
                    write_line(
                        out,
                        &TimingRecord {
                            timing: true,
                            id,
                            kind: "render",
                            items: 1,
                            render_us: rendered.render_us,
                            total_us,
                        },
                    );
                }
            }
            Job::BatchItem { item, batch } => {
                let rendered = render_request(item, &out.cache);
                complete_batch(out, &batch, rendered);
            }
        }
    }
}

fn complete_batch<W: Write>(out: &Shared<W>, batch: &Batch, rendered: Rendered) {
    let finished = {
        let mut state = batch.state.lock().unwrap_or_else(|err| err.into_inner());
        state.render_us += rendered.render_us;
        state.results.push(rendered.response);
        state.remaining -= 1;
        if state.remaining == 0 {
            Some((std::mem::take(&mut state.results), state.render_us))
        } else {
            None
        }
    };
    let Some((mut results, render_us)) = finished else {
        return;
    };
    results.sort_by_key(|response| response.id());
    let item_count = results.len();
    write_line(
        out,
        &BatchResponse {
            id: batch.id,
            ok: true,
            results,
        },
    );
    if out.timing {
        write_line(
            out,
            &TimingRecord {
                timing: true,
                id: batch.id,
                kind: "batch",
                items: item_count,
                render_us,
                total_us: elapsed_us(batch.started),
            },
        );
    }
}

struct Rendered {
    response: ItemResponse,
    render_us: u64,
}

fn render_request(
    request: Request,
    cache: &Mutex<HashMap<CacheKey, SuccessResponse>>,
) -> Rendered {
    let started = Instant::now();
    match render_success(request, cache) {
        Ok(response) => Rendered {
            response: ItemResponse::Success(response),
            render_us: elapsed_us(started),
        },
        Err((id, error)) => Rendered {
            response: ItemResponse::Error(ErrorResponse {
                id,
                ok: false,
                error,
            }),
            render_us: elapsed_us(started),
        },
    }
}

fn render_success(
    request: Request,
    cache: &Mutex<HashMap<CacheKey, SuccessResponse>>,
) -> Result<SuccessResponse, (u64, String)> {
    let latex = request
        .latex
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .ok_or((request.id, "missing non-empty `latex` field".to_string()))?;
    let font_size = request.font_size.unwrap_or(16.0);
    let padding = request.padding.unwrap_or(2.0);
    let color = request
        .color
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(|value| {
            Color::parse(value).ok_or((request.id, format!("invalid `color` value: {value}")))
        })
        .transpose()?;
    let embed_glyphs = request.embed_glyphs.unwrap_or(true);
    let font_dir = request
        .font_dir
        .unwrap_or_else(default_font_dir)
        .trim()
        .to_string();

    let key = CacheKey {
        latex: latex.to_string(),
        font_size: font_size.to_bits(),
        padding: padding.to_bits(),
        color: color.map(|value| value.to_string()).unwrap_or_default(),
        embed_glyphs,
        font_dir: font_dir.clone(),
    };

    // One lock covers the whole pool: the critical section is a map lookup plus
    // a response clone, while rendering is orders of magnitude longer, and a
    // per-worker cache would store the same formulas once per worker.
    {
        let cache = cache.lock().unwrap_or_else(|err| err.into_inner());
        if let Some(cached) = cache.get(&key) {
            let mut response = cached.clone();
            response.id = request.id;
            response.cached = true;
            return Ok(response);
        }
    }

    let nodes = parse(latex).map_err(|err| (request.id, format!("parse error: {err}")))?;
    let layout_options = if let Some(value) = color {
        LayoutOptions::default().with_color(value)
    } else {
        LayoutOptions::default()
    };
    let layout_box = layout(&nodes, &layout_options);
    let display_list = to_display_list(&layout_box);
    let svg = render_to_svg(
        &display_list,
        &SvgOptions {
            font_size,
            padding,
            stroke_width: 1.5,
            embed_glyphs,
            font_dir: font_dir.clone(),
        },
    );

    let response = SuccessResponse {
        id: request.id,
        ok: true,
        svg,
        width: json_number(display_list.width),
        height: json_number(display_list.height + display_list.depth),
        baseline: json_number(display_list.height),
        cached: false,
    };

    cache
        .lock()
        .unwrap_or_else(|err| err.into_inner())
        .insert(key, response.clone());
    Ok(response)
}

fn json_number(value: f64) -> f64 {
    // A non-finite dimension would make serde_json reject the whole response
    // line, which for a batch would drop every item of that batch with it.
    if value.is_finite() {
        value
    } else {
        0.0
    }
}

fn elapsed_us(started: Instant) -> u64 {
    started.elapsed().as_micros() as u64
}

fn write_line<W: Write>(out: &Shared<W>, value: &impl Serialize) {
    let mut writer = out.out.lock().unwrap_or_else(|err| err.into_inner());
    if serde_json::to_writer(&mut *writer, value).is_err() {
        return;
    }
    let _ = writer.write_all(b"\n");
    let _ = writer.flush();
}

fn default_font_dir() -> String {
    let cwd = std::env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
    let candidates = [
        cwd.join("vendor/ratex-core/fonts"),
        cwd.join("../vendor/ratex-core/fonts"),
        cwd.join("../../vendor/ratex-core/fonts"),
        PathBuf::from("vendor/ratex-core/fonts"),
        PathBuf::from("../vendor/ratex-core/fonts"),
    ];

    for candidate in candidates {
        if Path::new(&candidate).exists() {
            return candidate.to_string_lossy().into_owned();
        }
    }

    "vendor/ratex-core/fonts".to_string()
}
