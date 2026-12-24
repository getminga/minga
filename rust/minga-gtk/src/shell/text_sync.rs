//! Reconciles optimistic native text edits with BEAM echoes for surfaces whose wire payload carries text without an edit sequence number (the Home composer and the New Project path entry).

use std::collections::VecDeque;

/// Tracks ordered unacknowledged local full-text edits so delayed echoes never overwrite newer local text or move the caret, while deliberate authoritative resets still apply.
#[derive(Clone, Debug, Default)]
pub struct EchoTextReconciler {
    initialized: bool,
    last_authoritative: String,
    in_flight: VecDeque<String>,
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
    }

    /// Records the full local field value sent to the BEAM after a native edit.
    pub fn record_local_edit(&mut self, text: &str) {
        if self.in_flight.back().map(String::as_str) != Some(text) {
            self.in_flight.push_back(text.to_string());
        }
    }

    /// Forcefully adopts an authoritative BEAM value (for example when `NewProjectModal` enters `submitting` and locks the path being created), clearing any unacknowledged local edits.
    pub fn adopt_authoritative(&mut self, text: &str) -> String {
        self.initialized = true;
        self.last_authoritative = text.to_string();
        self.in_flight.clear();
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
            self.in_flight.drain(0..=idx);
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
}
