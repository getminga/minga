//! Wall-clock execution budget and deterministic check-count test seam (`#4476`).

use std::cell::Cell;
use std::time::{Duration, Instant};

use minga_treesitter_sys::CancellationFlag;

/// Stage of a parse or request where a budget check ran.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BudgetStage {
    Parse,
    InjectedLayers,
    InjectedParse,
    Highlights,
    Injections,
    InjectedHighlights,
    Folds,
    Indent,
    Textobjects,
    Symbols,
    AncestorChain,
}

/// Per-command execution budget consulted by tree-sitter parse/query progress callbacks.
pub struct Budget {
    deadline: Cell<Option<Instant>>,
    exceeded: Cell<bool>,
    checks_left: Cell<Option<u64>>,
    stage: Cell<BudgetStage>,
    stopped_in: Cell<Option<BudgetStage>>,
    flag: CancellationFlag,
}

impl Default for Budget {
    fn default() -> Self {
        Self::new()
    }
}

impl Budget {
    /// Creates an inactive budget with no deadline.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            deadline: Cell::new(None),
            exceeded: Cell::new(false),
            checks_left: Cell::new(None),
            stage: Cell::new(BudgetStage::Parse),
            stopped_in: Cell::new(None),
            flag: CancellationFlag::new(),
        }
    }

    /// Starts a deadline `milliseconds` from now; `0` clears the deadline.
    pub fn start(&self, milliseconds: u32) {
        self.clear();
        if milliseconds > 0 {
            self.deadline.set(Some(
                Instant::now() + Duration::from_millis(u64::from(milliseconds)),
            ));
        }
    }

    /// Clears the deadline and cancellation state (at the start of every frame).
    pub fn clear(&self) {
        self.deadline.set(None);
        self.exceeded.set(false);
        self.checks_left.set(None);
        self.stage.set(BudgetStage::Parse);
        self.stopped_in.set(None);
        self.flag.reset();
    }

    /// Installs a deterministic check-count limit (for testing stage cancellation).
    pub fn set_checks_left(&self, checks: u64) {
        self.clear();
        self.checks_left.set(Some(checks));
    }

    /// Returns the remaining test-seam check count, if configured.
    #[must_use]
    pub fn checks_left(&self) -> Option<u64> {
        self.checks_left.get()
    }

    /// Returns `true` if a deadline or check-count limit is active.
    #[must_use]
    pub fn active(&self) -> bool {
        self.deadline.get().is_some() || self.checks_left.get().is_some()
    }

    /// Records the stage currently executing.
    pub fn set_stage(&self, stage: BudgetStage) {
        self.stage.set(stage);
    }

    /// Returns `true` if the budget was exceeded during the current operation.
    #[must_use]
    pub fn is_exceeded(&self) -> bool {
        self.exceeded.get()
    }

    /// Returns the stage in which the budget stopped execution, if any.
    #[must_use]
    pub fn stopped_in(&self) -> Option<BudgetStage> {
        self.stopped_in.get()
    }

    /// Checks whether the budget has elapsed; returns `true` and records stop state once exceeded.
    pub fn check(&self) -> bool {
        if self.exceeded.get() {
            return true;
        }
        if let Some(left) = self.checks_left.get() {
            if left == 0 {
                return self.stop();
            }
            self.checks_left.set(Some(left - 1));
            return false;
        }
        let Some(deadline) = self.deadline.get() else {
            return false;
        };
        if Instant::now() < deadline {
            return false;
        }
        self.stop()
    }

    fn stop(&self) -> bool {
        self.exceeded.set(true);
        self.stopped_in.set(Some(self.stage.get()));
        self.flag.cancel();
        true
    }
}
