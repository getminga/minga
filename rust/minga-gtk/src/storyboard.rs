//! Headless Storyboard transcript replay for Linux (`scripts/check_storyboard`, `renders.py render-gtk`).
//!
//! When `MINGA_STORYBOARD_JOBS` points to a TSV job file (`width\theight\tscenario\tstream_path\toutput_prefix`), each job hosts a fresh production [`Shell`] window sized to `(width, height)`, feeds the BEAM-recorded length-prefixed packet stream through the real `Connection` decoder and renderer, waits for GTK paints to settle, and saves `<output_prefix>.png` plus `<output_prefix>.json`.

use std::cell::Cell;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib, graphene};

use crate::app::{ReplayStats, Shell};

const MAP_TIMEOUT: Duration = Duration::from_secs(10);
const SETTLE_TIMEOUT: Duration = Duration::from_secs(10);
const SETTLE_PAINTS: u32 = 3;

/// One Storyboard replay job loaded from `MINGA_STORYBOARD_JOBS`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Job {
    pub width: i32,
    pub height: i32,
    pub scenario: String,
    pub stream_path: PathBuf,
    pub output_prefix: PathBuf,
}

/// Parses tab-separated replay jobs (`width\theight\tscenario\tstream_path\toutput_prefix`), skipping blank lines and `#` comments.
pub(crate) fn parse_jobs(contents: &str) -> Result<Vec<Job>, String> {
    let mut jobs = Vec::new();
    for (idx, raw_line) in contents.lines().enumerate() {
        let line = raw_line.trim_end_matches('\r');
        if line.trim().is_empty() || line.trim_start().starts_with('#') {
            continue;
        }
        let parts: Vec<&str> = line.split('\t').collect();
        if parts.len() != 5 {
            return Err(format!(
                "job line {} expected 5 tab-separated fields, found {}",
                idx + 1,
                parts.len()
            ));
        }
        let width: i32 = parts[0]
            .parse()
            .map_err(|e| format!("job line {} invalid width {:?}: {e}", idx + 1, parts[0]))?;
        let height: i32 = parts[1]
            .parse()
            .map_err(|e| format!("job line {} invalid height {:?}: {e}", idx + 1, parts[1]))?;
        if width <= 0 || height <= 0 {
            return Err(format!(
                "job line {} dimensions must be positive: {}x{}",
                idx + 1,
                width,
                height
            ));
        }
        let scenario = parts[2].trim();
        let stream_path = parts[3].trim();
        let output_prefix = parts[4].trim();
        if scenario.is_empty() || stream_path.is_empty() || output_prefix.is_empty() {
            return Err(format!(
                "job line {} has an empty scenario, stream path, or output prefix",
                idx + 1
            ));
        }
        jobs.push(Job {
            width,
            height,
            scenario: scenario.to_string(),
            stream_path: PathBuf::from(stream_path),
            output_prefix: PathBuf::from(output_prefix),
        });
    }
    Ok(jobs)
}

/// Runs every job listed in `jobs_path` and exits with failure if any job errors or rejects frames.
pub fn run(jobs_path: &Path) -> glib::ExitCode {
    let contents = match std::fs::read_to_string(jobs_path) {
        Ok(text) => text,
        Err(error) => {
            eprintln!(
                "storyboard: could not read {}: {error}",
                jobs_path.display()
            );
            return glib::ExitCode::FAILURE;
        }
    };
    let jobs = match parse_jobs(&contents) {
        Ok(jobs) => jobs,
        Err(error) => {
            eprintln!("storyboard: {error}");
            return glib::ExitCode::FAILURE;
        }
    };
    if jobs.is_empty() {
        eprintln!("storyboard: no jobs in {}", jobs_path.display());
        return glib::ExitCode::FAILURE;
    }

    if let Some(settings) = gtk::Settings::default() {
        settings.set_gtk_enable_animations(false);
        settings.set_gtk_cursor_blink(false);
    }

    crate::app::init_process_identity();
    let app = gtk::Application::builder()
        .application_id(crate::app::APP_ID)
        .flags(gtk::gio::ApplicationFlags::NON_UNIQUE)
        .build();
    app.connect_startup(crate::app::startup);

    let failed = Rc::new(Cell::new(false));
    let failed_flag = Rc::clone(&failed);
    app.connect_activate(move |app| {
        let mut errors = Vec::new();
        for job in &jobs {
            match run_job(app, job) {
                Ok(png_path) => println!("{}", png_path.display()),
                Err(error) => errors.push(format!("{}: {error}", job.scenario)),
            }
        }
        if !errors.is_empty() {
            for error in &errors {
                eprintln!("storyboard error: {error}");
            }
            failed_flag.set(true);
        }
        app.quit();
    });
    let code = app.run_with_args::<&str>(&[]);
    if failed.get() {
        glib::ExitCode::FAILURE
    } else {
        code
    }
}

fn run_job(app: &gtk::Application, job: &Job) -> Result<PathBuf, String> {
    let bytes = std::fs::read(&job.stream_path)
        .map_err(|e| format!("could not read stream {}: {e}", job.stream_path.display()))?;

    let shell = Shell::build_for_storyboard(app, job.width, job.height);
    let result = (|| -> Result<PathBuf, String> {
        let stats = shell.replay_storyboard(bytes)?;
        if stats.frames_committed == 0 {
            return Err("no frames committed".to_string());
        }
        if !stats.decode_failures.is_empty() {
            return Err(format!(
                "decode failures: {}",
                stats.decode_failures.join("; ")
            ));
        }
        if !stats.protocol_errors.is_empty() {
            return Err(format!(
                "protocol errors: {}",
                stats.protocol_errors.join("; ")
            ));
        }
        if stats.frames_rejected > 0 {
            return Err(format!(
                "rejected {} frame(s): {}",
                stats.frames_rejected,
                stats.rejection_reasons.join("; ")
            ));
        }

        let content = shell
            .window()
            .widget()
            .child()
            .ok_or_else(|| "window has no root content widget".to_string())?;
        settle(shell.window().widget(), &content, job.width, job.height)?;

        let png_bytes = capture_png(
            shell.window().widget(),
            shell.window().widget().upcast_ref(),
            job.width,
            job.height,
        )?;
        let png_path = with_extension(&job.output_prefix, "png");
        let json_path = with_extension(&job.output_prefix, "json");
        if let Some(parent) = png_path.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("could not create {}: {e}", parent.display()))?;
        }
        std::fs::write(&png_path, &png_bytes)
            .map_err(|e| format!("could not write {}: {e}", png_path.display()))?;
        std::fs::write(&json_path, format_sidecar(job, &stats))
            .map_err(|e| format!("could not write {}: {e}", json_path.display()))?;
        Ok(png_path)
    })();

    shell.window().close();
    drop(shell);
    let context = glib::MainContext::default();
    while context.iteration(false) {}
    result
}

fn with_extension(prefix: &Path, ext: &str) -> PathBuf {
    let mut os = prefix.as_os_str().to_os_string();
    os.push(".");
    os.push(ext);
    PathBuf::from(os)
}

fn settle(
    window: &gtk::ApplicationWindow,
    content: &gtk::Widget,
    expected_w: i32,
    expected_h: i32,
) -> Result<(), String> {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + MAP_TIMEOUT;
    while !window.is_mapped() || !content.is_mapped() {
        if Instant::now() >= deadline {
            return Err("timed out waiting for window map".to_string());
        }
        context.iteration(true);
    }
    while context.iteration(false) {}

    let clock = window
        .frame_clock()
        .ok_or_else(|| "mapped window has no frame clock".to_string())?;
    let paints = Rc::new(Cell::new(0u32));
    let counter = Rc::clone(&paints);
    let handler = clock.connect_after_paint(move |_| counter.set(counter.get() + 1));
    let guard_timer =
        glib::timeout_add_local(Duration::from_millis(50), || glib::ControlFlow::Continue);
    clock.request_phase(gdk::FrameClockPhase::PAINT);
    let paint_deadline = Instant::now() + SETTLE_TIMEOUT;
    let res = loop {
        if paints.get() >= SETTLE_PAINTS && window.width() > 0 && window.height() > 0 {
            if window.width() == expected_w && window.height() == expected_h {
                break Ok(());
            }
            break Err(format!(
                "window size mismatch (window={}x{}, content={}x{}, expected={}x{})",
                window.width(),
                window.height(),
                content.width(),
                content.height(),
                expected_w,
                expected_h
            ));
        }
        if Instant::now() >= paint_deadline {
            break Err(format!(
                "timed out waiting for settle (paints={}, window={}x{}, content={}x{}, expected={}x{})",
                paints.get(),
                window.width(),
                window.height(),
                content.width(),
                content.height(),
                expected_w,
                expected_h
            ));
        }
        context.iteration(true);
        clock.request_phase(gdk::FrameClockPhase::PAINT);
    };
    guard_timer.remove();
    clock.disconnect(handler);
    while context.iteration(false) {}
    res
}

fn capture_png(
    window: &gtk::ApplicationWindow,
    content: &gtk::Widget,
    width: i32,
    height: i32,
) -> Result<Vec<u8>, String> {
    let renderer = window
        .native()
        .and_then(|n| n.renderer())
        .ok_or_else(|| "window has no GSK renderer".to_string())?;
    let snapshot = gtk::Snapshot::new();
    gtk::WidgetPaintable::new(Some(content)).snapshot(
        &snapshot,
        f64::from(width),
        f64::from(height),
    );
    let node = snapshot
        .to_node()
        .ok_or_else(|| "window snapshot produced no render node".to_string())?;
    let bounds = graphene::Rect::new(0.0, 0.0, width as f32, height as f32);
    let texture = renderer.render_texture(node, Some(&bounds));
    Ok(texture.save_to_png_bytes().to_vec())
}

fn escape_json_str(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 2);
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn format_sidecar(job: &Job, stats: &ReplayStats) -> String {
    let decode_failures: Vec<String> = stats
        .decode_failures
        .iter()
        .map(|s| escape_json_str(s))
        .collect();
    let rejection_reasons: Vec<String> = stats
        .rejection_reasons
        .iter()
        .map(|s| escape_json_str(s))
        .collect();
    format!(
        "{{\n  \"scenario\": {},\n  \"width\": {},\n  \"height\": {},\n  \"frames_committed\": {},\n  \"frames_rejected\": {},\n  \"decode_failures\": [{}],\n  \"rejection_reasons\": [{}]\n}}\n",
        escape_json_str(&job.scenario),
        job.width,
        job.height,
        stats.frames_committed,
        stats.frames_rejected,
        decode_failures.join(", "),
        rejection_reasons.join(", "),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_jobs_accepts_valid_tsv_and_ignores_comments_and_blank_lines() {
        let input = "\n# header comment\n1440\t900\tminga.conversation\t/in/a.stream\t/out/gtk-astrodark-1440\n480\t800\tminga.tasks.needs_you\t/in/b.stream\t/out/gtk-latte-480\r\n";
        let jobs = parse_jobs(input).expect("valid tsv parses");
        assert_eq!(jobs.len(), 2);
        assert_eq!(jobs[0].width, 1440);
        assert_eq!(jobs[0].height, 900);
        assert_eq!(jobs[0].scenario, "minga.conversation");
        assert_eq!(jobs[0].stream_path, PathBuf::from("/in/a.stream"));
        assert_eq!(
            jobs[0].output_prefix,
            PathBuf::from("/out/gtk-astrodark-1440")
        );
        assert_eq!(jobs[1].width, 480);
        assert_eq!(jobs[1].height, 800);
        assert_eq!(jobs[1].scenario, "minga.tasks.needs_you");
    }

    #[test]
    fn parse_jobs_rejects_malformed_lines() {
        assert!(parse_jobs("1440\t900\tminga.conversation").is_err());
        assert!(parse_jobs("0\t900\tminga.conversation\t/a\t/b").is_err());
        assert!(parse_jobs("1440\t-1\tminga.conversation\t/a\t/b").is_err());
        assert!(parse_jobs("abc\t900\tminga.conversation\t/a\t/b").is_err());
        assert!(parse_jobs("1440\t900\t\t/a\t/b").is_err());
    }

    #[test]
    fn sidecar_formats_valid_json_with_escaped_strings() {
        let job = Job {
            width: 1440,
            height: 900,
            scenario: "minga.\"quoted\"".to_string(),
            stream_path: PathBuf::from("/in/x.stream"),
            output_prefix: PathBuf::from("/out/x"),
        };
        let stats = ReplayStats {
            frames_committed: 4,
            frames_rejected: 0,
            decode_failures: Vec::new(),
            rejection_reasons: Vec::new(),
            protocol_errors: Vec::new(),
        };
        let json = format_sidecar(&job, &stats);
        assert!(json.contains("\"scenario\": \"minga.\\\"quoted\\\"\""));
        assert!(json.contains("\"frames_committed\": 4"));
        assert!(json.contains("\"frames_rejected\": 0"));
    }
}
