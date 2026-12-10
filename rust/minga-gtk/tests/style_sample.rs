//! Runs the style sample the way `scripts/render_gtk_style_sample` does, on a private Xvfb server with GTK's software renderer, so these tests need no display and no GPU. They need `Xvfb`; a machine without it fails them with the install hint instead of skipping, because a skipped render proves nothing.

use std::{
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    process::{Child, Command, Output, Stdio},
    time::Duration,
};

const THEMES: [&str; 3] = ["catppuccin_frappe", "catppuccin_latte", "astrodark"];
const PAGES: [&str; 3] = ["widgets", "window-focused", "window-lost"];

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

fn sample(gtk_theme: &str, args: &[&str]) -> Output {
    let server = XServer::start();
    let output = Command::new(env!("CARGO_BIN_EXE_style-sample"))
        .args(args)
        .env_remove("WAYLAND_DISPLAY")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("GSK_RENDERER", "cairo")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GTK_A11Y", "none")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", gtk_theme)
        .output()
        .expect("the style sample starts");
    assert!(
        output.status.success(),
        "style-sample failed ({}):\nstdout:\n{}\nstderr:\n{}",
        output.status,
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

fn render(gtk_theme: &str, name: &str, extra: &[&str]) -> PathBuf {
    let dir =
        PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(format!("{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let mut args = vec!["--out-dir", dir.to_str().expect("utf-8 path")];
    for theme in THEMES {
        args.extend(["--theme", theme]);
    }
    args.extend(extra);
    sample(gtk_theme, &args);
    dir
}

fn bytes(dir: &Path, theme: &str, page: &str) -> Vec<u8> {
    std::fs::read(dir.join(format!("{theme}-{page}.png"))).expect("the sample wrote the image")
}

#[test]
fn the_sample_renders_the_same_under_every_gtk_theme() {
    let light = render("Adwaita", "adwaita-light", &[]);
    let dark = render("Adwaita:dark", "adwaita-dark", &[]);
    for theme in THEMES {
        for page in PAGES {
            let (a, b) = (bytes(&light, theme, page), bytes(&dark, theme, page));
            assert!(a.starts_with(b"\x89PNG"), "{theme} {page} is not a PNG");
            assert!(
                a == b,
                "{theme} {page} differs between Adwaita and Adwaita:dark"
            );
        }
    }
}

#[test]
fn the_reset_is_what_makes_it_so() {
    // Without the sheet the desktop theme shows through, so the same sample differs: the test above could not pass by accident.
    let light = render("Adwaita", "unstyled-light", &["--unstyled"]);
    let dark = render("Adwaita:dark", "unstyled-dark", &["--unstyled"]);
    assert!(
        bytes(&light, "catppuccin_frappe", "widgets")
            != bytes(&dark, "catppuccin_frappe", "widgets")
    );
}

#[test]
fn recolouring_a_live_sheet_matches_a_fresh_one() {
    let live = render("Adwaita", "recolour-live", &[]);
    let fresh = render("Adwaita", "recolour-fresh", &["--fresh"]);
    for theme in THEMES {
        for page in PAGES {
            assert!(
                bytes(&live, theme, page) == bytes(&fresh, theme, page),
                "{theme} {page} differs after a recolour"
            );
        }
    }
}

#[test]
fn themes_and_focus_change_the_picture() {
    let dir = render("Adwaita", "distinct", &[]);
    assert!(
        bytes(&dir, "catppuccin_frappe", "widgets") != bytes(&dir, "catppuccin_latte", "widgets")
    );
    assert!(
        bytes(&dir, "catppuccin_frappe", "window-focused")
            != bytes(&dir, "catppuccin_frappe", "window-lost")
    );
}

#[test]
fn reduce_motion_follows_the_gtk_setting() {
    let output = sample("Adwaita", &["--check-motion"]);
    assert!(String::from_utf8_lossy(&output.stdout).contains("reduce_motion follows"));
}
