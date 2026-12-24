//! Reconciles optimistic native text edits with BEAM echoes for surfaces whose wire payload carries text without an edit sequence number (the Home composer and the New Project path entry).
//!
//! Limitation: without an echoed edit sequence number on `gui_empty_state` and `gui_new_project_modal`, a string-only reconciler cannot distinguish a coalesced duplicate value (such as `"" -> "a" -> "" -> "a"`) or a deliberate BEAM reset back to `last_authoritative` from a stale echo. `NewProjectModal` avoids that ambiguity on submit by calling `adopt_authoritative` while `submitting` is true, and `*home*` calls `reset` whenever it hides (including after a connected-provider submit).

use std::collections::VecDeque;

/// Maximum UTF-8 byte length that fits in the wire `string16` field used by Home and New Project actions.
pub const MAX_TEXT_BYTES: usize = u16::MAX as usize;

/// Maximum number of unacknowledged local edits retained in flight.
pub const MAX_IN_FLIGHT_EDITS: usize = 64;

/// Maximum total UTF-8 bytes retained across unacknowledged local edits.
pub const MAX_IN_FLIGHT_BYTES: usize = 256 * 1024;

/// Returns whether `text` fits in the wire `string16` field.
pub fn fits_wire(text: &str) -> bool {
    text.len() <= MAX_TEXT_BYTES
}

/// Tracks ordered unacknowledged local full-text edits so delayed echoes never overwrite newer local text or move the caret, while deliberate authoritative resets still apply.
#[derive(Clone, Debug, Default)]
pub struct EchoTextReconciler {
    initialized: bool,
    last_authoritative: String,
    in_flight: VecDeque<String>,
    in_flight_bytes: usize,
}

impl EchoTextReconciler {
    pub fn new() -> Self {
        Self::default()
    }

    /// Clears tracked state when the surface hides or closes so the next open starts from the BEAM's committed text.
    pub fn reset(&mut self) {
        self.initialized = false;
        self.last_authoritative.clear();
        self.in_flight.clear();
        self.in_flight_bytes = 0;
    }

    /// Returns the most recent locally accepted edit, or the last authoritative BEAM value when no edit is in flight.
    pub fn last_accepted(&self) -> &str {
        self.in_flight
            .back()
            .map(String::as_str)
            .unwrap_or(self.last_authoritative.as_str())
    }

    /// Records a full local field value that fit on the wire and was accepted by `IntentSink::action`.
    ///
    /// Evicts oldest entries when either [`MAX_IN_FLIGHT_EDITS`] or [`MAX_IN_FLIGHT_BYTES`] would be exceeded, always retaining the newest edit.
    pub fn record_local_edit(&mut self, text: &str) {
        if !fits_wire(text) {
            return;
        }
        if self.in_flight.back().map(String::as_str) == Some(text) {
            return;
        }
        self.in_flight_bytes = self.in_flight_bytes.saturating_add(text.len());
        self.in_flight.push_back(text.to_string());
        while self.in_flight.len() > MAX_IN_FLIGHT_EDITS
            || (self.in_flight_bytes > MAX_IN_FLIGHT_BYTES && self.in_flight.len() > 1)
        {
            if let Some(dropped) = self.in_flight.pop_front() {
                self.in_flight_bytes = self.in_flight_bytes.saturating_sub(dropped.len());
            }
        }
    }

    /// Forcefully adopts an authoritative BEAM value (for example when `NewProjectModal` enters `submitting` and locks the path being created), clearing any unacknowledged local edits.
    pub fn adopt_authoritative(&mut self, text: &str) -> String {
        self.initialized = true;
        self.last_authoritative = text.to_string();
        self.in_flight.clear();
        self.in_flight_bytes = 0;
        text.to_string()
    }

    /// Reconciles an incoming BEAM text value against pending local edits.
    ///
    /// Returns `Some(text)` only when the widget should adopt a deliberate authoritative value (initial open or a BEAM value that is neither the last acknowledged value nor any pending local edit). Returns `None` for unchanged echoes, stale echoes of earlier local edits, and the final acknowledgement matching what the widget already displays so the caret never jumps.
    pub fn reconcile(&mut self, authoritative_text: &str) -> Option<String> {
        if !self.initialized {
            return Some(self.adopt_authoritative(authoritative_text));
        }

        if let Some(idx) = self
            .in_flight
            .iter()
            .position(|pending| pending == authoritative_text)
        {
            for dropped in self.in_flight.drain(0..=idx) {
                self.in_flight_bytes = self.in_flight_bytes.saturating_sub(dropped.len());
            }
            self.last_authoritative = authoritative_text.to_string();
            return None;
        }

        if authoritative_text == self.last_authoritative {
            return None;
        }

        Some(self.adopt_authoritative(authoritative_text))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ignores_delayed_echoes_and_preserves_newer_edits() {
        let mut r = EchoTextReconciler::new();
        assert_eq!(r.reconcile(""), Some(String::new()));

        // Two local edits arrive before the first echo.
        r.record_local_edit("a");
        r.record_local_edit("ab");

        // Pre-edit background echo and first edit echo both keep "ab" untouched.
        assert_eq!(r.reconcile(""), None);
        assert_eq!(r.reconcile("a"), None);

        // Third edit builds on "ab".
        r.record_local_edit("abc");
        // Coalesced echo for the third edit drains the queue without moving the caret.
        assert_eq!(r.reconcile("abc"), None);
        assert_eq!(r.reconcile("abc"), None);
    }

    #[test]
    fn applies_deliberate_authoritative_resets_and_reopens() {
        let mut r = EchoTextReconciler::new();
        assert_eq!(r.reconcile("seed"), Some("seed".to_string()));

        r.record_local_edit("seed1");
        r.record_local_edit("seed12");
        assert_eq!(r.reconcile("seed"), None);
        assert_eq!(r.reconcile("seed1"), None);

        // A BEAM value neither in flight nor matching the last acknowledged value is a deliberate reset.
        assert_eq!(r.reconcile(""), Some(String::new()));

        r.record_local_edit("x");
        assert_eq!(r.adopt_authoritative("locked"), "locked".to_string());
        assert_eq!(r.reconcile("locked"), None);

        r.reset();
        assert_eq!(r.reconcile("reopened"), Some("reopened".to_string()));
    }

    #[test]
    fn rejects_oversized_and_unsent_edits_without_polluting_in_flight() {
        let mut r = EchoTextReconciler::new();
        assert_eq!(r.reconcile("ok"), Some("ok".to_string()));
        assert_eq!(r.last_accepted(), "ok");

        let exact_limit = "a".repeat(MAX_TEXT_BYTES);
        assert!(fits_wire(&exact_limit));
        let too_large = "a".repeat(MAX_TEXT_BYTES + 1);
        assert!(!fits_wire(&too_large));

        r.record_local_edit(&too_large);
        assert!(r.in_flight.is_empty());
        assert_eq!(r.in_flight_bytes, 0);
        assert_eq!(r.last_accepted(), "ok");

        // Only edits accepted by the caller (send == true) enter in_flight.
        r.record_local_edit("accepted");
        assert_eq!(r.last_accepted(), "accepted");
        assert_eq!(r.in_flight.len(), 1);
        assert_eq!(r.in_flight_bytes, "accepted".len());
    }

    #[test]
    fn evicts_oldest_in_flight_entries_at_count_and_byte_caps() {
        let mut r = EchoTextReconciler::new();
        assert_eq!(r.reconcile(""), Some(String::new()));

        for i in 0..(MAX_IN_FLIGHT_EDITS + 5) {
            r.record_local_edit(&format!("e{i}"));
        }
        assert_eq!(r.in_flight.len(), MAX_IN_FLIGHT_EDITS);
        assert_eq!(r.in_flight.front().map(String::as_str), Some("e5"));
        assert_eq!(
            r.in_flight.back().map(String::as_str),
            Some(format!("e{}", MAX_IN_FLIGHT_EDITS + 4).as_str())
        );
        let expected_bytes: usize = r.in_flight.iter().map(String::len).sum();
        assert_eq!(r.in_flight_bytes, expected_bytes);

        r.reset();
        assert_eq!(r.reconcile(""), Some(String::new()));
        for b in [b'a', b'b', b'c', b'd', b'e'] {
            let chunk = String::from_utf8(vec![b; MAX_TEXT_BYTES]).expect("ascii");
            r.record_local_edit(&chunk);
        }
        assert!(r.in_flight_bytes <= MAX_IN_FLIGHT_BYTES);
        assert_eq!(r.in_flight.len(), MAX_IN_FLIGHT_BYTES / MAX_TEXT_BYTES);
        assert!(r.in_flight.back().is_some_and(|s| s.starts_with('e')));
        let expected_large_bytes: usize = r.in_flight.iter().map(String::len).sum();
        assert_eq!(r.in_flight_bytes, expected_large_bytes);
    }
}
