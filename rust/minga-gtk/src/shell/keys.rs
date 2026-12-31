//! Keys and input method text, turned into what the BEAM reads.
//!
//! The rules are the macOS app's (`macos/Sources/Views/Editor/KeyPressIdentity.swift`, `EditorNSView+Keyboard.swift`, `IMEComposition.swift`) with the Linux differences of `docs/design/linux.md` ("Keys"):
//!
//! - **Named keys** (Return, Tab, arrows, F1 to F12 and so on) go as `key_press` with their kitty codepoint and every modifier bit.
//! - **Chords** with Control, Alt or Super go as `key_press` with the unshifted, lowercase key and every modifier bit, Shift included, as macOS sends Control chords. Super is reported as ⌘ (0x08).
//! - **⌃⇧C and ⌃⇧V** copy and paste before the keymap sees them, as in every Linux terminal.
//! - **Text** goes through the input method, so dead keys and compose sequences work; what it commits is routed by [`commit`].

use gtk::prelude::*;
use gtk::{gdk, glib};
use gtk4 as gtk;

use crate::overlay::{Notice, ResyncOverlay, route_overlay_key_press};
use crate::surface::new_project_modal::NewProjectModal;
use crate::surface::onboarding::OnboardingSurface;
use crate::surface::panels::Panel;

pub use minga_frontend_core::keys::{CommitOwner, mods};

/// What the shell does with one key press the input method did not take.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum KeyRoute {
    /// Send `key_press` with this codepoint and these modifier bits.
    Key { codepoint: char, modifiers: u8 },
    /// ⌃⇧C: ask the BEAM to copy the selection (`gui_action` cmd_copy); it answers with `clipboard_write`.
    Copy,
    /// ⌃⇧V: paste the clipboard (`paste_event`).
    Paste,
    /// A bare modifier, or a key with nothing to send.
    Ignore,
}

pub enum PhysicalSpaceEvent {
    Down {
        keycode: u32,
        is_space: bool,
        modifiers: u8,
    },
    Up {
        keycode: u32,
    },
}

/// Capture Space independently of GtkEventControllerKey's handled-keyval
/// bookkeeping. GTK prepends new controllers: the physical capture must see
/// the release before the general key controller can claim it.
pub fn install_window_key_capture(
    widget: &impl IsA<gtk::Widget>,
    keys: gtk::EventControllerKey,
    handle_space: impl Fn(PhysicalSpaceEvent) -> bool + 'static,
) {
    widget.add_controller(keys);
    let space = gtk::EventControllerLegacy::new();
    space.set_propagation_phase(gtk::PropagationPhase::Capture);
    space.connect_event(move |_, event| {
        let Some(key) = event.downcast_ref::<gdk::KeyEvent>() else {
            return glib::Propagation::Proceed;
        };
        let capture = match key.event_type() {
            gdk::EventType::KeyPress => handle_space(PhysicalSpaceEvent::Down {
                keycode: key.keycode(),
                is_space: key.keyval() == gdk::Key::space,
                modifiers: modifier_bits(key.modifier_state()),
            }),
            gdk::EventType::KeyRelease => handle_space(PhysicalSpaceEvent::Up {
                keycode: key.keycode(),
            }),
            _ => false,
        };
        if capture {
            glib::Propagation::Stop
        } else {
            glib::Propagation::Proceed
        }
    });
    widget.add_controller(space);
}

/// The protocol's modifier bits for a GDK modifier state.
pub fn modifier_bits(state: gdk::ModifierType) -> u8 {
    let mut bits = 0;
    if state.contains(gdk::ModifierType::SHIFT_MASK) {
        bits |= mods::SHIFT;
    }
    if state.contains(gdk::ModifierType::CONTROL_MASK) {
        bits |= mods::CTRL;
    }
    if state.contains(gdk::ModifierType::ALT_MASK) {
        bits |= mods::ALT;
    }
    if state.contains(gdk::ModifierType::SUPER_MASK) {
        bits |= mods::SUPER;
    }
    bits
}

/// The kitty codepoint of a named key (`KeyPressIdentity.namedCodepoint`), or `None` for a key that types text.
pub fn named_codepoint(key: gdk::Key) -> Option<u32> {
    use gdk::Key as K;
    let code = match key {
        K::Return | K::KP_Enter | K::ISO_Enter => 13,
        K::Tab | K::ISO_Left_Tab | K::KP_Tab => 9,
        K::BackSpace => 127,
        K::Escape => 27,
        K::Left | K::KP_Left => 57_350,
        K::Right | K::KP_Right => 57_351,
        K::Up | K::KP_Up => 57_352,
        K::Down | K::KP_Down => 57_353,
        K::Home | K::KP_Home => 57_360,
        K::End | K::KP_End => 57_361,
        K::Page_Up | K::KP_Page_Up => 57_362,
        K::Page_Down | K::KP_Page_Down => 57_363,
        K::Delete | K::KP_Delete => 57_376,
        K::F1 => 57_364,
        K::F2 => 57_365,
        K::F3 => 57_366,
        K::F4 => 57_367,
        K::F5 => 57_368,
        K::F6 => 57_369,
        K::F7 => 57_370,
        K::F8 => 57_371,
        K::F9 => 57_372,
        K::F10 => 57_373,
        K::F11 => 57_374,
        K::F12 => 57_375,
        _ => return None,
    };
    Some(code)
}

fn is_modifier(key: gdk::Key) -> bool {
    use gdk::Key as K;
    matches!(
        key,
        K::Shift_L
            | K::Shift_R
            | K::Control_L
            | K::Control_R
            | K::Alt_L
            | K::Alt_R
            | K::Meta_L
            | K::Meta_R
            | K::Super_L
            | K::Super_R
            | K::Hyper_L
            | K::Hyper_R
            | K::Caps_Lock
            | K::Num_Lock
            | K::ISO_Level3_Shift
            | K::ISO_Level5_Shift
    )
}

/// Routes a key press the input method did not take.
///
/// `unshifted` is the key the same physical key types with no modifier, which the caller looks up in the keymap; a chord sends it, lowercased, so ⌃⇧. is `.` with Shift and Control whatever the layout puts on Shift.
pub fn route(key: gdk::Key, unshifted: Option<gdk::Key>, state: gdk::ModifierType) -> KeyRoute {
    if is_modifier(key) {
        return KeyRoute::Ignore;
    }
    let modifiers = modifier_bits(state);
    if let Some(code) = named_codepoint(key) {
        return match char::from_u32(code) {
            Some(codepoint) => KeyRoute::Key {
                codepoint,
                modifiers,
            },
            None => KeyRoute::Ignore,
        };
    }
    let base = unshifted
        .and_then(|k| k.to_unicode())
        .or_else(|| key.to_unicode())
        .map(|c| c.to_lowercase().next().unwrap_or(c));
    let Some(base) = base else {
        return KeyRoute::Ignore;
    };
    if modifiers == mods::CTRL | mods::SHIFT {
        match base {
            'c' => return KeyRoute::Copy,
            'v' => return KeyRoute::Paste,
            _ => {}
        }
    }
    if modifiers & (mods::CTRL | mods::ALT | mods::SUPER) != 0 {
        return KeyRoute::Key {
            codepoint: base,
            modifiers,
        };
    }
    // A text key the input method let through, which only happens with no input method at all: send the character it types.
    match key.to_unicode() {
        Some(c) if !c.is_control() => KeyRoute::Key {
            codepoint: c,
            modifiers: 0,
        },
        _ => KeyRoute::Ignore,
    }
}

/// References to the window's overlays, modals, and `*home*` panel for Capture-phase key routing.
pub struct WindowCaptureContext<'a> {
    pub halted: bool,
    pub picker_owns_query_input: bool,
    pub notice: &'a Notice,
    pub resync: &'a ResyncOverlay,
    pub onboarding: &'a OnboardingSurface,
    pub new_project_modal: &'a NewProjectModal,
    pub home_panel: Option<&'a Panel>,
}

/// Event details passed into [`route_window_capture_key`].
pub struct WindowKeyPress<'a> {
    pub controller: &'a gtk::EventControllerKey,
    pub keyval: gdk::Key,
    pub keycode: u32,
    pub state: gdk::ModifierType,
    pub require_event_for_translate: bool,
}

/// Translates `keycode` to its unshifted keyval using `controller`'s keyboard group.
pub fn unshifted_key(
    controller: &gtk::EventControllerKey,
    keycode: u32,
    require_event: bool,
) -> Option<gdk::Key> {
    let widget = controller.widget();
    let widget = if require_event {
        widget.filter(|_| controller.current_event().is_some())
    } else {
        widget
    };
    widget
        .and_then(|w| {
            w.display().translate_key(
                keycode,
                gdk::ModifierType::empty(),
                controller.group() as i32,
            )
        })
        .map(|(key, ..)| key)
}

/// Production Capture-phase window key routing before editor IME and keymap dispatch.
///
/// Returns `Some(propagation)` when an overlay, onboarding, modal dialog, or the focused `*home*` prompt composer claims or propagates the key, or `None` when the key should fall through to editor IME and keymap handling.
pub fn route_window_capture_key(
    ctx: &WindowCaptureContext<'_>,
    press: WindowKeyPress<'_>,
    restore_focus: impl FnOnce(),
    send_key: impl FnOnce(char, u8),
) -> Option<glib::Propagation> {
    if let Some(propagation) = route_overlay_key_press(
        ctx.halted,
        ctx.picker_owns_query_input,
        ctx.notice,
        ctx.resync,
        restore_focus,
        press.keyval,
        press.state,
    ) {
        return Some(propagation);
    }
    if ctx.onboarding.owns_input() {
        if ctx.onboarding.focus_inside() {
            return Some(glib::Propagation::Proceed);
        }
        if let Some(propagation) = ctx.onboarding.route_key_press(press.keyval, press.state) {
            return Some(propagation);
        }
    }
    if let Some(propagation) = ctx
        .new_project_modal
        .route_key_press(press.keyval, press.state)
    {
        return Some(propagation);
    }
    if ctx
        .home_panel
        .is_some_and(|panel| panel.home_composer_owns_input())
    {
        if ctx
            .home_panel
            .is_some_and(|panel| panel.home_composer_composing())
        {
            return Some(glib::Propagation::Proceed);
        }
        let unshifted = unshifted_key(
            press.controller,
            press.keycode,
            press.require_event_for_translate,
        );
        if let Some((codepoint, modifiers)) =
            home_composer_editor_chord(route(press.keyval, unshifted, press.state))
        {
            send_key(codepoint, modifiers);
            return Some(glib::Propagation::Stop);
        }
        return Some(glib::Propagation::Proceed);
    }
    None
}

/// Returns true when window-level `Ime::key_released` should observe a key release rather than a native GTK widget surface or modal owning the key.
pub fn should_forward_key_release_to_ime(ctx: &WindowCaptureContext<'_>) -> bool {
    !ctx.picker_owns_query_input
        && !ctx.onboarding.owns_input()
        && !ctx.new_project_modal.owns_input()
        && !ctx
            .home_panel
            .is_some_and(|panel| panel.home_composer_owns_input())
        && !ctx.resync.retry_has_focus()
}

/// Returns `Some((codepoint, modifiers))` when a key routed while the `*home*` prompt composer owns GTK focus is a registered editor command chord that must bypass the `gtk::TextView` and reach the BEAM.
///
/// Desktop workspace chords (`Ctrl+P`, `Ctrl+Shift+P`, `Ctrl+N`, `Ctrl+Shift+N`, `Ctrl+B`, `Ctrl+Shift+R`), global bindings (`Ctrl+S`, `Ctrl+Q`), and the bound `Super` bindings (`Super+S`, `Super+.`) return `Some`. Text entry, clipboard/undo/selection shortcuts (`Ctrl+C`, `Ctrl+X`, `Ctrl+V`, `Ctrl+A`, `Ctrl+Z`, `Ctrl+Y`, `Ctrl+Shift+Z`), and input-method composition keys (`Ctrl+Shift+U`, `Ctrl+Shift+E`, `Ctrl+Space`, dead keys) return `None` so the `gtk::TextView` handles them natively.
pub fn home_composer_editor_chord(route: KeyRoute) -> Option<(char, u8)> {
    let KeyRoute::Key {
        codepoint,
        modifiers,
    } = route
    else {
        return None;
    };
    let matches_ctrl = (modifiers == mods::CTRL
        && matches!(codepoint, 'p' | 'n' | 'b' | 's' | 'q'))
        || (modifiers == (mods::CTRL | mods::SHIFT) && matches!(codepoint, 'p' | 'n' | 'r'));
    let matches_super = modifiers == mods::SUPER && matches!(codepoint, 's' | '.');
    (matches_ctrl || matches_super).then_some((codepoint, modifiers))
}

/// What to send for one input method commit (`IMEComposition.commitDisposition`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Commit {
    /// One `key_press` per character, with no modifiers, in order.
    Keys(Vec<char>),
    /// One `text_commit` with no document target.
    Ordered(String),
    /// One `text_commit` into the presented document.
    Document {
        window_id: u16,
        presentation_id: u64,
        text: String,
    },
    /// One `subagent_peek_action` (`InsertText`) into the active subagent composer.
    SubagentPeek { window_id: u16, text: String },
    /// One `act_menu_action` (`filter_text`) into the active bound act menu.
    ActMenuFilter { offer_id: u64, text: String },
    /// Nothing: a composition with nowhere it can safely land.
    Discard,
}

/// Routes `text` the input method committed. `was_composing` is true when a preedit was showing, which means the text was composed rather than typed key by key.
pub fn commit(text: &str, was_composing: bool, owner: CommitOwner) -> Commit {
    if text.is_empty() {
        return Commit::Discard;
    }
    let several = text.chars().nth(1).is_some();
    match owner {
        CommitOwner::Document {
            window_id,
            presentation_id,
        } if was_composing => match (window_id, presentation_id) {
            (Some(window_id), Some(presentation_id)) if window_id != 0 && presentation_id != 0 => {
                Commit::Document {
                    window_id,
                    presentation_id,
                    text: text.to_string(),
                }
            }
            _ => Commit::Discard,
        },
        CommitOwner::SubagentPeek { window_id, .. } if was_composing || several => {
            if window_id != 0 {
                Commit::SubagentPeek {
                    window_id,
                    text: text.to_string(),
                }
            } else {
                Commit::Discard
            }
        }
        CommitOwner::ActMenuBound { offer_id } if was_composing || several => {
            if offer_id != 0 {
                Commit::ActMenuFilter {
                    offer_id,
                    text: text.to_string(),
                }
            } else {
                Commit::Discard
            }
        }
        CommitOwner::Unknown if was_composing => Commit::Discard,
        CommitOwner::Document { .. } | CommitOwner::Unknown if several => {
            Commit::Ordered(text.to_string())
        }
        CommitOwner::Document { .. }
        | CommitOwner::SubagentPeek { .. }
        | CommitOwner::ActMenuBound { .. }
        | CommitOwner::Unknown
        | CommitOwner::Other => Commit::Keys(text.chars().collect()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use gdk::Key as K;
    use gdk::ModifierType as M;

    fn key(codepoint: char, modifiers: u8) -> KeyRoute {
        KeyRoute::Key {
            codepoint,
            modifiers,
        }
    }

    #[test]
    fn named_keys_carry_their_kitty_codepoint_and_every_modifier() {
        assert_eq!(route(K::Return, None, M::empty()), key('\r', 0));
        assert_eq!(route(K::KP_Enter, None, M::empty()), key('\r', 0));
        assert_eq!(route(K::Escape, None, M::empty()), key('\u{1b}', 0));
        assert_eq!(route(K::BackSpace, None, M::empty()), key('\u{7f}', 0));
        assert_eq!(
            route(K::ISO_Left_Tab, None, M::SHIFT_MASK),
            key('\t', mods::SHIFT)
        );
        assert_eq!(
            route(K::Left, None, M::ALT_MASK),
            key('\u{e006}', mods::ALT)
        );
        assert_eq!(route(K::Up, None, M::empty()), key('\u{e008}', 0));
        assert_eq!(route(K::Down, None, M::empty()), key('\u{e009}', 0));
        assert_eq!(route(K::Delete, None, M::empty()), key('\u{e020}', 0));
        assert_eq!(route(K::F12, None, M::empty()), key('\u{e01f}', 0));
    }

    #[test]
    fn control_chords_send_the_unshifted_lowercase_key_with_shift_as_a_bit() {
        assert_eq!(
            route(K::s, Some(K::s), M::CONTROL_MASK),
            key('s', mods::CTRL)
        );
        assert_eq!(
            route(K::P, Some(K::p), M::CONTROL_MASK | M::SHIFT_MASK),
            key('p', mods::CTRL | mods::SHIFT)
        );
        // ⌃⇧. arrives as ⌃> on a US layout; the physical key's unshifted symbol is sent.
        assert_eq!(
            route(K::greater, Some(K::period), M::CONTROL_MASK | M::SHIFT_MASK),
            key('.', mods::CTRL | mods::SHIFT)
        );
        assert_eq!(route(K::x, Some(K::x), M::ALT_MASK), key('x', mods::ALT));
    }

    #[test]
    fn super_is_reported_as_command() {
        assert_eq!(
            route(K::s, Some(K::s), M::SUPER_MASK),
            key('s', mods::SUPER)
        );
    }

    #[test]
    fn control_shift_c_and_v_are_the_clipboard_before_the_keymap() {
        assert_eq!(
            route(K::C, Some(K::c), M::CONTROL_MASK | M::SHIFT_MASK),
            KeyRoute::Copy
        );
        assert_eq!(
            route(K::V, Some(K::v), M::CONTROL_MASK | M::SHIFT_MASK),
            KeyRoute::Paste
        );
        // Without Shift they are ordinary chords the keymap owns.
        assert_eq!(
            route(K::c, Some(K::c), M::CONTROL_MASK),
            key('c', mods::CTRL)
        );
        assert_eq!(
            route(
                K::V,
                Some(K::v),
                M::CONTROL_MASK | M::SHIFT_MASK | M::ALT_MASK
            ),
            key('v', mods::CTRL | mods::SHIFT | mods::ALT)
        );
    }

    #[test]
    fn bare_modifiers_send_nothing() {
        assert_eq!(route(K::Shift_L, None, M::SHIFT_MASK), KeyRoute::Ignore);
        assert_eq!(route(K::Control_R, None, M::CONTROL_MASK), KeyRoute::Ignore);
    }

    #[test]
    fn typed_text_is_keys_and_composed_text_goes_to_its_document() {
        let doc = CommitOwner::Document {
            window_id: Some(3),
            presentation_id: Some(9),
        };
        assert_eq!(commit("a", false, doc), Commit::Keys(vec!['a']));
        assert_eq!(commit("é", false, doc), Commit::Keys(vec!['é']));
        assert_eq!(commit("ab", false, doc), Commit::Ordered("ab".into()));
        assert_eq!(
            commit("猫", true, doc),
            Commit::Document {
                window_id: 3,
                presentation_id: 9,
                text: "猫".into()
            }
        );
        let unpresented = CommitOwner::Document {
            window_id: Some(3),
            presentation_id: None,
        };
        assert_eq!(commit("猫", true, unpresented), Commit::Discard);
        assert_eq!(commit("猫", true, CommitOwner::Unknown), Commit::Discard);
        assert_eq!(
            commit("ab", false, CommitOwner::Unknown),
            Commit::Ordered("ab".into())
        );
        assert_eq!(
            commit("ab", true, CommitOwner::Other),
            Commit::Keys(vec!['a', 'b'])
        );
        let peek = CommitOwner::SubagentPeek {
            window_id: 4,
            token_hash: 99,
        };
        assert_eq!(commit("a", false, peek), Commit::Keys(vec!['a']));
        assert_eq!(
            commit("é", true, peek),
            Commit::SubagentPeek {
                window_id: 4,
                text: "é".into()
            }
        );
        assert_eq!(
            commit("ab", false, peek),
            Commit::SubagentPeek {
                window_id: 4,
                text: "ab".into()
            }
        );
        assert_eq!(
            commit(
                "é",
                true,
                CommitOwner::SubagentPeek {
                    window_id: 0,
                    token_hash: 99
                }
            ),
            Commit::Discard
        );
        let bound_menu = CommitOwner::ActMenuBound { offer_id: 42 };
        assert_eq!(commit("y", false, bound_menu), Commit::Keys(vec!['y']));
        assert_eq!(
            commit("é", true, bound_menu),
            Commit::ActMenuFilter {
                offer_id: 42,
                text: "é".into()
            }
        );
        assert_eq!(
            commit("ren", false, bound_menu),
            Commit::ActMenuFilter {
                offer_id: 42,
                text: "ren".into()
            }
        );
        assert_eq!(
            commit("é", true, CommitOwner::ActMenuBound { offer_id: 0 }),
            Commit::Discard
        );
    }

    #[test]
    fn home_composer_editor_chord_routes_registered_command_chords_and_leaves_editing_to_text_view()
    {
        for (k, unshifted, state, expected) in [
            (
                K::N,
                Some(K::n),
                M::CONTROL_MASK | M::SHIFT_MASK,
                Some(('n', mods::CTRL | mods::SHIFT)),
            ),
            (K::p, Some(K::p), M::CONTROL_MASK, Some(('p', mods::CTRL))),
            (
                K::P,
                Some(K::p),
                M::CONTROL_MASK | M::SHIFT_MASK,
                Some(('p', mods::CTRL | mods::SHIFT)),
            ),
            (K::n, Some(K::n), M::CONTROL_MASK, Some(('n', mods::CTRL))),
            (K::b, Some(K::b), M::CONTROL_MASK, Some(('b', mods::CTRL))),
            (
                K::R,
                Some(K::r),
                M::CONTROL_MASK | M::SHIFT_MASK,
                Some(('r', mods::CTRL | mods::SHIFT)),
            ),
            (K::s, Some(K::s), M::CONTROL_MASK, Some(('s', mods::CTRL))),
            (K::q, Some(K::q), M::CONTROL_MASK, Some(('q', mods::CTRL))),
            (K::s, Some(K::s), M::SUPER_MASK, Some(('s', mods::SUPER))),
            (
                K::period,
                Some(K::period),
                M::SUPER_MASK,
                Some(('.', mods::SUPER)),
            ),
            (K::p, Some(K::p), M::SUPER_MASK, None),
            // Text editing, clipboard, undo, and IM shortcuts stay in the GtkTextView.
            (K::c, Some(K::c), M::CONTROL_MASK, None),
            (K::v, Some(K::v), M::CONTROL_MASK, None),
            (K::x, Some(K::x), M::CONTROL_MASK, None),
            (K::a, Some(K::a), M::CONTROL_MASK, None),
            (K::z, Some(K::z), M::CONTROL_MASK, None),
            (K::Z, Some(K::z), M::CONTROL_MASK | M::SHIFT_MASK, None),
            (K::y, Some(K::y), M::CONTROL_MASK, None),
            (K::U, Some(K::u), M::CONTROL_MASK | M::SHIFT_MASK, None),
            (K::E, Some(K::e), M::CONTROL_MASK | M::SHIFT_MASK, None),
            (K::space, Some(K::space), M::CONTROL_MASK, None),
            (K::C, Some(K::c), M::CONTROL_MASK | M::SHIFT_MASK, None),
            (K::V, Some(K::v), M::CONTROL_MASK | M::SHIFT_MASK, None),
            (K::a, Some(K::a), M::empty(), None),
            (K::Return, None, M::empty(), None),
        ] {
            assert_eq!(
                home_composer_editor_chord(route(k, unshifted, state)),
                expected,
                "unexpected chord decision for {k:?} ({state:?})"
            );
        }
    }
}
