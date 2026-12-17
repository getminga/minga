//! Where the in-app notification stack goes and how each card is laid out, kept free of GTK so the rules are tested on their own (`docs/design/anatomy.md`, "Error card"; `docs/design/surfaces.md`, "Errors and notices").

/// Flags bit 0: the card shows ✕.
pub const DISMISSIBLE: u8 = 0x01;
/// Flags bit 1: the card draws its actions as button chips with short keys and has no Messages action (`docs/GUI_PROTOCOL.md`, `gui_notifications`).
pub const CHIP_ACTIONS: u8 = 0x02;
/// The action id that opens Messages on the card's entry.
pub const MESSAGES_ACTION: &[u8] = b"messages";
/// The editor command that opens Messages on the newest card's entry (`SPC b m`), which macOS also sends for a click on a chip card.
pub const VIEW_MESSAGES_COMMAND: &[u8] = b"view_messages";

/// The fixed sizes the stack is placed with, in logical pixels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StackMetrics {
    /// The card width.
    pub card_width: i32,
    /// The gap from the window's trailing edge.
    pub inset: i32,
    /// The gap above the modeline or an open bottom drawer.
    pub gap: i32,
    /// The tallest the stack grows before it scrolls.
    pub max_height: i32,
}

/// The stack's rectangle inside the editor pane.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StackFrame {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

/// The stack's width in a pane `pane_width` wide: the card width, narrowed to leave the inset on both sides.
pub fn stack_width(pane_width: i32, metrics: StackMetrics) -> i32 {
    (pane_width - 2 * metrics.inset).clamp(0, metrics.card_width)
}

/// Places a stack whose natural height is `natural_height` at the trailing edge of the editor pane, `gap` above whatever ends the pane's free area.
///
/// The pane already ends at the top of a split bottom drawer (the tasks, output and install output drawers) and of the modeline, so those need nothing here. `overlay_drawer_top` is the top of the highest drawer drawn over the pane instead, if one is showing. The stack never grows taller than the room above that edge or `max_height`, and it scrolls past either.
pub fn stack_frame(
    pane_width: i32,
    pane_height: i32,
    overlay_drawer_top: Option<i32>,
    natural_height: i32,
    metrics: StackMetrics,
) -> StackFrame {
    let width = stack_width(pane_width, metrics);
    let free_bottom = overlay_drawer_top.map_or(pane_height, |top| top.min(pane_height));
    let bottom = (free_bottom - metrics.gap).max(0);
    let height = natural_height.clamp(0, bottom.min(metrics.max_height));
    StackFrame {
        x: (pane_width - metrics.inset - width).max(0),
        y: bottom - height,
        width,
        height,
    }
}

/// How a card's actions are drawn.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Footer {
    /// No actions.
    None,
    /// Buttons that wrap under the body, each with its key beside its label (the older layout).
    Flow,
    /// A footer row under a rule, right-aligned button chips each with its key in a keycap (the error card anatomy).
    Chips,
}

/// What a click on the body of a card asks the editor for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CardClick {
    /// Nothing: the card does not open Messages.
    None,
    /// The card's own Messages action, the same request as its Messages button.
    MessagesAction,
    /// The editor command with this name. A chip card has no Messages action on the wire, and the BEAM ignores an action a card does not carry, so its click runs `view_messages` as on macOS.
    Command(&'static [u8]),
}

/// The parts a card shows, from its flags and actions.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CardShape {
    /// The source and time line under the title.
    pub metadata: bool,
    /// The body sits in the title's column, as the reason line under it, rather than full width under the header.
    pub body_beside_title: bool,
    pub footer: Footer,
    /// What a click on the card asks for.
    pub click: CardClick,
    pub dismissible: bool,
}

/// The shape of a card with `flags` and actions with the given ids.
///
/// A chip card has no source and time line and no Messages action, but a click on it still opens Messages, as on macOS. An older card opens Messages only through its Messages action.
pub fn card_shape<'a>(flags: u8, action_ids: impl IntoIterator<Item = &'a [u8]>) -> CardShape {
    let chips = flags & CHIP_ACTIONS != 0;
    let mut any_action = false;
    let mut has_messages = false;
    for id in action_ids {
        any_action = true;
        has_messages |= id == MESSAGES_ACTION;
    }
    let footer = match (any_action, chips) {
        (false, _) => Footer::None,
        (true, true) => Footer::Chips,
        (true, false) => Footer::Flow,
    };
    CardShape {
        metadata: !chips,
        body_beside_title: chips,
        footer,
        click: match (has_messages, chips) {
            (true, _) => CardClick::MessagesAction,
            (false, true) => CardClick::Command(VIEW_MESSAGES_COMMAND),
            (false, false) => CardClick::None,
        },
        dismissible: flags & DISMISSIBLE != 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const METRICS: StackMetrics = StackMetrics {
        card_width: 360,
        inset: 16,
        gap: 8,
        max_height: 440,
    };

    #[test]
    fn the_stack_sits_at_the_trailing_edge_a_gap_above_the_end_of_the_pane() {
        // An open install output drawer is a split drawer: the pane already ends at its top, so the card's bottom edge
        // is the gap above the drawer and the drawer's footer (r retry, q close) stays clear of the card.
        let frame = stack_frame(1000, 500, None, 120, METRICS);
        assert_eq!(
            frame,
            StackFrame {
                x: 1000 - 16 - 360,
                y: 500 - 8 - 120,
                width: 360,
                height: 120,
            }
        );
        assert!(frame.y + frame.height <= 500 - METRICS.gap);
    }

    #[test]
    fn the_stack_sits_above_a_drawer_drawn_over_the_pane() {
        let frame = stack_frame(1000, 500, Some(300), 120, METRICS);
        assert_eq!(frame.y + frame.height, 300 - 8);
        assert_eq!(frame.height, 120);
    }

    #[test]
    fn a_drawer_reported_below_the_pane_does_not_move_the_stack() {
        assert_eq!(
            stack_frame(1000, 500, Some(640), 120, METRICS),
            stack_frame(1000, 500, None, 120, METRICS)
        );
    }

    #[test]
    fn a_narrow_pane_narrows_the_card_and_keeps_both_insets() {
        let frame = stack_frame(300, 500, None, 120, METRICS);
        assert_eq!(frame.width, 300 - 2 * 16);
        assert_eq!(frame.x, 16);
        assert_eq!(stack_width(20, METRICS), 0);
    }

    #[test]
    fn a_tall_stack_is_held_to_the_room_above_the_edge_and_the_maximum() {
        let short = stack_frame(1000, 200, None, 900, METRICS);
        assert_eq!((short.y, short.height), (0, 200 - 8));

        let tall = stack_frame(1000, 2000, None, 900, METRICS);
        assert_eq!(tall.height, 440);
        assert_eq!(tall.y + tall.height, 2000 - 8);

        let squeezed = stack_frame(1000, 500, Some(4), 120, METRICS);
        assert_eq!((squeezed.y, squeezed.height), (0, 0));
    }

    #[test]
    fn a_chip_card_shows_chips_and_its_reason_under_the_title_and_opens_messages_on_click() {
        let shape = card_shape(DISMISSIBLE | CHIP_ACTIONS, [&b"retry"[..], &b"output"[..]]);
        assert_eq!(
            shape,
            CardShape {
                metadata: false,
                body_beside_title: true,
                footer: Footer::Chips,
                click: CardClick::Command(b"view_messages"),
                dismissible: true,
            }
        );
    }

    #[test]
    fn a_click_on_a_chip_card_with_no_actions_still_runs_view_messages() {
        assert_eq!(
            card_shape(CHIP_ACTIONS, []).click,
            CardClick::Command(b"view_messages")
        );
    }
    #[test]
    fn an_older_card_keeps_its_metadata_and_flowing_buttons() {
        let shape = card_shape(DISMISSIBLE, [&b"restart"[..], MESSAGES_ACTION]);
        assert_eq!(
            shape,
            CardShape {
                metadata: true,
                body_beside_title: false,
                footer: Footer::Flow,
                click: CardClick::MessagesAction,
                dismissible: true,
            }
        );
    }

    #[test]
    fn an_older_card_without_a_messages_action_does_not_open_messages() {
        let shape = card_shape(0, [&b"restart"[..]]);
        assert_eq!(shape.click, CardClick::None);
        assert!(!shape.dismissible);
    }

    #[test]
    fn a_card_without_actions_has_no_footer() {
        assert_eq!(card_shape(CHIP_ACTIONS, []).footer, Footer::None);
        assert_eq!(card_shape(0, []).footer, Footer::None);
    }
}
