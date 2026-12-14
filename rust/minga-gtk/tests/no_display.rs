//! Starts the built binary against an X11 display that does not exist, as `scripts/smoke-installed-linux-gtk` does, and checks that Minga says so itself. It needs no display, so it runs anywhere.

use std::{
    io::Read,
    process::{Command, Stdio},
    time::{Duration, Instant},
};

#[test]
fn an_unreachable_display_gets_one_plain_line_and_exit_status_1() {
    let mut child = Command::new(env!("CARGO_BIN_EXE_minga-gtk"))
        .env_remove("WAYLAND_DISPLAY")
        .env("DISPLAY", ":12345")
        .env("GDK_BACKEND", "x11")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("minga-gtk starts");
    let mut stderr = child.stderr.take().expect("piped stderr");
    let reader = std::thread::spawn(move || {
        let mut text = String::new();
        let _ = stderr.read_to_string(&mut text);
        text
    });

    let deadline = Instant::now() + Duration::from_secs(15);
    let status = loop {
        if let Some(status) = child.try_wait().expect("wait on minga-gtk") {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("minga-gtk was still running 15 seconds after the display failed");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    let stderr = reader.join().expect("stderr reader");

    assert_eq!(status.code(), Some(1), "stderr:\n{stderr}");
    let ours: Vec<&str> = stderr
        .lines()
        .filter(|line| line.to_lowercase().contains("could not open a display"))
        .collect();
    assert_eq!(ours.len(), 1, "stderr:\n{stderr}");
    assert!(ours[0].contains("DISPLAY=:12345"), "{}", ours[0]);
    assert!(ours[0].contains("WAYLAND_DISPLAY unset"), "{}", ours[0]);
}
