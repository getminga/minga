//! GTK's simple input method (dead keys, Compose and Ctrl+Shift+U, and the fallback inside the IBus and Wayland modules) driven through the shell's own `Ime` adapter on a real window, so CI checks GTK's actual signal order and where the composed text goes.
//!
//! GTK must own the main thread, so this test has no harness: the parent starts a private Xvfb and runs this binary again as the child that drives GTK.

#[path = "support/xserver.rs"]
mod xserver;

use std::cell::RefCell;
use std::process::Command;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;
use minga_gtk::editor::Preedit;
use minga_gtk::shell::composition::Ime;
use minga_gtk::shell::keys::{Commit, CommitOwner};

const CHILD: &str = "MINGA_IME_SIMPLE_CHILD";
const OWNER: CommitOwner = CommitOwner::Document {
    window_id: Some(1),
    presentation_id: Some(9),
};

fn main() {
    if std::env::var_os(CHILD).is_some() {
        child();
        return;
    }
    let server = xserver::XServer::start();
    let output = Command::new(std::env::current_exe().expect("the test binary"))
        .env(CHILD, "1")
        .env("DISPLAY", &server.display)
        .env("GDK_BACKEND", "x11")
        .env("GSK_RENDERER", "cairo")
        .env("GDK_DISABLE", "gl,vulkan")
        .env("GTK_A11Y", "none")
        .env_remove("WAYLAND_DISPLAY")
        .output()
        .expect("the child runs");
    print!("{}", String::from_utf8_lossy(&output.stdout));
    assert!(
        output.status.success(),
        "the simple input method test failed:\n{}",
        String::from_utf8_lossy(&output.stderr)
    );
    println!("test ime_simple ... ok");
}

/// Iterates the main loop until `done`, or panics after ten seconds.
fn wait_until(what: &str, done: impl Fn() -> bool) {
    let context = glib::MainContext::default();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !done() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        context.iteration(false);
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn child() {
    gtk::init().expect("GTK starts on the private X server");
    let window = gtk::Window::new();
    window.present();
    wait_until("the window to map", || {
        window.is_mapped() && window.surface().is_some()
    });
    let surface = window.surface().expect("a mapped window has a surface");
    let display = WidgetExt::display(&window);
    let keyboard = display
        .default_seat()
        .and_then(|seat| seat.keyboard())
        .expect("Xvfb has a keyboard");

    let im = gtk::IMContextSimple::new();
    im.set_client_widget(Some(&window));
    im.focus_in();

    let signals = Rc::new(RefCell::new(Vec::<String>::new()));
    let log = Rc::clone(&signals);
    im.connect_preedit_changed(move |im| {
        log.borrow_mut()
            .push(format!("changed:{}", im.preedit_string().0))
    });
    let log = Rc::clone(&signals);
    im.connect_preedit_end(move |_| log.borrow_mut().push("end".into()));
    let log = Rc::clone(&signals);
    im.connect_commit(move |_, text| log.borrow_mut().push(format!("commit:{text}")));

    let preedits = Rc::new(RefCell::new(Vec::<Option<Preedit>>::new()));
    let commits = Rc::new(RefCell::new(Vec::<Option<Commit>>::new()));
    let seen = Rc::clone(&preedits);
    let routed = Rc::clone(&commits);
    let ime = Ime::connect(
        &im,
        || OWNER,
        move |preedit| seen.borrow_mut().push(preedit),
        move |commit| routed.borrow_mut().push(commit),
    );

    let keycode = |key: gdk::Key| {
        display
            .map_keyval(key)
            .and_then(|keys| keys.first().map(|k| k.keycode()))
            .unwrap_or_else(|| panic!("the US keymap has {key:?}"))
    };
    let key = |press: bool, key: gdk::Key, state: gdk::ModifierType| {
        let code = keycode(key);
        let filter =
            |im: &gtk::IMContext| im.filter_key(press, &surface, &keyboard, 0, code, state, 0);
        if press {
            ime.key_pressed_with(filter)
        } else {
            filter(ime.context())
        }
    };
    let held = gdk::ModifierType::CONTROL_MASK | gdk::ModifierType::SHIFT_MASK;
    let none = gdk::ModifierType::empty();
    assert!(key(true, gdk::Key::u, held), "Ctrl+Shift+U starts a code");
    key(false, gdk::Key::u, held);
    // Letting go of Ctrl and Shift keeps the code open for digits typed without them.
    key(false, gdk::Key::Shift_L, held);
    key(false, gdk::Key::Control_L, gdk::ModifierType::CONTROL_MASK);
    for digit in [gdk::Key::e, gdk::Key::_9] {
        assert!(
            key(true, digit, none),
            "the simple input method takes {digit:?}"
        );
        key(false, digit, none);
    }
    assert!(key(true, gdk::Key::space, none), "space ends the code");

    let signals = signals.borrow();
    println!("signals: {signals:?}");
    assert_eq!(
        signals[signals.len() - 3..],
        ["changed:".to_string(), "end".into(), "commit:é".into()],
        "GTK's simple input method ends a composition with an empty preedit, the preedit end and then the commit"
    );
    assert!(
        preedits
            .borrow()
            .iter()
            .flatten()
            .any(|p| p.text.contains("e9")),
        "the preedit was shown: {:?}",
        preedits.borrow()
    );
    assert_eq!(
        preedits.borrow().last(),
        Some(&None),
        "the preedit is cleared"
    );
    assert_eq!(
        *commits.borrow(),
        vec![Some(Commit::Document {
            window_id: 1,
            presentation_id: 9,
            text: "é".into(),
        })]
    );
}
