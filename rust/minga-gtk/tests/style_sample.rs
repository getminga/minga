//! Runs the style sample the way `scripts/render_gtk_style_sample` does, on a private X server with GTK's software renderer, so these tests need no display and no GPU. They need `xvfb-run`; a machine without it fails them with the install hint instead of skipping, because a skipped render proves nothing.

use std::{
    path::{Path, PathBuf},
    process::{Command, Output},
    sync::atomic::{AtomicU32, Ordering},
};

/// Each run gets its own X display number. `xvfb-run --auto-servernum` races when tests start together, and the loser fails with no message.
static NEXT_DISPLAY: AtomicU32 = AtomicU32::new(0);

const THEMES: [&str; 3] = ["catppuccin_frappe", "catppuccin_latte", "astrodark"];
const PAGES: [&str; 3] = ["widgets", "window-focused", "window-lost"];

fn sample(gtk_theme: &str, args: &[&str]) -> Output {
    let display =
        300 + std::process::id() % 5000 * 10 + NEXT_DISPLAY.fetch_add(1, Ordering::Relaxed);
    let output = Command::new("xvfb-run")
        .args([
            "-n",
            &display.to_string(),
            "--server-args=-screen 0 1280x1024x24 -nolisten tcp",
        ])
        .arg(env!("CARGO_BIN_EXE_style-sample"))
        .args(args)
        .env_remove("WAYLAND_DISPLAY")
        .env("GDK_BACKEND", "x11")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GALLIUM_DRIVER", "llvmpipe")
        .env("GSK_RENDERER", "cairo")
        .env("LIBGL_ALWAYS_SOFTWARE", "1")
        .env("GTK_A11Y", "none")
        .env("GSETTINGS_BACKEND", "memory")
        .env("GTK_THEME", gtk_theme)
        .output()
        .expect("xvfb-run must be installed (Fedora: xorg-x11-server-Xvfb, Debian: xvfb)");
    assert!(
        output.status.success(),
        "style-sample failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output
}

fn render(gtk_theme: &str, name: &str, extra: &[&str]) -> PathBuf {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(name);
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
