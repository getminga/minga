//! Desktop file-location actions (`Effect::FileLocation`: Reveal in File Manager and Open in Terminal).
//!
//! Validates incoming wire paths with [`minga_frontend_core::effects::file_location_path`], tries `org.freedesktop.FileManager1.ShowItems` over the session D-Bus with an `xdg-open` fallback for Reveal, and resolves `$TERMINAL`, `xdg-terminal-exec`, or standard Linux terminal emulators for Terminal. Failures report an explicit error notice instead of failing silently.

use std::path::{Path, PathBuf};
use std::rc::Rc;

use gtk::prelude::*;
use gtk::{gio, glib};
use gtk4 as gtk;
use minga_frontend_core::effects::file_location_path;
use minga_wire::hand::gui_file_location_action::{FileLocationKind, GuiFileLocationAction};

/// Common desktop terminal emulators checked in priority order when `$TERMINAL` and `xdg-terminal-exec` are absent.
const KNOWN_TERMINALS: &[&str] = &[
    "ptyxis",
    "gnome-terminal",
    "kgx",
    "konsole",
    "xfce4-terminal",
    "ghostty",
    "kitty",
    "alacritty",
    "wezterm",
    "foot",
    "tilix",
    "terminator",
    "urxvt",
    "xterm",
    "x-terminal-emulator",
];

/// Validated target for a `FileLocation` effect before launching desktop handlers.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FileLocationTarget {
    Reveal {
        path: PathBuf,
        fallback_dir: PathBuf,
    },
    Terminal {
        dir: PathBuf,
    },
}

/// Validates `action` and resolves its filesystem target, returning a user-facing error message when invalid or missing.
pub fn resolve_target(action: &GuiFileLocationAction) -> Result<FileLocationTarget, String> {
    resolve_target_with_metadata(action, |p| std::fs::metadata(p).map(|m| m.is_dir()))
}

fn resolve_target_with_metadata(
    action: &GuiFileLocationAction,
    inspect: impl FnOnce(&Path) -> Result<bool, std::io::Error>,
) -> Result<FileLocationTarget, String> {
    let Some(raw_path) = file_location_path(action) else {
        return Err("Cannot open location: invalid path.".to_string());
    };
    let path = Path::new(raw_path);
    let is_dir = match inspect(path) {
        Ok(is_dir) => is_dir,
        Err(err) => return Err(format!("Cannot open {raw_path}: {err}")),
    };
    match action.kind {
        FileLocationKind::Reveal => {
            let fallback_dir = if is_dir {
                path.to_path_buf()
            } else {
                path.parent()
                    .unwrap_or_else(|| Path::new("/"))
                    .to_path_buf()
            };
            Ok(FileLocationTarget::Reveal {
                path: path.to_path_buf(),
                fallback_dir,
            })
        }
        FileLocationKind::Terminal => {
            let dir = if is_dir {
                path.to_path_buf()
            } else {
                path.parent()
                    .unwrap_or_else(|| Path::new("/"))
                    .to_path_buf()
            };
            Ok(FileLocationTarget::Terminal { dir })
        }
    }
}

/// Builds the command argv for revealing `fallback_dir` via `xdg-open`, if `xdg-open` is available on `PATH`.
pub fn resolve_reveal_fallback_command(
    fallback_dir: &Path,
    find_program: impl Fn(&str) -> Option<PathBuf>,
) -> Result<Vec<String>, String> {
    let Some(xdg_open) = find_program("xdg-open") else {
        return Err("Cannot reveal in file manager: xdg-open is unavailable.".to_string());
    };
    Ok(vec![
        xdg_open.to_string_lossy().into_owned(),
        fallback_dir.to_string_lossy().into_owned(),
    ])
}

/// Resolves the terminal emulator argv to open in `dir`.
pub fn resolve_terminal_command(
    dir: &Path,
    env_terminal: Option<&str>,
    find_program: impl Fn(&str) -> Option<PathBuf>,
) -> Result<Vec<String>, String> {
    if let Some(raw) = env_terminal {
        let mut parts = raw.split_whitespace();
        if let Some(prog) = parts.next() {
            let extra_args: Vec<String> = parts.map(str::to_string).collect();
            if let Some(resolved) = find_program_or_absolute(prog, &find_program) {
                return Ok(build_terminal_argv(&resolved, &extra_args, dir));
            }
            return Err(format!(
                "Cannot open terminal: $TERMINAL ({prog}) was not found."
            ));
        }
    }

    if let Some(xdg_exec) = find_program("xdg-terminal-exec") {
        return Ok(vec![xdg_exec.to_string_lossy().into_owned()]);
    }

    for candidate in KNOWN_TERMINALS {
        if let Some(resolved) = find_program(candidate) {
            return Ok(build_terminal_argv(&resolved, &[], dir));
        }
    }

    Err("Cannot open terminal: no terminal emulator found (set $TERMINAL).".to_string())
}

fn find_program_or_absolute(
    prog: &str,
    find_program: &impl Fn(&str) -> Option<PathBuf>,
) -> Option<PathBuf> {
    let p = Path::new(prog);
    if p.is_absolute() {
        p.is_file().then(|| p.to_path_buf())
    } else {
        find_program(prog)
    }
}

fn build_terminal_argv(program: &Path, extra_args: &[String], dir: &Path) -> Vec<String> {
    let prog_str = program.to_string_lossy().into_owned();
    let dir_str = dir.to_string_lossy().into_owned();
    let basename = program
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default();

    let mut argv = vec![prog_str];
    argv.extend(extra_args.iter().cloned());
    if !extra_args.is_empty() {
        return argv;
    }

    match basename {
        "ghostty" => {
            argv.push(format!("--working-directory={dir_str}"));
        }
        "ptyxis" | "gnome-terminal" | "kgx" | "xfce4-terminal" | "alacritty" | "foot" | "tilix"
        | "terminator" => {
            argv.push("--working-directory".to_string());
            argv.push(dir_str);
        }
        "konsole" => {
            argv.push("--workdir".to_string());
            argv.push(dir_str);
        }
        "kitty" => {
            argv.push("--directory".to_string());
            argv.push(dir_str);
        }
        "wezterm" => {
            argv.push("start".to_string());
            argv.push("--cwd".to_string());
            argv.push(dir_str);
        }
        _ => {}
    }
    argv
}

fn find_in_path(name: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if is_executable_file(&candidate) {
            return Some(candidate);
        }
    }
    None
}

#[cfg(unix)]
fn is_executable_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    path.metadata()
        .is_ok_and(|meta| meta.is_file() && (meta.permissions().mode() & 0o111 != 0))
}

#[cfg(not(unix))]
fn is_executable_file(path: &Path) -> bool {
    path.is_file()
}

/// Runs `Effect::FileLocation` asynchronously on Linux, calling `on_error` with a user-facing message if unavailable or failing.
pub fn execute(action: &GuiFileLocationAction, on_error: impl Fn(String) + 'static) {
    let on_error: Rc<dyn Fn(String)> = Rc::new(on_error);
    let target = match resolve_target(action) {
        Ok(target) => target,
        Err(msg) => {
            on_error(msg);
            return;
        }
    };

    match target {
        FileLocationTarget::Reveal { path, fallback_dir } => {
            let file_uri = gio::File::for_path(&path).uri().to_string();
            let on_error_dbus = Rc::clone(&on_error);
            gio::bus_get(
                gio::BusType::Session,
                None::<&gio::Cancellable>,
                move |res| match res {
                    Ok(conn) => {
                        let params = glib::Variant::tuple_from_iter([
                            vec![file_uri.clone()].to_variant(),
                            "".to_variant(),
                        ]);
                        let on_error_fallback = Rc::clone(&on_error_dbus);
                        let fallback_dir = fallback_dir.clone();
                        conn.call(
                            Some("org.freedesktop.FileManager1"),
                            "/org/freedesktop/FileManager1",
                            "org.freedesktop.FileManager1",
                            "ShowItems",
                            Some(&params),
                            None,
                            gio::DBusCallFlags::NONE,
                            3_000,
                            None::<&gio::Cancellable>,
                            move |call_res| {
                                if call_res.is_err() {
                                    launch_xdg_open(&fallback_dir, on_error_fallback);
                                }
                            },
                        );
                    }
                    Err(_) => launch_xdg_open(&fallback_dir, on_error_dbus),
                },
            );
        }
        FileLocationTarget::Terminal { dir } => {
            let env_terminal = std::env::var("TERMINAL").ok();
            let argv = match resolve_terminal_command(&dir, env_terminal.as_deref(), find_in_path) {
                Ok(argv) => argv,
                Err(msg) => {
                    on_error(msg);
                    return;
                }
            };
            spawn_command(&argv, &dir, "terminal", on_error);
        }
    }
}

fn launch_xdg_open(fallback_dir: &Path, on_error: Rc<dyn Fn(String)>) {
    let argv = match resolve_reveal_fallback_command(fallback_dir, find_in_path) {
        Ok(argv) => argv,
        Err(msg) => {
            on_error(msg);
            return;
        }
    };
    spawn_command(&argv, fallback_dir, "file manager", on_error);
}

fn subprocess_launcher_flags() -> gio::SubprocessFlags {
    gio::SubprocessFlags::STDOUT_SILENCE | gio::SubprocessFlags::STDERR_PIPE
}

fn spawn_command(argv: &[String], cwd: &Path, kind_label: &str, on_error: Rc<dyn Fn(String)>) {
    let launcher = gio::SubprocessLauncher::new(subprocess_launcher_flags());
    launcher.set_cwd(cwd);
    let refs: Vec<&std::ffi::OsStr> = argv.iter().map(std::ffi::OsStr::new).collect();
    let proc = match launcher.spawn(&refs) {
        Ok(proc) => proc,
        Err(err) => {
            on_error(format!("Cannot open {kind_label}: {err}"));
            return;
        }
    };
    let kind_label = kind_label.to_string();
    let proc_cb = proc.clone();
    proc.communicate_utf8_async(None, None::<&gio::Cancellable>, move |res| match res {
        Ok((_, stderr)) => {
            if !proc_cb.is_successful() {
                let detail = stderr
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map_or_else(
                        || format!("exit status {}", proc_cb.exit_status()),
                        str::to_string,
                    );
                on_error(format!("Cannot open {kind_label}: {detail}"));
            }
        }
        Err(err) => {
            on_error(format!("Cannot open {kind_label}: {err}"));
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    fn action(kind: FileLocationKind, path: &[u8]) -> GuiFileLocationAction {
        GuiFileLocationAction {
            kind,
            path: path.to_vec(),
        }
    }

    #[test]
    fn resolve_target_rejects_invalid_and_missing_paths() {
        let relative = action(FileLocationKind::Reveal, b"relative/path");
        assert!(resolve_target(&relative).is_err());

        let non_utf8 = action(FileLocationKind::Terminal, b"/tmp/\xffbad");
        assert!(resolve_target(&non_utf8).is_err());

        let missing =
            resolve_target_with_metadata(&action(FileLocationKind::Reveal, b"/missing"), |_| {
                Err(std::io::Error::from(std::io::ErrorKind::NotFound))
            });
        assert!(missing.unwrap_err().contains("/missing"));
    }

    #[test]
    fn resolve_target_uses_parent_for_files_and_self_for_directories() {
        let reveal_file = resolve_target_with_metadata(
            &action(FileLocationKind::Reveal, b"/home/user/proj/lib/a.ex"),
            |_| Ok(false),
        )
        .unwrap();
        assert_eq!(
            reveal_file,
            FileLocationTarget::Reveal {
                path: PathBuf::from("/home/user/proj/lib/a.ex"),
                fallback_dir: PathBuf::from("/home/user/proj/lib"),
            }
        );

        let terminal_file = resolve_target_with_metadata(
            &action(FileLocationKind::Terminal, b"/home/user/proj/lib/a.ex"),
            |_| Ok(false),
        )
        .unwrap();
        assert_eq!(
            terminal_file,
            FileLocationTarget::Terminal {
                dir: PathBuf::from("/home/user/proj/lib"),
            }
        );

        let reveal_dir = resolve_target_with_metadata(
            &action(FileLocationKind::Reveal, b"/home/user/proj"),
            |_| Ok(true),
        )
        .unwrap();
        assert_eq!(
            reveal_dir,
            FileLocationTarget::Reveal {
                path: PathBuf::from("/home/user/proj"),
                fallback_dir: PathBuf::from("/home/user/proj"),
            }
        );
    }

    #[test]
    fn resolve_terminal_command_prefers_env_then_xdg_then_known_and_errors_when_missing() {
        let dir = Path::new("/home/user/proj");

        let from_env = resolve_terminal_command(dir, Some("kitty"), |name| {
            (name == "kitty").then(|| PathBuf::from("/usr/bin/kitty"))
        })
        .unwrap();
        assert_eq!(
            from_env,
            vec!["/usr/bin/kitty", "--directory", "/home/user/proj"]
        );

        let missing_env = resolve_terminal_command(dir, Some("nonexistent-term"), |_| None);
        assert!(missing_env.unwrap_err().contains("$TERMINAL"));

        let from_xdg = resolve_terminal_command(dir, None, |name| {
            (name == "xdg-terminal-exec").then(|| PathBuf::from("/usr/bin/xdg-terminal-exec"))
        })
        .unwrap();
        assert_eq!(from_xdg, vec!["/usr/bin/xdg-terminal-exec"]);

        let from_known = resolve_terminal_command(dir, None, |name| {
            (name == "alacritty").then(|| PathBuf::from("/usr/bin/alacritty"))
        })
        .unwrap();
        assert_eq!(
            from_known,
            vec![
                "/usr/bin/alacritty",
                "--working-directory",
                "/home/user/proj"
            ]
        );

        let ghostty = resolve_terminal_command(dir, None, |name| {
            (name == "ghostty").then(|| PathBuf::from("/usr/bin/ghostty"))
        })
        .unwrap();
        assert_eq!(
            ghostty,
            vec!["/usr/bin/ghostty", "--working-directory=/home/user/proj"]
        );

        let none_found = resolve_terminal_command(dir, None, |_| None);
        assert!(
            none_found
                .unwrap_err()
                .contains("no terminal emulator found")
        );
    }

    #[test]
    fn resolve_reveal_fallback_errors_when_xdg_open_missing() {
        let dir = Path::new("/home/user/proj");
        assert!(resolve_reveal_fallback_command(dir, |_| None).is_err());
        assert_eq!(
            resolve_reveal_fallback_command(dir, |name| {
                (name == "xdg-open").then(|| PathBuf::from("/usr/bin/xdg-open"))
            })
            .unwrap(),
            vec!["/usr/bin/xdg-open", "/home/user/proj"]
        );
    }

    #[test]
    fn subprocess_launcher_silences_stdout_and_pipes_stderr() {
        let flags = subprocess_launcher_flags();
        assert!(flags.contains(gio::SubprocessFlags::STDOUT_SILENCE));
        assert!(flags.contains(gio::SubprocessFlags::STDERR_PIPE));

        let launcher = gio::SubprocessLauncher::new(flags);
        let proc = launcher
            .spawn(&[
                std::ffi::OsStr::new("/bin/sh"),
                std::ffi::OsStr::new("-c"),
                std::ffi::OsStr::new("echo leaked-stdout; echo err-detail >&2; exit 1"),
            ])
            .expect("spawn sh");
        let (stdout, stderr) = proc
            .communicate_utf8(None, None::<&gio::Cancellable>)
            .expect("communicate with child");
        assert!(stdout.is_none());
        assert_eq!(stderr.as_deref().map(str::trim), Some("err-detail"));
        assert!(!proc.is_successful());
    }
}
