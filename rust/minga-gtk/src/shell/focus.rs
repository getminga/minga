//! Window-level focus transitions across overlays, modals, Home composer, agent composer, and editor views.

use gtk::prelude::*;
use gtk4 as gtk;

use crate::surface::Surface;
use crate::surface::new_project_modal::NewProjectModal;
use crate::surface::onboarding::OnboardingSurface;
use crate::surface::panels::Panel;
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
