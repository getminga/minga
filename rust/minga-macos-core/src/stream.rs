//! Streaming `{:packet, 4}` framer for the macOS reader. It collects the shared assembler's deliveries one packet at a time for preparation.

use minga_model::connection::{Assembler, Delivery, TransactionLimits};
use minga_wire::MAX_PACKET_BYTES;

/// Fatal stream framing error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamError {
    /// A `{:packet, 4}` length prefix exceeded the framer's limit, carrying the length it named. The stream cannot be followed past it.
    PacketTooLarge(u32),
}

/// One complete `{:packet, 4}` packet: where its payload sits in the framer's buffer, and the deliveries the payload decoded to.
#[derive(Debug)]
pub struct Packet {
    /// The payload's byte range in the buffer [`PacketAssembler::payload`] reads, valid until the next [`PacketAssembler::push`].
    pub payload: std::ops::Range<usize>,
    pub deliveries: Vec<Delivery>,
}

/// Incremental `{:packet, 4}` buffer paired with a transaction assembler.
///
/// The macOS reader thread owns one per connection (`minga_framer_*` in `ffi`): it pushes the bytes it reads, and each complete packet comes back as its payload range and its decoded [`Delivery`] items, which the main thread hands to [`crate::MingaCore::receive`].
#[derive(Debug)]
pub struct PacketAssembler {
    stream_buf: Vec<u8>,
    read_offset: usize,
    max_packet_bytes: usize,
    assembler: Assembler,
}

impl Default for PacketAssembler {
    fn default() -> Self {
        Self::new(MAX_PACKET_BYTES)
    }
}

impl PacketAssembler {
    /// A framer that refuses any packet whose length prefix is over `max_packet_bytes`, which is capped at `MAX_PACKET_BYTES`.
    pub fn new(max_packet_bytes: usize) -> Self {
        Self::with_limits(max_packet_bytes, TransactionLimits::DEFAULT)
    }

    /// A framer whose open transactions may grow only to `limits`; production uses [`TransactionLimits::DEFAULT`].
    pub fn with_limits(max_packet_bytes: usize, limits: TransactionLimits) -> Self {
        Self {
            stream_buf: Vec::new(),
            read_offset: 0,
            max_packet_bytes: max_packet_bytes.min(MAX_PACKET_BYTES),
            assembler: Assembler::new(limits),
        }
    }

    /// Appends raw bytes received from BEAM stdout. Payload ranges returned before this call stop being valid.
    pub fn push(&mut self, bytes: &[u8]) {
        if self.read_offset > 0 {
            self.stream_buf.drain(..self.read_offset);
            self.read_offset = 0;
        }
        self.stream_buf.extend_from_slice(bytes);
    }

    /// The bytes of a payload range returned by [`Self::next_packet`].
    pub fn payload(&self, range: std::ops::Range<usize>) -> &[u8] {
        &self.stream_buf[range]
    }

    /// Consumes the next complete packet and decodes it, or returns `Ok(None)` when more bytes are needed. After a `PacketTooLarge` error the framer holds nothing and its transaction state is reset.
    pub fn next_packet(&mut self) -> Result<Option<Packet>, StreamError> {
        let available = &self.stream_buf[self.read_offset..];
        if available.len() < 4 {
            return Ok(None);
        }
        let declared = u32::from_be_bytes([available[0], available[1], available[2], available[3]]);
        let len = declared as usize;
        if len > self.max_packet_bytes {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge(declared));
        }
        let Some(total) = len.checked_add(4) else {
            self.reset_stream();
            return Err(StreamError::PacketTooLarge(declared));
        };
        if available.len() < total {
            return Ok(None);
        }

        let start = self.read_offset + 4;
        let end = self.read_offset + total;
        let mut deliveries = Vec::new();
        {
            let packet = &self.stream_buf[start..end];
            self.assembler.start_packet();
            while let Some(item) = self.assembler.next(packet) {
                deliveries.push(item);
            }
        }
        self.read_offset = end;
        Ok(Some(Packet {
            payload: start..end,
            deliveries,
        }))
    }

    /// The `(generation, frame_seq)` of the transaction the framer holds open, waiting for its `commit_frame`, or `None` between frames. A replay that ends with one open has a frame that never settled.
    pub fn open_transaction(&self) -> Option<(u32, u32)> {
        self.assembler
            .open_transaction()
            .map(|begin| (begin.generation, begin.frame_seq))
    }

    /// Consumes the next complete `{:packet, 4}` packet and returns all decoded `Delivery` items from it, or `Ok(None)` when more bytes are needed.
    pub fn next_packet_deliveries(&mut self) -> Result<Option<Vec<Delivery>>, StreamError> {
        Ok(self.next_packet()?.map(|packet| packet.deliveries))
    }

    fn reset_stream(&mut self) {
        self.stream_buf.clear();
        self.read_offset = 0;
        self.assembler.reset();
    }
}
