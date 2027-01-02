//! Window-level focus transitions across overlays, modals, Home composer, agent composer, and editor views.

use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::generated::enums::{PopoverCardSurface, StructuredListSurface};
use minga_wire::outbound::SpaceLeaderGesture;

use crate::shell::chrome::Chrome;
use crate::shell::intents::{ExtensionFocusClass, IntentSink};

#[derive(PartialEq, Eq)]
pub struct LocalExtensionFocus {
    pub class: ExtensionFocusClass,
    pub offer: u64,
    pub root: gtk::Widget,
}

/// One ordered focus stream and Escape result for the window. Moving within a
/// root keeps its occurrence; moving away, renewing the offer or replacing the
/// root invalidates the outstanding Escape.
#[derive(Default)]
pub struct ExtensionFocusStream {
    local: Option<LocalExtensionFocus>,
    reported: Option<(ExtensionFocusClass, u64)>,
    escape: Option<u32>,
    space: Option<SpacePress>,
}

struct SpacePress {
    keycode: u32,
    phase: SpacePhase,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum SpacePhase {
    Outside,
    Modified,
    Pending,
    Repeating,
    Spent,
}

impl ExtensionFocusStream {
    pub fn observe(&mut self, local: Option<LocalExtensionFocus>, sink: &IntentSink) {
        let target = local.as_ref().map(|focus| (focus.class, focus.offer));
        if self.local != local {
            self.retire_space(sink);
            self.escape = None;
            self.local = local;
            // A different local root holding the same offer is a new occurrence.
            if target.is_some()
                && target == self.reported
                && let Some((class, offer)) = self.reported
                && sink.extension_focus(class, offer, false)
            {
                self.reported = None;
            }
        }
        if target != self.reported
            && let Some((class, offer)) = target.or(self.reported)
            && sink.extension_focus(class, offer, target.is_some())
        {
            self.reported = target;
        }
    }

    pub fn has_local_focus(&self) -> bool {
        self.local.is_some()
    }

    /// Reset wire authority without forgetting a physical key whose release
    /// can arrive on the new connection.
    pub fn reset_connection(&mut self) {
        let space = self.space.take().map(|press| SpacePress {
            phase: SpacePhase::Spent,
            ..press
        });
        *self = Self {
            space,
            ..Self::default()
        };
    }

    /// Track Space even when GTK handles it natively: repeats from a key that
    /// began outside the rail must not start a new rail gesture.
    pub fn space_down(
        &mut self,
        sink: &IntentSink,
        keycode: u32,
        is_space: bool,
        modifiers: u8,
    ) -> bool {
        let rail = self
            .local
            .as_ref()
            .filter(|focus| focus.class == ExtensionFocusClass::Rail);
        if let Some(press) = &mut self.space {
            if press.keycode != keycode {
                return is_space && rail.is_some();
            }
            return match press.phase {
                SpacePhase::Outside => false,
                SpacePhase::Modified => {
                    if modifiers != 0 {
                        self.send_key(sink, ' ', modifiers);
                    }
                    true
                }
                SpacePhase::Pending => {
                    sink.space_leader_gesture(SpaceLeaderGesture::RepeatInitial);
                    press.phase = SpacePhase::Repeating;
                    true
                }
                SpacePhase::Repeating => {
                    sink.space_leader_gesture(SpaceLeaderGesture::RepeatNext);
                    true
                }
                SpacePhase::Spent => true,
            };
        }
        if !is_space {
            return false;
        }
        let captured = rail.is_some();
        let phase = if !captured {
            SpacePhase::Outside
        } else if modifiers != 0 {
            // Preserve Shift even though ordinary printable-key translation
            // normalizes it. A declared Shift+Space is not a bare Space.
            self.send_key(sink, ' ', modifiers);
            SpacePhase::Modified
        } else if rail.is_some_and(|focus| self.reported == Some((focus.class, focus.offer)))
            && sink.space_leader_gesture(SpaceLeaderGesture::Begin)
        {
            SpacePhase::Pending
        } else {
            // Never fall back to raw Space on a rail whose observation or
            // begin did not reach the ordered writer.
            SpacePhase::Spent
        };
        self.space = Some(SpacePress { keycode, phase });
        captured
    }

    pub fn tracks_space_key(&self, keycode: u32) -> bool {
        self.space
            .as_ref()
            .is_some_and(|press| press.keycode == keycode)
    }

    pub fn space_up(&mut self, sink: &IntentSink, keycode: u32) -> bool {
        if self
            .space
            .as_ref()
            .is_none_or(|press| press.keycode != keycode)
        {
            return false;
        }
        match self.space.take().map(|press| press.phase) {
            Some(SpacePhase::Pending) => {
                sink.space_leader_gesture(SpaceLeaderGesture::Tap);
            }
            Some(SpacePhase::Repeating) => {
                sink.space_leader_gesture(SpaceLeaderGesture::Cancel);
            }
            Some(SpacePhase::Modified | SpacePhase::Spent) => {}
            Some(SpacePhase::Outside) | None => return false,
        }
        true
    }

    pub fn space_gesture_active(&self) -> bool {
        self.space
            .as_ref()
            .is_some_and(|press| matches!(press.phase, SpacePhase::Pending | SpacePhase::Repeating))
    }

    /// A key following repeated Space is ordinary input, not another chord.
    pub fn send_space_chord_key(&mut self, sink: &IntentSink, codepoint: char, modifiers: u8) {
        let Some(press) = self.space.as_mut() else {
            return;
        };
        let phase = std::mem::replace(&mut press.phase, SpacePhase::Spent);
        match phase {
            SpacePhase::Pending => {
                sink.space_leader_gesture(SpaceLeaderGesture::Chord {
                    codepoint,
                    modifiers,
                });
            }
            SpacePhase::Repeating => self.send_key(sink, codepoint, modifiers),
            SpacePhase::Outside | SpacePhase::Modified | SpacePhase::Spent => {}
        }
    }

    pub fn cancel_space(&mut self, sink: &IntentSink) {
        if self.space_gesture_active() {
            self.retire_space(sink);
        }
    }

    /// Keep a cancelled key spent until its matching physical release. In
    /// particular a repeat after refocusing a window is not a new press.
    pub fn retire_space(&mut self, sink: &IntentSink) {
        if let Some(press) = &mut self.space {
            if matches!(press.phase, SpacePhase::Pending | SpacePhase::Repeating) {
                sink.space_leader_gesture(SpaceLeaderGesture::Cancel);
            }
            press.phase = SpacePhase::Spent;
        }
    }

    pub fn send_key(&mut self, sink: &IntentSink, codepoint: char, modifiers: u8) {
        if self
            .local
            .as_ref()
            .is_some_and(|focus| self.reported == Some((focus.class, focus.offer)))
            && let Some(sequence) = sink.sequenced_key(codepoint, modifiers)
            && codepoint == '\x1b'
            && modifiers == 0
        {
            self.escape = Some(sequence);
        }
    }

    /// Only call for an applied frame, after sampling its native presentation.
    pub fn settle_escape(&mut self, chrome: &Chrome) -> bool {
        let (Some(sequence), Some(focus)) = (self.escape, &self.local) else {
            return false;
        };
        let echo = chrome.last_input_seq();
        if echo == 0 || echo.wrapping_sub(sequence) >= 0x8000_0000 {
            return false;
        }
        let released = match focus.class {
            ExtensionFocusClass::Card => chrome
                .popover_cards_for(PopoverCardSurface::ExtensionPanel)
                .any(|card| {
                    card.visible() && card.card.offer == focus.offer && card.card.focused == 0
                }),
            ExtensionFocusClass::Rail => chrome
                .structured_lists_for(StructuredListSurface::ExtensionSidebar)
                .any(|rail| {
                    rail.visible() && rail.drawer.offer == focus.offer && rail.drawer.focused == 0
                }),
        };
        if released {
            self.escape = None;
        }
        released
    }
}

use crate::surface::Surface;
use crate::surface::new_project_modal::NewProjectModal;
use crate::surface::onboarding::OnboardingSurface;
use crate::surface::panels::{CommittedRailFocus, Panel};
use crate::surface::picker::Picker;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PickerFocusTransition {
    GrabQuery,
    RestoreHomeComposer,
    RestoreComposer,
    RestoreEditor,
    ReleaseQuery,
    Unchanged,
}

pub fn picker_focus_transition(
    picker_owns_focus: bool,
    picker_had_focus: bool,
    home_composer_wants_focus: bool,
    composer_focused: bool,
    focus_surface: Option<u8>,
) -> PickerFocusTransition {
    if picker_owns_focus {
        PickerFocusTransition::GrabQuery
    } else if !picker_had_focus {
        PickerFocusTransition::Unchanged
    } else if home_composer_wants_focus {
        PickerFocusTransition::RestoreHomeComposer
    } else if composer_focused {
        PickerFocusTransition::RestoreComposer
    } else if focus_surface.is_none_or(|s| s == 0) {
        PickerFocusTransition::RestoreEditor
    } else {
        PickerFocusTransition::ReleaseQuery
    }
}

pub fn restore_primary_focus(
    picker_owns_focus: bool,
    picker: &Picker,
    new_project_modal: &NewProjectModal,
    home_panel: Option<&Panel>,
    agent_composer_focused: bool,
    focus_agent_composer: impl FnOnce(),
    focus_editor: impl FnOnce(),
) {
    if picker_owns_focus {
        picker.grab_query_focus();
    } else if new_project_modal.owns_input() {
        new_project_modal.grab_entry_focus();
    } else if let Some(panel) = home_panel.filter(|p| p.home_composer_wants_focus()) {
        panel.grab_home_composer_focus();
    } else if agent_composer_focused {
        focus_agent_composer();
    } else {
        focus_editor();
    }
}

pub struct PostPresentFocus<'a> {
    pub picker_owns_focus: bool,
    pub picker_had_focus: bool,
    pub modal_was_open: bool,
    pub resync_retry_has_focus: bool,
    pub focus_surface: Option<u8>,
    pub agent_composer_focused: bool,
    pub rail_request: Option<(&'a Panel, CommittedRailFocus)>,
    pub picker: &'a Picker,
    pub new_project_modal: &'a NewProjectModal,
    pub onboarding: &'a OnboardingSurface,
    pub home_panel: Option<&'a Panel>,
}

pub fn reconcile_post_present_focus(
    ctx: PostPresentFocus<'_>,
    focus_agent_composer: impl FnOnce(),
    focus_editor: impl FnOnce(),
) {
    let home_wants_focus = ctx
        .home_panel
        .is_some_and(|panel| panel.home_composer_wants_focus());
    if !ctx.picker_owns_focus
        && !ctx.resync_retry_has_focus
        && !ctx.new_project_modal.owns_input()
        && !ctx.onboarding.owns_input()
        && !home_wants_focus
        && !ctx.agent_composer_focused
        && let Some((panel, target)) = ctx.rail_request
        && panel.focus_committed_rail(target)
    {
        return;
    }
    let mut focus_agent = Some(focus_agent_composer);
    let mut focus_ed = Some(focus_editor);
    match picker_focus_transition(
        ctx.picker_owns_focus,
        ctx.picker_had_focus,
        home_wants_focus,
        ctx.agent_composer_focused,
        ctx.focus_surface,
    ) {
        PickerFocusTransition::GrabQuery => {
            if !ctx.resync_retry_has_focus {
                ctx.picker.grab_query_focus();
            }
        }
        PickerFocusTransition::RestoreHomeComposer => {
            if !ctx.resync_retry_has_focus
                && !ctx.new_project_modal.owns_input()
                && !ctx.onboarding.owns_input()
                && let Some(panel) = ctx.home_panel
            {
                panel.grab_home_composer_focus();
            }
        }
        PickerFocusTransition::RestoreComposer => {
            if !ctx.resync_retry_has_focus
                && !ctx.new_project_modal.owns_input()
                && !ctx.onboarding.owns_input()
                && let Some(f) = focus_agent.take()
            {
                f();
            }
        }
        PickerFocusTransition::RestoreEditor => {
            if !ctx.resync_retry_has_focus
                && !ctx.new_project_modal.owns_input()
                && !ctx.onboarding.owns_input()
                && let Some(f) = focus_ed.take()
            {
                f();
            }
        }
        PickerFocusTransition::ReleaseQuery => {
            if ctx.picker.query_has_focus()
                && let Some(root) = ctx.picker.widget().root()
            {
                root.set_focus(None::<&gtk::Widget>);
            }
        }
        PickerFocusTransition::Unchanged => {}
    }
    if ctx.modal_was_open
        && !ctx.new_project_modal.owns_input()
        && !ctx.onboarding.owns_input()
        && !ctx.picker_owns_focus
        && !ctx.resync_retry_has_focus
    {
        if let (Some(fa), Some(fe)) = (focus_agent.take(), focus_ed.take()) {
            restore_primary_focus(
                ctx.picker_owns_focus,
                ctx.picker,
                ctx.new_project_modal,
                ctx.home_panel,
                ctx.agent_composer_focused,
                fa,
                fe,
            );
        } else if let Some(panel) = ctx.home_panel.filter(|p| p.home_composer_wants_focus()) {
            panel.grab_home_composer_focus();
        }
    } else if ctx.new_project_modal.owns_input()
        && !ctx.new_project_modal.is_submitting()
        && !ctx.new_project_modal.focus_inside()
        && !ctx.onboarding.owns_input()
        && !ctx.picker_owns_focus
        && !ctx.resync_retry_has_focus
    {
        ctx.new_project_modal.grab_entry_focus();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn picker_focus_transition_restores_underlying_surface_when_picker_loses_ownership() {
        assert_eq!(
            picker_focus_transition(true, false, false, false, Some(8)),
            PickerFocusTransition::GrabQuery
        );
        assert_eq!(
            picker_focus_transition(false, false, false, false, Some(0)),
            PickerFocusTransition::Unchanged
        );
        assert_eq!(
            picker_focus_transition(false, true, true, false, Some(0)),
            PickerFocusTransition::RestoreHomeComposer
        );
        assert_eq!(
            picker_focus_transition(false, true, false, true, Some(2)),
            PickerFocusTransition::RestoreComposer
        );
        assert_eq!(
            picker_focus_transition(false, true, false, false, Some(0)),
            PickerFocusTransition::RestoreEditor
        );
        assert_eq!(
            picker_focus_transition(false, true, false, false, None),
            PickerFocusTransition::RestoreEditor
        );
        assert_eq!(
            picker_focus_transition(false, true, false, false, Some(16)),
            PickerFocusTransition::ReleaseQuery
        );
    }
}
