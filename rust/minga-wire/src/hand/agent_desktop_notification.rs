//! `agent_desktop_notification` (0x61, framing `fixed:18`).
//!
//! The schema does not describe the body of this opcode, so its decoder is hand-written.

use crate::codec::{Cursor, ErrorKind};
#[cfg(test)]
use crate::generated::golden::GoldenValue;

/// The `agent_desktop_notification` kind vocabulary, sent as a u8.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NotificationKind {
    /// A native "a task needs you" alert.
    NeedsYou,
    /// The alert is withdrawn.
    Withdrawn,
    /// A terminal bell.
    Bell,
    /// A terminal desktop notification.
    Desktop,
    /// A terminal bell and desktop notification.
    BellAndDesktop,
}

impl NotificationKind {
    /// The value for a wire byte, or `None` for a byte the vocabulary does not have.
    pub fn from_wire(raw: u8) -> Option<NotificationKind> {
        match raw {
            1 => Some(NotificationKind::NeedsYou),
            2 => Some(NotificationKind::Withdrawn),
            3 => Some(NotificationKind::Bell),
            4 => Some(NotificationKind::Desktop),
            5 => Some(NotificationKind::BellAndDesktop),
            _ => None,
        }
    }

    /// The value's wire byte.
    pub fn to_wire(self) -> u8 {
        match self {
            NotificationKind::NeedsYou => 1,
            NotificationKind::Withdrawn => 2,
            NotificationKind::Bell => 3,
            NotificationKind::Desktop => 4,
            NotificationKind::BellAndDesktop => 5,
        }
    }
}

/// One decoded `agent_desktop_notification` command.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AgentDesktopNotification {
    /// Which alert, or its withdrawal, and how to deliver it.
    pub kind: NotificationKind,
    /// The alert's 16-byte opaque identity.
    pub identity: [u8; 16],
}

/// Decodes the body of one `agent_desktop_notification` command. `cursor` starts after the opcode and any length the framing has, and its bytes end where the command ends; a decoder that stops short of that end fails with `ErrorKind::TrailingBytes`.
pub fn decode(cursor: &mut Cursor<'_>) -> Result<AgentDesktopNotification, ErrorKind> {
    let f_kind = match cursor.read_u8() {
        Ok(raw) => match NotificationKind::from_wire(raw) {
            Some(v) => v,
            None => return Err(ErrorKind::UnknownEnumValue),
        },
        Err(e) => return Err(e),
    };
    let mut f_identity = [0u8; 16];
    let mut index = 0;
    while index < 16 {
        f_identity[index] = match cursor.read_u8() {
            Ok(v) => v,
            Err(e) => return Err(e),
        };
        index += 1;
    }
    Ok(AgentDesktopNotification {
        kind: f_kind,
        identity: f_identity,
    })
}

#[cfg(test)]
impl AgentDesktopNotification {
    /// The value a golden fixture expects for this command, keyed as `test/support/protocol_golden/wire.ex` writes it.
    pub(crate) fn golden(&self) -> GoldenValue {
        GoldenValue::Map(vec![
            ("Kind", GoldenValue::Int(u64::from(self.kind.to_wire()))),
            ("Identity", GoldenValue::Bytes(self.identity.to_vec())),
        ])
    }
}
