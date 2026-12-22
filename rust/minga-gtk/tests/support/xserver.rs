//! A private Xvfb server for the GTK tests, so they need no display and no GPU. A machine without Xvfb fails them with the install hint instead of skipping, because a skipped GTK test proves nothing.

use std::{
    io::{BufRead, BufReader},
    process::{Child, Command, Stdio},
    time::Duration,
};

/// A private X server. `-displayfd` makes Xvfb choose a free display itself and write its number to a descriptor once it is listening, so two servers can never collide and the test never guesses a number or waits on a timer.
pub struct XServer {
    child: Child,
    pub display: String,
}

impl XServer {
    pub fn start() -> XServer {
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
