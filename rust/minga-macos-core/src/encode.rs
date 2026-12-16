//! `{:packet, 4}` outbound message encoders wrapping `minga_wire::outbound`.

use std::num::NonZeroU64;

use minga_wire::MAX_PACKET_BYTES;
use minga_wire::generated::opcodes as op;
use minga_wire::outbound::{
    Capabilities, CapabilitiesV3, KeyPress, MouseEvent, Outbound, PasteEvent, Ready, ReadyBody,
    Resize, encode_outbound,
};

/// Encodes one `Outbound` message with a 4-byte big-endian `{:packet, 4}` length prefix.
pub fn encode_packet4(message: &Outbound) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(64);
    out.extend_from_slice(&[0u8; 4]);
    if encode_outbound(message, &mut out).is_err() {
        return None;
    }
    let payload_len = out.len().saturating_sub(4);
    if payload_len > MAX_PACKET_BYTES {
        return None;
    }
    let len_u32 = u32::try_from(payload_len).ok()?;
    let len_bytes = len_u32.to_be_bytes();
    out[0..4].copy_from_slice(&len_bytes);
    Some(out)
}

/// Frames an encoded payload as one `{:packet, 4}` packet, or `None` when it is empty or over `MAX_PACKET_BYTES`.
pub fn frame_packet4(payload: &[u8]) -> Option<Vec<u8>> {
    if payload.is_empty() || payload.len() > MAX_PACKET_BYTES {
        return None;
    }
    let len_u32 = u32::try_from(payload.len()).ok()?;
    let mut out = Vec::with_capacity(4 + payload.len());
    out.extend_from_slice(&len_u32.to_be_bytes());
    out.extend_from_slice(payload);
    Some(out)
}

/// Default macOS GUI capabilities (format 2).
pub fn default_macos_capabilities() -> Capabilities {
    Capabilities {
        frontend_type: 1,                  // FRONTEND_NATIVE_GUI
        color_depth: 2,                    // COLOR_RGB
        unicode_width: 1,                  // UNICODE_15
        image_support: 3,                  // IMAGE_NATIVE
        float_support: 1,                  // FLOAT_NATIVE
        text_rendering: 1,                 // TEXT_PROPORTIONAL
        semantic_ui: 1,                    // SEMANTIC_UI_ENABLED
        resource_policy_version: 1,        // RESOURCE_POLICY_VERSION
        max_frame_bytes: 64 * 1024 * 1024, // RESOURCE_MAX_FRAME_BYTES
        max_frame_commands: 0,
        max_window_rows: 0,
        v3: None,
    }
}

/// Encodes a `{:packet, 4}`-framed `ready` message.
pub fn encode_ready_packet4(
    width: u16,
    height: u16,
    capabilities: Capabilities,
    protocol_version: u16,
) -> Option<Vec<u8>> {
    let version = if protocol_version == 0 {
        op::PROTOCOL_VERSION
    } else {
        protocol_version
    };
    encode_packet4(&Outbound::Ready(Ready {
        width,
        height,
        body: ReadyBody::Versioned {
            capabilities,
            protocol_version: version,
            text_inset: None,
        },
    }))
}

/// Encodes a `{:packet, 4}`-framed `ready` message with `text_inset` and echoed `conn_epoch`.
pub fn encode_ready_with_epoch_packet4(
    width: u16,
    height: u16,
    capabilities: Capabilities,
    protocol_version: u16,
    text_inset: u8,
    conn_epoch: u32,
) -> Option<Vec<u8>> {
    let version = if protocol_version == 0 {
        op::PROTOCOL_VERSION
    } else {
        protocol_version
    };
    encode_packet4(&Outbound::Ready(Ready {
        width,
        height,
        body: ReadyBody::VersionedWithEpoch {
            capabilities,
            protocol_version: version,
            text_inset,
            conn_epoch,
        },
    }))
}

/// Builds `Capabilities` from C ABI components.
#[allow(clippy::too_many_arguments)]
pub fn make_capabilities(
    frontend_type: u8,
    color_depth: u8,
    unicode_width: u8,
    image_support: u8,
    float_support: u8,
    text_rendering: u8,
    semantic_ui: u8,
    resource_policy_version: u8,
    max_frame_bytes: u32,
    max_frame_commands: u32,
    max_window_rows: u32,
    v3: Option<(u8, u8, u8)>,
) -> Capabilities {
    Capabilities {
        frontend_type,
        color_depth,
        unicode_width,
        image_support,
        float_support,
        text_rendering,
        semantic_ui,
        resource_policy_version,
        max_frame_bytes,
        max_frame_commands,
        max_window_rows,
        v3: v3.map(
            |(platform, presentation_boundary, focus_evidence)| CapabilitiesV3 {
                platform,
                presentation_boundary,
                focus_evidence,
            },
        ),
    }
}

/// Encodes a `{:packet, 4}`-framed `key_press` message.
pub fn encode_key_packet4(codepoint: u32, modifiers: u8, seq: u32, offer: u64) -> Option<Vec<u8>> {
    let ch = char::from_u32(codepoint)?;
    encode_packet4(&Outbound::KeyPress(KeyPress {
        codepoint: ch,
        modifiers,
        seq,
        offer: NonZeroU64::new(offer),
    }))
}

/// Encodes a `{:packet, 4}`-framed `resize` message.
pub fn encode_resize_packet4(width: u16, height: u16) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::Resize(Resize {
        width,
        height,
        text_inset: None,
    }))
}

/// Encodes a `{:packet, 4}`-framed `mouse_event` message.
pub fn encode_mouse_packet4(
    row: i16,
    col: i16,
    button: u8,
    modifiers: u8,
    event_type: u8,
    click_count: u8,
) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::MouseEvent(MouseEvent {
        row,
        col,
        button,
        modifiers,
        event_type,
        click_count,
    }))
}

/// Encodes a `{:packet, 4}`-framed `paste_event` message.
pub fn encode_paste_packet4(text: &[u8]) -> Option<Vec<u8>> {
    encode_packet4(&Outbound::PasteEvent(PasteEvent {
        text: text.to_vec(),
    }))
}
