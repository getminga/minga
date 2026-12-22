//! Pure packet4 framing helpers shared by `minga-run` and `minga-shell-output-reader`.

/// Maximum payload bytes carried in a single packet4 data frame.
pub const MAX_PAYLOAD: usize = 65_536;

/// Encodes a 5-byte packet4 header: 4-byte big-endian `(1 + payload_len)` followed by `tag`.
#[must_use]
pub fn encode_header(tag: u8, payload_len: usize) -> [u8; 5] {
    let frame_len = u32::try_from(payload_len + 1).expect("packet4 payload exceeds u32");
    let len_bytes = frame_len.to_be_bytes();
    [len_bytes[0], len_bytes[1], len_bytes[2], len_bytes[3], tag]
}

/// Decodes a 4-byte big-endian packet4 length prefix.
#[must_use]
pub const fn decode_length(header: [u8; 4]) -> u32 {
    u32::from_be_bytes(header)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_header_uses_big_endian_length_including_tag() {
        assert_eq!(encode_header(0x01, 0), [0, 0, 0, 1, 0x01]);
        assert_eq!(encode_header(0x02, 255), [0, 0, 1, 0, 0x02]);
        assert_eq!(encode_header(0x03, 5), [0, 0, 0, 6, 0x03]);
    }

    #[test]
    fn decode_length_reads_big_endian_u32() {
        assert_eq!(decode_length([0, 0, 0, 1]), 1);
        assert_eq!(decode_length([0, 1, 0, 0]), 65_536);
        assert_eq!(decode_length([0xff, 0xff, 0xff, 0xff]), u32::MAX);
    }
}
