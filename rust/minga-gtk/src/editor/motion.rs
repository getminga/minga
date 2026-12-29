//! The caret's two motions, matched to the macOS app.
//!
//! **Movement** (`macos/Sources/Renderer/CoreTextMetalRenderer+CursorAnimation.swift`, `CoreTextMetalRenderer.swift`): when the committed caret moves, the drawn caret glides from where it is to the new place in 35 ms (`cursorAnimationDuration = 0.035`) along a straight line at constant speed (linear progress; #2018 replaced the first cubic ease-out and 80 ms with this). A jump of more than 50 rows teleports (`teleportLineThresholdPx: displayCellH * scale * 50.0`). The first caret, a caret that reappears, and every caret while movement is off snap. Movement is off when the BEAM's `gui_cursor_animation` says so or when Reduce Motion is on, and turning it off mid-glide snaps to the target. A new glide starts from wherever the current one has reached.
//!
//! **Blink** (`macos/Sources/Views/Editor/EditorNSView.swift`, `resetCursorBlink` and `stopCursorBlink`; `macos/Sources/Views/Editor/BlinkingCursor.swift`, `SystemBlinkTiming`): the caret shows for half the desktop's blink cycle and hides for the other half, a plain toggle with no fade. macOS reads the system's insertion point periods and falls back to 530 ms each; here the desktop's cycle is GTK's `gtk-cursor-blink-time`, and 530 ms is the fallback when GTK has no settings. Every restart shows it at once and begins a full on-period: a key press, a mouse press, focus coming back, the committed caret moving, and a new movement glide starting. Losing focus stops the blink with the caret solid. With Reduce Motion on, or blinking turned off, the caret never blinks and stays solid (`SystemBlinkTiming.blinkingDisabled` is Reduce Motion on macOS).
//!
//! Positions are in two axes the macOS app also uses: x counts from the start of the content, so a horizontal scroll never makes the caret glide, and y counts from the row the BEAM put at the top, so a page scroll that keeps the caret's screen row does not either.

use std::collections::{HashMap, HashSet};

/// `cursorAnimationDuration`, in seconds.
pub const MOVE_SECONDS: f64 = 0.035;
/// Inline image capsule fade-in duration (`InlineObjectFade.duration`, 160 ms).
pub const INLINE_OBJECT_FADE_SECONDS: f64 = 0.160;
/// A vertical jump of more than this many rows teleports.
pub const TELEPORT_ROWS: f64 = 50.0;
/// The macOS default insertion point on and off periods, in seconds (`SystemBlinkTiming.system`'s 530 ms fallback).
pub const BLINK_ON_SECONDS: f64 = 0.530;
pub const BLINK_OFF_SECONDS: f64 = 0.530;

/// Where the caret is drawn, in logical pixels on the two axes above.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct CaretPoint {
    pub x: f64,
    pub y: f64,
}

/// The caret's movement: a straight glide toward the committed place.
#[derive(Clone, Debug, Default)]
pub struct CaretMotion {
    config_enabled: bool,
    reduce_motion: bool,
    placed: bool,
    current: CaretPoint,
    start: CaretPoint,
    target: CaretPoint,
    target_key: u64,
    started_at: f64,
    gliding: bool,
    generation: u64,
}

impl CaretMotion {
    pub fn new() -> CaretMotion {
        CaretMotion {
            config_enabled: true,
            ..CaretMotion::default()
        }
    }

    fn enabled(&self) -> bool {
        self.config_enabled && !self.reduce_motion
    }

    /// The BEAM's `gui_cursor_animation` setting.
    pub fn set_config_enabled(&mut self, enabled: bool) {
        self.config_enabled = enabled;
        self.refresh();
    }

    /// GTK's Reduce Motion (`gtk-enable-animations` off).
    pub fn set_reduce_motion(&mut self, reduce: bool) {
        self.reduce_motion = reduce;
        self.refresh();
    }

    fn refresh(&mut self) {
        if !self.enabled() && self.placed {
            self.current = self.target;
            self.gliding = false;
        }
    }

    /// Counts glides started, so the blink can restart when one starts (`cursorAnimationGeneration`).
    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn is_gliding(&self) -> bool {
        self.gliding
    }

    /// The caret to draw at `now` (seconds) for the committed caret `target`, whose shape and window are folded into `key`. `row_pitch` is one row's height, for the teleport rule.
    pub fn present(
        &mut self,
        target: Option<(CaretPoint, u64)>,
        now: f64,
        row_pitch: f64,
    ) -> Option<CaretPoint> {
        let Some((point, key)) = target else {
            self.gliding = false;
            self.placed = false;
            return None;
        };
        if !self.enabled() || !self.placed {
            self.snap(point, key);
            return Some(point);
        }
        let moved = (self.target.x - point.x).abs() > 0.001
            || (self.target.y - point.y).abs() > 0.001
            || self.target_key != key;
        if moved {
            self.advance(now);
            if (point.y - self.current.y).abs() > row_pitch * TELEPORT_ROWS {
                self.snap(point, key);
                return Some(point);
            }
            self.start = self.current;
            self.target = point;
            self.target_key = key;
            self.started_at = now;
            self.gliding = true;
            self.generation += 1;
        }
        self.advance(now);
        Some(self.current)
    }

    fn advance(&mut self, now: f64) {
        if !self.gliding {
            self.current = self.target;
            return;
        }
        let progress = ((now - self.started_at) / MOVE_SECONDS).clamp(0.0, 1.0);
        self.current = CaretPoint {
            x: self.start.x + (self.target.x - self.start.x) * progress,
            y: self.start.y + (self.target.y - self.start.y) * progress,
        };
        if progress >= 1.0 {
            self.gliding = false;
            self.current = self.target;
        }
    }

    fn snap(&mut self, point: CaretPoint, key: u64) {
        self.placed = true;
        self.current = point;
        self.start = point;
        self.target = point;
        self.target_key = key;
        self.gliding = false;
    }
}

/// The caret's blink: on and off periods from a restart time.
#[derive(Clone, Copy, Debug)]
pub struct Blink {
    /// When the current cycle began, or `None` while the caret is solid.
    since: Option<f64>,
    on: f64,
    off: f64,
}

impl Default for Blink {
    fn default() -> Blink {
        Blink {
            since: None,
            on: BLINK_ON_SECONDS,
            off: BLINK_OFF_SECONDS,
        }
    }
}

impl Blink {
    /// Takes the desktop's blink cycle, as macOS takes the system's insertion point periods (`SystemBlinkTiming.system`): GTK's `gtk-cursor-blink-time` is one whole cycle in milliseconds, split evenly between on and off. A missing or zero cycle keeps the 530 ms fallback.
    pub fn set_cycle_ms(&mut self, cycle_ms: Option<i32>) {
        let half = cycle_ms
            .filter(|ms| *ms > 0)
            .map_or(BLINK_ON_SECONDS, |ms| f64::from(ms) / 2000.0);
        self.on = half;
        self.off = half;
    }

    /// Shows the caret now and starts a new cycle, unless blinking is off; then the caret is solid.
    pub fn restart(&mut self, now: f64, blinking_allowed: bool) {
        self.since = blinking_allowed.then_some(now);
    }

    /// Stops blinking with the caret shown.
    pub fn stop(&mut self) {
        self.since = None;
    }

    pub fn is_running(&self) -> bool {
        self.since.is_some()
    }

    /// Whether the caret shows at `now`.
    pub fn visible(&self, now: f64) -> bool {
        match self.since {
            None => true,
            Some(since) => (now - since).max(0.0) % (self.on + self.off) < self.on,
        }
    }

    /// Seconds from `now` until the caret next shows or hides, or `None` while it is solid.
    pub fn until_next_change(&self, now: f64) -> Option<f64> {
        let since = self.since?;
        let cycle = self.on + self.off;
        let phase = (now - since).max(0.0) % cycle;
        Some(if phase < self.on {
            self.on - phase
        } else {
            cycle - phase
        })
    }
}

/// Evaluates CSS `ease-out` (`cubic-bezier(0, 0, 0.58, 1)`) at normalized time `t` in `0.0..=1.0`.
pub fn css_ease_out(t: f64) -> f64 {
    let t = t.clamp(0.0, 1.0);
    // Solve B_x(u) = t for u using Newton-Raphson with bisection fallback.
    // P0=(0,0), P1=(0,0), P2=(0.58,1.0), P3=(1,1) =>
    // B_x(u) = 3*(1-u)*u^2*0.58 + u^3, B_y(u) = 3*(1-u)*u^2 + u^3.
    let bx = |u: f64| 3.0 * (1.0 - u) * u * u * 0.58 + u * u * u;
    let dbx = |u: f64| (3.0 * 0.58) * (2.0 * u - 3.0 * u * u) + 3.0 * u * u;
    let mut u = t;
    for _ in 0..6 {
        let err = bx(u) - t;
        let d = dbx(u);
        if err.abs() < 1e-6 || d.abs() < 1e-9 {
            break;
        }
        u = (u - err / d).clamp(0.0, 1.0);
    }
    (3.0 * (1.0 - u) * u * u + u * u * u).clamp(0.0, 1.0)
}

/// Fades newly attached inline image capsules in over 160 ms (`EditorNSView+InlineObjects.swift`, `InlineObjectFade`).
///
/// Only objects that appear while the composer keeps the same presentation fade; the first frame,
/// a restored draft (new presentation), and Reduce Motion show objects at once.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct InlineObjectFade {
    known: HashSet<u32>,
    known_presentation: Option<u64>,
    starts: HashMap<u32, f64>,
}

impl InlineObjectFade {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_animating(&self) -> bool {
        !self.starts.is_empty()
    }

    pub fn opacities(
        &mut self,
        objects: &HashSet<u32>,
        presentation: Option<u64>,
        now: f64,
        reduce_motion: bool,
    ) -> HashMap<u32, f32> {
        if let Some(pres) = presentation
            && Some(pres) == self.known_presentation
            && !reduce_motion
        {
            for &id in objects {
                if !self.known.contains(&id) {
                    self.starts.insert(id, now);
                }
            }
        }
        self.known = objects.clone();
        self.known_presentation = presentation;
        self.starts.retain(|id, start| {
            objects.contains(id) && now - *start < INLINE_OBJECT_FADE_SECONDS && !reduce_motion
        });
        self.starts
            .iter()
            .map(|(&id, &start)| {
                let t = (now - start) / INLINE_OBJECT_FADE_SECONDS;
                (id, css_ease_out(t) as f32)
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PITCH: f64 = 18.0;

    #[test]
    fn the_desktop_cycle_sets_the_periods_and_530_ms_is_the_fallback() {
        let mut blink = Blink::default();
        blink.set_cycle_ms(Some(1200));
        blink.restart(0.0, true);
        assert!(blink.visible(0.59) && !blink.visible(0.61));
        assert!((blink.until_next_change(0.0).unwrap() - 0.6).abs() < 1e-9);
        blink.set_cycle_ms(None);
        assert!(blink.visible(0.52) && !blink.visible(0.54));
        blink.set_cycle_ms(Some(0));
        assert!(!blink.visible(0.54));
    }

    fn at(x: f64, y: f64) -> Option<(CaretPoint, u64)> {
        Some((CaretPoint { x, y }, 0))
    }

    #[test]
    fn the_first_caret_snaps_and_a_move_glides_linearly_in_35_ms() {
        let mut motion = CaretMotion::new();
        assert_eq!(
            motion.present(at(0.0, 0.0), 1.0, PITCH),
            Some(CaretPoint { x: 0.0, y: 0.0 })
        );
        assert_eq!(motion.generation(), 0);
        let first = motion.present(at(100.0, 36.0), 2.0, PITCH).unwrap();
        assert_eq!(first, CaretPoint { x: 0.0, y: 0.0 });
        assert_eq!(motion.generation(), 1);
        let half = motion.present(at(100.0, 36.0), 2.0175, PITCH).unwrap();
        assert!(
            (half.x - 50.0).abs() < 1e-6 && (half.y - 18.0).abs() < 1e-6,
            "{half:?}"
        );
        assert!(motion.is_gliding());
        let end = motion.present(at(100.0, 36.0), 2.035, PITCH).unwrap();
        assert_eq!(end, CaretPoint { x: 100.0, y: 36.0 });
        assert!(!motion.is_gliding());
    }

    #[test]
    fn a_new_target_mid_glide_starts_from_where_the_caret_is() {
        let mut motion = CaretMotion::new();
        motion.present(at(0.0, 0.0), 0.0, PITCH);
        motion.present(at(100.0, 0.0), 1.0, PITCH);
        let turned = motion.present(at(0.0, 0.0), 1.0175, PITCH).unwrap();
        assert!((turned.x - 50.0).abs() < 1e-6);
        let half_back = motion.present(at(0.0, 0.0), 1.035, PITCH).unwrap();
        assert!((half_back.x - 25.0).abs() < 1e-6, "{half_back:?}");
    }

    #[test]
    fn a_jump_past_fifty_rows_teleports() {
        let mut motion = CaretMotion::new();
        motion.present(at(0.0, 0.0), 0.0, PITCH);
        let far = motion.present(at(0.0, 51.0 * PITCH), 1.0, PITCH).unwrap();
        assert_eq!(far.y, 51.0 * PITCH);
        assert!(!motion.is_gliding());
        let near = motion.present(at(0.0, 1.0 * PITCH), 2.0, PITCH).unwrap();
        assert_eq!(near.y, 51.0 * PITCH);
        assert!(motion.is_gliding());
    }

    #[test]
    fn reduce_motion_and_the_beam_setting_make_moves_instant() {
        let mut motion = CaretMotion::new();
        motion.present(at(0.0, 0.0), 0.0, PITCH);
        motion.present(at(80.0, 0.0), 1.0, PITCH);
        assert!(motion.is_gliding());
        // Turning motion off mid-glide snaps to the target.
        motion.set_reduce_motion(true);
        assert_eq!(motion.present(at(80.0, 0.0), 1.001, PITCH).unwrap().x, 80.0);
        assert_eq!(motion.present(at(10.0, 0.0), 2.0, PITCH).unwrap().x, 10.0);
        motion.set_reduce_motion(false);
        motion.set_config_enabled(false);
        assert_eq!(motion.present(at(40.0, 0.0), 3.0, PITCH).unwrap().x, 40.0);
        assert_eq!(motion.generation(), 1);
    }

    #[test]
    fn a_hidden_caret_snaps_when_it_returns() {
        let mut motion = CaretMotion::new();
        motion.present(at(0.0, 0.0), 0.0, PITCH);
        assert_eq!(motion.present(None, 1.0, PITCH), None);
        assert_eq!(motion.present(at(90.0, 0.0), 2.0, PITCH).unwrap().x, 90.0);
        assert!(!motion.is_gliding());
    }

    #[test]
    fn the_blink_shows_530_ms_then_hides_530_ms_and_a_restart_shows_it() {
        let mut blink = Blink::default();
        assert!(blink.visible(5.0));
        blink.restart(10.0, true);
        assert!(blink.visible(10.0) && blink.visible(10.529));
        assert!(!blink.visible(10.531) && !blink.visible(11.059));
        assert!(blink.visible(11.061));
        assert!((blink.until_next_change(10.2).unwrap() - 0.33).abs() < 1e-9);
        assert!((blink.until_next_change(10.6).unwrap() - 0.46).abs() < 1e-9);
        blink.restart(10.7, true);
        assert!(blink.visible(10.7));
        blink.stop();
        assert!(blink.visible(10.8) && blink.until_next_change(10.8).is_none());
        // Reduce Motion: a restart leaves the caret solid.
        blink.restart(11.0, false);
        assert!(!blink.is_running() && blink.visible(11.6));
    }

    #[test]
    fn inline_object_fade_animates_only_new_objects_in_same_presentation_and_respects_reduce_motion()
     {
        let mut fade = InlineObjectFade::new();
        let one: HashSet<u32> = [1].into_iter().collect();
        let two: HashSet<u32> = [1, 2].into_iter().collect();
        assert!(fade.opacities(&one, Some(9), 0.0, false).is_empty());
        // Presentation change (restored draft) is instant.
        assert!(fade.opacities(&two, Some(10), 0.01, false).is_empty());
        assert!(!fade.is_animating());

        // New object in the same presentation fades over 160 ms.
        let three: HashSet<u32> = [1, 2, 3].into_iter().collect();
        let start = fade.opacities(&three, Some(10), 1.0, false);
        assert_eq!(start.get(&3).copied(), Some(0.0));
        let mid = fade.opacities(&three, Some(10), 1.08, false);
        let mid_alpha = mid.get(&3).copied().unwrap_or(0.0);
        assert!(mid_alpha > 0.0 && mid_alpha < 1.0);
        assert!(fade.is_animating());
        assert!(fade.opacities(&three, Some(10), 1.2, false).is_empty());
        assert!(!fade.is_animating());

        // Reduce motion is instant.
        let four: HashSet<u32> = [1, 2, 3, 4].into_iter().collect();
        assert!(fade.opacities(&four, Some(10), 2.0, true).is_empty());
        assert!(!fade.is_animating());
    }
}
