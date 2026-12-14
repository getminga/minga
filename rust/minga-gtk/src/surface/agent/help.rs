//! Agent keyboard shortcuts help sheet (`gui_agent_help`, 0xAB; `AgentHelpView.swift`, `docs/design/anatomy.md` "Conversation and composer").
//!
//! Independent overlay over the editor body (`SurfaceKind::AgentHelp`), showing binding groups and monospaced key hints with a close button (`agent_dismiss_help`).

use std::cell::RefCell;

use gtk::pango;
use gtk::prelude::*;
use gtk4 as gtk;
use minga_wire::hand::gui_agent_help::{GuiAgentHelp, HelpGroup};
use minga_wire::outbound::GuiAction;

use super::pane_label::clear_box;
use super::queue::{QueueIcon, build_queue_icon};
use crate::editor::columns::checked_text;
use crate::style::metrics;
use crate::surface::{IntentSink, Presented, Surface, SurfaceKind};

/// Native GTK4 Agent Help Sheet (`SurfaceKind::AgentHelp`).
pub struct AgentHelpSurface {
    root: gtk::Box,
    body_box: gtk::Box,
    scroller: gtk::ScrolledWindow,
    last_help: RefCell<Option<GuiAgentHelp>>,
}

impl AgentHelpSurface {
    pub fn new(sink: IntentSink) -> AgentHelpSurface {
        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(0)
            .hexpand(true)
            .vexpand(true)
            .visible(false)
            .can_target(false)
            .css_classes(["minga-agent-help-overlay"])
            .build();

        let card = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::LG as i32)
            .hexpand(true)
            .vexpand(true)
            .margin_top(metrics::spacing::XS as i32)
            .margin_bottom(metrics::spacing::XS as i32)
            .margin_start(metrics::spacing::XS as i32)
            .margin_end(metrics::spacing::XS as i32)
            .css_classes(["minga-agent-help-card"])
            .build();
        card.update_property(&[gtk::accessible::Property::Label("Agent help")]);

        // Header: "Keyboard Shortcuts" + Close button
        let header = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::XS as i32)
            .margin_top(metrics::spacing::LG as i32)
            .margin_start(metrics::spacing::LG as i32)
            .margin_end(metrics::spacing::LG as i32)
            .css_classes(["minga-agent-help-header"])
            .build();

        let title_lbl = gtk::Label::builder()
            .label("Keyboard Shortcuts")
            .xalign(0.0)
            .hexpand(true)
            .single_line_mode(true)
            .ellipsize(pango::EllipsizeMode::End)
            .accessible_role(gtk::AccessibleRole::Heading)
            .css_classes([
                "minga-text-title",
                "minga-semibold",
                "minga-agent-help-title",
            ])
            .build();
        header.append(&title_lbl);

        let close_btn = gtk::Button::builder()
            .child(&build_queue_icon(
                QueueIcon::Xmark,
                12,
                &["minga-agent-help-close-ink"],
            ))
            .focus_on_click(false)
            .can_focus(false)
            .css_classes(["minga-agent-help-close-btn"])
            .build();
        close_btn.set_cursor_from_name(Some("pointer"));
        close_btn.set_tooltip_text(Some("Close Help"));
        close_btn.update_property(&[gtk::accessible::Property::Label("Close Help")]);
        close_btn.connect_clicked(move |_| {
            sink.action(GuiAction::ExecuteCommand {
                name: b"agent_dismiss_help".to_vec(),
            });
        });
        header.append(&close_btn);
        card.append(&header);

        let body_box = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(metrics::spacing::XL as i32)
            .hexpand(true)
            .margin_top(metrics::spacing::LG as i32)
            .margin_bottom(metrics::spacing::LG as i32)
            .margin_start(metrics::spacing::LG as i32)
            .margin_end(metrics::spacing::LG as i32)
            .css_classes(["minga-agent-help-body"])
            .build();

        let scroller = gtk::ScrolledWindow::builder()
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .hexpand(true)
            .vexpand(true)
            .child(&body_box)
            .build();
        card.append(&scroller);
        root.append(&card);

        AgentHelpSurface {
            root,
            body_box,
            scroller,
            last_help: RefCell::new(None),
        }
    }

    pub fn is_open(&self) -> bool {
        self.root.is_visible()
    }

    pub fn scroll_adjustment(&self) -> gtk::Adjustment {
        self.scroller.vadjustment()
    }

    pub fn present_help(&self, help: Option<&GuiAgentHelp>) {
        let Some(GuiAgentHelp::Visible(groups)) = help else {
            if self.root.is_visible() {
                self.root.set_visible(false);
                self.root.set_can_target(false);
                *self.last_help.borrow_mut() = None;
                clear_box(&self.body_box);
            }
            return;
        };

        let next = GuiAgentHelp::Visible(groups.clone());
        if self.last_help.borrow().as_ref() == Some(&next) {
            if !self.root.is_visible() {
                self.root.set_can_target(true);
                self.root.set_visible(true);
            }
            return;
        }
        *self.last_help.borrow_mut() = Some(next);

        clear_box(&self.body_box);
        let key_size = gtk::SizeGroup::new(gtk::SizeGroupMode::Horizontal);
        if groups.len() > 1 {
            let grid = gtk::Grid::builder()
                .column_spacing(metrics::spacing::XXL as i32)
                .row_spacing(metrics::spacing::LG as i32)
                .column_homogeneous(true)
                .hexpand(true)
                .build();
            for (idx, group) in groups.iter().enumerate() {
                let col = (idx % 2) as i32;
                let row = (idx / 2) as i32;
                grid.attach(&build_help_group(group, &key_size), col, row, 1, 1);
            }
            self.body_box.append(&grid);
        } else {
            for group in groups {
                self.body_box.append(&build_help_group(group, &key_size));
            }
        }

        // Reset scroll to top on newly opened/updated help sheet.
        self.scroller.vadjustment().set_value(0.0);
        self.root.set_can_target(true);
        self.root.set_visible(true);
    }
}

impl Surface for AgentHelpSurface {
    fn kind(&self) -> SurfaceKind {
        SurfaceKind::AgentHelp
    }

    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn present(&self, model: Presented<'_>) {
        if model.chrome.is_open(SurfaceKind::AgentHelp) {
            self.present_help(model.chrome.agent_help());
        } else {
            self.present_help(None);
        }
    }
}

fn build_help_group(group: &HelpGroup, key_size: &gtk::SizeGroup) -> gtk::Box {
    let vbox = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(metrics::spacing::SM as i32)
        .hexpand(true)
        .css_classes(["minga-agent-help-group"])
        .build();

    let title_text = checked_text(&group.title);
    let heading = gtk::Label::builder()
        .label(title_text.as_ref())
        .xalign(0.0)
        .wrap(true)
        .wrap_mode(pango::WrapMode::WordChar)
        .accessible_role(gtk::AccessibleRole::Heading)
        .css_classes([
            "minga-text-emphasis",
            "minga-semibold",
            "minga-agent-help-group-title",
        ])
        .build();
    vbox.append(&heading);

    for binding in &group.bindings {
        let key_text = checked_text(&binding.key);
        let desc_text = checked_text(&binding.description);

        let row = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(metrics::spacing::MD as i32)
            .hexpand(true)
            .css_classes(["minga-agent-help-row"])
            .build();
        row.update_property(&[gtk::accessible::Property::Label(&format!(
            "{key_text}: {desc_text}"
        ))]);

        let key_lbl = gtk::Label::builder()
            .label(key_text.as_ref())
            .xalign(0.0)
            .valign(gtk::Align::Start)
            .single_line_mode(true)
            .css_classes([
                "minga-text-body",
                "minga-semibold",
                "monospace",
                "minga-agent-help-key",
            ])
            .build();
        key_size.add_widget(&key_lbl);
        row.append(&key_lbl);

        let desc_lbl = gtk::Label::builder()
            .label(desc_text.as_ref())
            .xalign(0.0)
            .valign(gtk::Align::Start)
            .hexpand(true)
            .wrap(true)
            .wrap_mode(pango::WrapMode::WordChar)
            .css_classes(["minga-text-emphasis", "minga-agent-help-desc"])
            .build();
        row.append(&desc_lbl);

        vbox.append(&row);
    }

    vbox
}
