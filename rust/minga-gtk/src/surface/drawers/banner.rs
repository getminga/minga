use std::cell::RefCell;
use std::rc::Rc;

use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::generated::enums::StructuredListSurface;
use minga_wire::generated::messages::GuiStructuredList;
use minga_wire::outbound::GuiAction;

use super::{IntentSink, Presented, RowViewState, safe_text, spacing};
use crate::surface::{LeadingSidebarSlot, active_leading_sidebar};

/// The active sidebar's peek notice belongs to the conversation it describes, not its list.
pub(in crate::surface) fn conversation_banner(model: Presented<'_>) -> Option<&GuiStructuredList> {
    let chat = model.committed.conversation().chat();
    if !chat.visible || chat.prompt_presentation != 0 || chat.input_focused {
        return None;
    }
    let Some(LeadingSidebarSlot::ExtensionSidebar(instance)) = active_leading_sidebar(model.chrome)
    else {
        return None;
    };
    model
        .chrome
        .structured_lists_for(StructuredListSurface::ExtensionSidebar)
        .find(|list| {
            list.drawer.instance_id == instance
                && list.drawer.banner.id != 0
                && list.drawer.banner.action_id == b"switch_project"
        })
        .map(|list| &list.drawer)
}

type BannerTarget = (u8, u64, Vec<u8>);

pub(in crate::surface) struct ListBanner {
    pub(in crate::surface) button: gtk::Button,
    message: gtk::Label,
    action_label: gtk::Label,
    target: Rc<RefCell<Option<BannerTarget>>>,
}

impl ListBanner {
    pub(in crate::surface) fn new(sink: IntentSink, wrap: bool) -> Self {
        let message = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .wrap(wrap)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .ellipsize(if wrap {
                gtk::pango::EllipsizeMode::None
            } else {
                gtk::pango::EllipsizeMode::End
            })
            .build();
        let action_label = gtk::Label::builder()
            .css_classes(["minga-structured-list-banner-action"])
            .build();
        let row = gtk::Box::new(gtk::Orientation::Horizontal, spacing::SM as i32);
        row.append(&message);
        row.append(&action_label);
        let button = gtk::Button::builder()
            .child(&row)
            .visible(false)
            .focus_on_click(false)
            .css_classes(["minga-structured-list-banner"])
            .build();
        let target = Rc::new(RefCell::new(None::<BannerTarget>));
        let installed = Rc::clone(&target);
        button.connect_clicked(move |_| {
            if let Some((surface_id, offer, action_id)) = installed.borrow().clone() {
                sink.action(GuiAction::SurfaceAction {
                    surface_id,
                    offer,
                    action_id,
                    row_id: 0,
                });
            }
        });
        Self {
            button,
            message,
            action_label,
            target,
        }
    }

    pub(in crate::surface) fn present(&self, drawer: Option<&GuiStructuredList>) {
        let drawer = drawer.filter(|drawer| drawer.offer != 0 && drawer.banner.id != 0);
        let mut target = self.target.borrow_mut();
        if let Some(drawer) = drawer {
            let banner = &drawer.banner;
            self.message.set_label(safe_text(&banner.message).as_ref());
            self.action_label
                .set_label(safe_text(&banner.action_label).as_ref());
            let surface = drawer.surface_id.to_wire();
            if banner.action_id.is_empty()
                || banner.action_id.len() > u8::MAX as usize
                || !RowViewState::from_drawer(drawer).allows_hits
            {
                *target = None;
            } else if !target.as_ref().is_some_and(|(s, offer, action)| {
                (*s, *offer, action) == (surface, drawer.offer, &banner.action_id)
            }) {
                *target = Some((surface, drawer.offer, banner.action_id.clone()));
            }
        } else {
            *target = None;
        }
        self.button.set_focusable(target.is_some());
        self.button.set_visible(drawer.is_some());
    }
}
