//! The shared popover card surfaces a frame leaves (`gui_popover_card`, 0xBC): hover, signature help, float popup, and extension panels.
//!
//! Singleton surfaces (`Hover`, `SignatureHelp`, `FloatPopup`, `McpStatus`) use `card_id == 0`; `ExtensionPanel` uses a non-zero `card_id` per panel so hiding one panel (`offer == 0`) never hides another panel with a different `card_id`. The payload declaration flag is valid only on visible extension panels. Non-zero `focused` is treated as set, and unknown flag bits are ignored.

use std::collections::HashSet;
use std::sync::Arc;

use minga_wire::generated::enums::{FrameRejectionReason, PopoverCardSurface};
use minga_wire::generated::messages::GuiPopoverCard;

use super::{Chrome, same_arc};
use crate::surface::SurfaceKind;

const PAYLOAD_ACTIONS_FLAG: u8 = 0x80;
const REFUSED: FrameRejectionReason = FrameRejectionReason::DecodeFailure;

/// One committed popover card surface.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PopoverCardChrome {
    /// The command as sent; `offer != 0` means visible.
    pub card: GuiPopoverCard,
}

impl PopoverCardChrome {
    /// Whether the card shows: offer 0 hides it.
    pub fn visible(&self) -> bool {
        self.card.offer != 0
    }
}

/// Key used in `Chrome::popover_cards`: `(surface_id.to_wire(), card_id)`.
pub(super) fn card_key(surface: PopoverCardSurface, card_id: u64) -> (u8, u64) {
    (surface.to_wire(), card_id)
}

impl Chrome {
    /// The committed visible popover card for `(surface, card_id)`, if any.
    pub fn popover_card(
        &self,
        surface: PopoverCardSurface,
        card_id: u64,
    ) -> Option<&PopoverCardChrome> {
        self.popover_cards
            .get(&card_key(surface, card_id))
            .map(Arc::as_ref)
    }

    /// All committed visible popover cards for `surface`, ordered by ascending `card_id`.
    pub fn popover_cards_for(
        &self,
        surface: PopoverCardSurface,
    ) -> impl Iterator<Item = &PopoverCardChrome> {
        let wire = surface.to_wire();
        self.popover_cards
            .range((wire, 0)..=(wire, u64::MAX))
            .map(|(_, card)| card.as_ref())
    }

    /// Count of committed visible popover cards for `surface`.
    pub fn popover_card_count(&self, surface: PopoverCardSurface) -> usize {
        self.popover_cards_for(surface).count()
    }

    /// Whether `self` and `other` hold the very popover card command one frame sent for `(surface, card_id)`.
    pub fn same_popover_card_command(
        &self,
        other: &Chrome,
        surface: PopoverCardSurface,
        card_id: u64,
    ) -> bool {
        let key = card_key(surface, card_id);
        same_arc(self.popover_cards.get(&key), other.popover_cards.get(&key))
    }

    /// Whether `self` and `other` hold the very same sequence of popover card commands for `surface`.
    pub fn same_popover_cards_surface(&self, other: &Chrome, surface: PopoverCardSurface) -> bool {
        let wire = surface.to_wire();
        let mut left = self.popover_cards.range((wire, 0)..=(wire, u64::MAX));
        let mut right = other.popover_cards.range((wire, 0)..=(wire, u64::MAX));
        loop {
            match (left.next(), right.next()) {
                (Some((lk, lv)), Some((rk, rv))) if lk == rk && Arc::ptr_eq(lv, rv) => continue,
                (None, None) => return true,
                _ => return false,
            }
        }
    }

    /// Whether any visible `ExtensionPanel` popover card is held.
    pub(super) fn has_extension_panel_cards(&self) -> bool {
        self.popover_card_count(PopoverCardSurface::ExtensionPanel) > 0
    }
}

fn check_payload_actions(card: &GuiPopoverCard) -> Result<(), FrameRejectionReason> {
    let has_declarations = !card.payload_actions.is_empty();
    if (card.flags & PAYLOAD_ACTIONS_FLAG != 0) != has_declarations {
        return Err(REFUSED);
    }
    if !has_declarations {
        return Ok(());
    }
    if card.surface_id != PopoverCardSurface::ExtensionPanel
        || card.card_id == 0
        || card.offer == 0
        || card.payload_actions.len() > card.actions.len()
        || card.actions.len() > usize::from(u8::MAX)
    {
        return Err(REFUSED);
    }

    let mut seen = HashSet::with_capacity(card.payload_actions.len());
    for declaration in &card.payload_actions {
        let index = usize::from(declaration.action_index);
        let target = card.actions.get(index).ok_or(REFUSED)?;
        if !seen.insert(index)
            || target.action_id.is_empty()
            || target.action_id.len() > usize::from(u8::MAX)
            || std::str::from_utf8(&target.action_id).is_err()
            || card.actions.iter().enumerate().any(|(other_index, other)| {
                other_index != index && other.action_id == target.action_id
            })
            || declaration.payload.len() > usize::from(u16::MAX)
            || std::str::from_utf8(&declaration.payload).is_err()
        {
            return Err(REFUSED);
        }
    }
    Ok(())
}

pub(super) fn check_extension_panel_offers(chrome: &Chrome) -> Result<(), FrameRejectionReason> {
    let mut offers = HashSet::new();
    for card in chrome.popover_cards_for(PopoverCardSurface::ExtensionPanel) {
        if !offers.insert(card.card.offer) {
            return Err(REFUSED);
        }
    }
    Ok(())
}

pub(super) fn stage_popover_card(
    chrome: &mut Chrome,
    card: &GuiPopoverCard,
) -> Result<(), FrameRejectionReason> {
    check_payload_actions(card)?;
    let key = card_key(card.surface_id, card.card_id);
    if card.offer == 0 {
        chrome.popover_cards.remove(&key);
    } else {
        chrome
            .popover_cards
            .insert(key, Arc::new(PopoverCardChrome { card: card.clone() }));
    }

    match card.surface_id {
        PopoverCardSurface::Hover => {
            let open = chrome.popover_card_count(PopoverCardSurface::Hover) > 0;
            chrome.open.insert(SurfaceKind::Hover, open);
        }
        PopoverCardSurface::SignatureHelp => {
            let open = chrome.popover_card_count(PopoverCardSurface::SignatureHelp) > 0;
            chrome.open.insert(SurfaceKind::SignatureHelp, open);
        }
        PopoverCardSurface::FloatPopup => {
            let open = chrome.popover_card_count(PopoverCardSurface::FloatPopup) > 0;
            chrome.open.insert(SurfaceKind::FloatPopup, open);
        }
        PopoverCardSurface::ExtensionPanel => {
            let open = chrome.extension_open();
            chrome.open.insert(SurfaceKind::Extension, open);
        }
        PopoverCardSurface::McpStatus => {
            let open = chrome.popover_card_count(PopoverCardSurface::McpStatus) > 0;
            chrome.open.insert(SurfaceKind::McpStatus, open);
        }
        #[allow(unreachable_patterns)]
        _ => {}
    }
    Ok(())
}
