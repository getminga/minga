//! Runs the editor sample the way `scripts/render_gtk_editor_sample` does, on a private Xvfb server with GTK's software renderer, so these tests need no display and no GPU. They need `Xvfb`; a machine without it fails them with the install hint instead of skipping, because a skipped render proves nothing.

use std::{
    collections::BTreeMap,
    io::{BufRead, BufReader},
    path::PathBuf,
    process::{Child, Command, Output, Stdio},
    time::Duration,
};

/// A private X server. `-displayfd` makes Xvfb choose a free display itself and write its number to a descriptor once it is listening, so two servers can never collide and the test never guesses a number or waits on a timer.
struct XServer {
    child: Child,
    display: String,
}

impl XServer {
    fn start() -> XServer {
        let mut child = Command::new("Xvfb")
            .args([
                "-displayfd",
                "1",
                "-screen",
                "0",
                "1280x1024x24",
                "-nolisten",
                "tcp",
            ])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .expect("Xvfb must be installed (Fedora: xorg-x11-server-Xvfb, Debian: xvfb)");
        let stdout = child.stdout.take().expect("piped stdout");
        // The guard exists before anything can fail, so a failed read still stops Xvfb.
        let mut server = XServer {
            child,
            display: String::new(),
        };
        let mut line = String::new();
        BufReader::new(stdout)
            .read_line(&mut line)
            .expect("Xvfb reports its display");
        let display = line.trim();
        assert!(
            !display.is_empty(),
            "Xvfb exited before it reported a display"
        );
        server.display = format!(":{display}");
        server
    }
}

impl Drop for XServer {
    /// Asks Xvfb to stop with SIGTERM so it removes its lock file and socket, and kills it only if it has not exited after two seconds.
    fn drop(&mut self) {
        let _ = Command::new("kill")
            .arg(self.child.id().to_string())
            .status();
        for _ in 0..40 {
            if matches!(self.child.try_wait(), Ok(Some(_))) {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn sample(args: &[&str]) -> Output {
    sample_at(1, args)
}

/// Runs the sample with GTK's window scale set to `scale`.
fn sample_at(scale: u32, args: &[&str]) -> Output {
    let server = XServer::start();
    let output = Command::new(env!("CARGO_BIN_EXE_editor-sample"))
        .args(args)
        .env("GDK_SCALE", scale.to_string())
        .env_remove("WAYLAND_DISPLAY")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("GSK_RENDERER", "cairo")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", "Adwaita")
        .output()
        .expect("the editor sample starts");
    assert!(
        output.status.success(),
        "editor-sample failed ({}):\nstdout:\n{}\nstderr:\n{}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

fn render(name: &str) -> BTreeMap<String, Vec<u8>> {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
        .join(format!("editor-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    sample(&["--out-dir", dir.to_str().expect("utf-8 path")]);
    let mut images = BTreeMap::new();
    for entry in std::fs::read_dir(&dir).expect("the sample wrote its images") {
        let path = entry.expect("a directory entry").path();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        images.insert(name, std::fs::read(&path).expect("an image"));
    }
    let _ = std::fs::remove_dir_all(&dir);
    images
}

#[test]
fn the_sample_renders_the_same_on_every_run() {
    let first = render("first");
    let second = render("second");
    assert_eq!(
        first.keys().collect::<Vec<_>>(),
        second.keys().collect::<Vec<_>>(),
        "the two runs drew different pages"
    );
    for kind in [
        "golden-gui_window_content-",
        "golden-gui_window_viewport_delta-",
        "golden-gui_window_rows_delta-",
        "corpus-",
    ] {
        assert!(
            first.keys().any(|k| k.starts_with(kind)),
            "the sample drew no {kind} page"
        );
    }
    for (name, bytes) in &first {
        assert!(bytes.starts_with(b"\x89PNG"), "{name} is not a PNG");
        assert!(bytes == &second[name], "{name} differs between two runs");
    }
    // The states differ, so the comparison above could not pass by drawing nothing.
    for (a, b) in [
        ("caret-block.png", "caret-beam.png"),
        ("caret-beam.png", "caret-underline.png"),
        ("caret-block.png", "caret-hollow.png"),
        ("focus-kept.png", "focus-lost.png"),
        ("v41-edit.png", "v41-edit-latte.png"),
        ("v41-edit.png", "local-offset.png"),
        ("selection-char.png", "selection-line.png"),
        ("selection-line.png", "selection-block.png"),
    ] {
        assert!(first[a] != first[b], "{a} and {b} are the same picture");
    }
}

fn check(name: &str, expect: &str) {
    let output = sample(&["--check", name]);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains(expect), "--check {name} printed {stdout}");
}

#[test]
fn one_changed_row_in_a_100000_row_window_builds_one_node() {
    check("cache", "built 1 node");
}

#[test]
fn a_theme_change_shapes_no_row_again() {
    check("theme", "shaped 0 rows");
}

#[test]
fn assistive_technology_reads_the_presented_rows_and_caret() {
    check("a11y", "the accessible text is the presented rows");
}

#[test]
fn the_grid_that_fits_is_reported_when_the_allocation_changes() {
    check("grid", "the grid follows the allocation");
}

#[test]
fn a_block_caret_past_the_end_of_a_new_row_covers_its_last_character() {
    check("caret", "covers its last character");
}

#[test]
fn a_65000_column_row_shapes_in_time_proportional_to_its_length() {
    check("shape", "a 65,000-column row shaped");
}

#[test]
fn the_authorship_strands_are_drawn_on_their_rows() {
    check("authorship", "the authorship strands are drawn");
}

#[test]
fn a_pinned_authorship_head_is_never_overpainted() {
    check("pinned", "the pinned head is drawn alone");
}

#[test]
fn a_pinned_heads_shadow_is_one_device_pixel_at_scale_2() {
    let output = sample_at(2, &["--check", "pinned-shadow"]);
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(
        stdout.contains("at scale 2 the pinned head's shadow is one device pixel"),
        "--check pinned-shadow printed {stdout}"
    );
}
