//! Shared native chrome tokens and GTK-only presentation measurements.

#[rustfmt::skip]
#[path = "../generated/chrome_metrics.rs"]
mod shared;

pub use shared::{
    ROW_PITCH, TypeStep, header_bar, list_drawer, modeline, pane_header, radius, spacing,
    task_review,
};

pub mod conversation {
    pub use super::shared::conversation::*;

    /// GTK CSS adds this much space between separate lines inside a paragraph.
    /// The macOS view derives its line spacing from native font metrics instead.
    pub const PROSE_LINE_GAP_PX: u32 = super::spacing::XS + super::spacing::PIXEL;
    /// Gap before showing a relative-time divider.
    pub const TIME_GAP_THRESHOLD_MS: u64 = 15 * 60 * 1_000;
}

pub mod act_menu {
    pub use super::shared::act_menu::*;

    /// Minimum panel width in GTK; the macOS view can shrink to its available width.
    pub const MIN_WIDTH_PX: u32 = 280;
}

/// Home Hub (`*home*`) and window-level `New project` dialog metrics (`docs/design/anatomy.md`, `Home (*home*)`; planned `HomeMetrics` in `ChromeTokens.swift`).
pub mod home {
    use super::{radius, spacing};

    /// `HomeMetrics.maxWidth`: 1100 px resting max width centered inside the Home pane.
    pub const MAX_WIDTH_PX: u32 = 1100;
    /// `HomeMetrics.columnRatio` left weight (`7fr`).
    pub const COLUMN_LEFT_FR: i32 = 7;
    /// `HomeMetrics.columnRatio` right weight (`5fr`).
    pub const COLUMN_RIGHT_FR: i32 = 5;
    /// `Spacing.xxl` (`HomeMetrics.columnGap`): 20 px gap between the two columns.
    pub const COLUMN_GAP_PX: u32 = spacing::XXL;
    /// `HomeMetrics.collapseWidth`: 840 px Home-pane width breakpoint (pane width, not window width).
    pub const COLLAPSE_WIDTH_PX: u32 = 840;
    /// `Radius.xl` (`HomeMetrics.cardRadius`): 12 px card corner radius.
    pub const CARD_RADIUS_PX: u32 = radius::XL;
    /// `HomeMetrics.cardHeaderHeight`: 36 px `surface_bar` card header height.
    pub const CARD_HEADER_HEIGHT_PX: u32 = 36;
    /// `HomeMetrics.cardFooterHeight`: 36 px pinned `surface_bar` card footer height.
    pub const CARD_FOOTER_HEIGHT_PX: u32 = 36;
    /// `HomeMetrics.rowWellSize`: 28x28 px monochrome icon well in list rows.
    pub const ROW_WELL_SIZE_PX: u32 = 28;
    /// `HomeMetrics.heroWellSize`: 36x36 px monochrome icon well in Project and folder Home headers.
    pub const HERO_WELL_SIZE_PX: u32 = 36;
    /// `HomeMetrics.chatsMinHeight`: 420 px minimum height on both Outside Home and Project Home.
    pub const CHATS_MIN_HEIGHT_PX: u32 = 420;
    /// `HomeMetrics.leadingBarWidth`: 3 px flush leading focus or attention bar.
    pub const LEADING_BAR_WIDTH_PX: u32 = 3;
    /// `HomeMetrics.composerPadding` top inset: 14 px.
    pub const COMPOSER_PAD_TOP_PX: u32 = 14;
    /// `HomeMetrics.composerPadding` right inset: 16 px.
    pub const COMPOSER_PAD_RIGHT_PX: u32 = spacing::XL;
    /// `HomeMetrics.composerPadding` bottom inset: 6 px.
    pub const COMPOSER_PAD_BOTTOM_PX: u32 = spacing::SM;
    /// `HomeMetrics.composerPadding` left inset: 16 px.
    pub const COMPOSER_PAD_LEFT_PX: u32 = spacing::XL;
    /// `HomeMetrics.composerControlsPadding`: 4 px top, 12 px sides, 10 px bottom.
    pub const COMPOSER_CONTROLS_PAD_TOP_PX: u32 = spacing::XS;
    /// `HomeMetrics.composerControlsPadding`: 12 px horizontal padding.
    pub const COMPOSER_CONTROLS_PAD_H_PX: u32 = spacing::LG;
    /// `HomeMetrics.composerControlsPadding`: 10 px bottom padding.
    pub const COMPOSER_CONTROLS_PAD_BOTTOM_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `HomeMetrics.composerSendSize`: 24x24 px circular Send button.
    pub const COMPOSER_SEND_SIZE_PX: u32 = 24;
    /// `HomeMetrics.composerTargetHeight`: 24 px target badge (`Scratch` or project name).
    pub const COMPOSER_TARGET_HEIGHT_PX: u32 = 24;
    /// `HomeMetrics.composerMinLines`: 2 lines minimum height before auto-grow.
    pub const COMPOSER_MIN_LINES: u32 = 2;
    /// `HomeMetrics.composerMaxLines`: 6 lines maximum height before internal scrolling.
    pub const COMPOSER_MAX_LINES: u32 = 6;
    /// Line height for 14 px composer input text (`Chrome_Home.dc.html`).
    pub const COMPOSER_LINE_HEIGHT_PX: u32 = 21;
    /// Minimum composer body height (~58 px for 2 lines plus padding).
    pub const COMPOSER_MIN_HEIGHT_PX: u32 = 58;
    /// Maximum composer body height (~142 px for 6 lines plus padding).
    pub const COMPOSER_MAX_HEIGHT_PX: u32 = 142;
    /// `HomeMetrics.actionHeight`: 28 px quick-action button height.
    pub const ACTION_HEIGHT_PX: u32 = 28;
    /// Vertical gap between wrapped quick-action button lines at 840 px pane width.
    pub const ACTION_WRAP_V_GAP_PX: u32 = spacing::SM;
    /// `HomeMetrics.dialogMaxWidth`: 560 px maximum width for the window-level `New project` dialog.
    pub const DIALOG_MAX_WIDTH_PX: u32 = 560;
    /// `HomeMetrics.dialogHeaderHeight`: 40 px `surface_bar` dialog header height.
    pub const DIALOG_HEADER_HEIGHT_PX: u32 = 40;
    /// `HomeMetrics.dialogBodyPadding`: 16 px dialog body padding.
    pub const DIALOG_BODY_PADDING_PX: u32 = spacing::XL;
    /// `HomeMetrics.dialogRadius`: 12 px dialog corner radius.
    pub const DIALOG_RADIUS_PX: u32 = radius::XL;
    /// `HomeMetrics.dialogButtonHeight`: 28 px compact dialog button height.
    pub const DIALOG_BUTTON_HEIGHT_PX: u32 = 28;
    /// `HomeMetrics.dialogTopOffset`: 42 px vertical top offset for dialogs and popup pickers.
    pub const DIALOG_TOP_OFFSET_PX: u32 = 42;
    /// `HomeMetrics.modifierGap`: 2 px gap between stacked CUA modifier glyphs (`⌃⇧N` on Linux).
    pub const MODIFIER_GAP_PX: u32 = spacing::HAIRLINE;
    /// Outer top padding inside the Home pane.
    pub const OUTER_PAD_TOP_PX: u32 = spacing::PANEL;
    /// Outer horizontal padding inside the Home pane.
    pub const OUTER_PAD_H_PX: u32 = spacing::PANEL;
    /// Outer bottom padding inside the Home pane.
    pub const OUTER_PAD_BOTTOM_PX: u32 = 26;
    /// Vertical gap between the header and the two-column grid.
    pub const HEADER_TO_GRID_GAP_PX: u32 = spacing::XL;
    /// Vertical gap between composer, quick-action strip, and primary list card.
    pub const LEFT_STACK_GAP_PX: u32 = 14;
    /// Interactive row corner radius (`Radius.lg`, 8 px).
    pub const ROW_RADIUS_PX: u32 = radius::LG;
    /// Passive status/count badge height (20 px).
    pub const BADGE_HEIGHT_PX: u32 = 20;
    /// Outside Home `minga` wordmark size (32 px).
    pub const WORDMARK_SIZE_PX: u32 = 32;
    /// Minimum width for trailing jump indices (`1`..`9`).
    pub const JUMP_KEY_MIN_WIDTH_PX: u32 = 12;
    /// Icon size inside row wells (14 px).
    pub const ROW_ICON_SIZE_PX: u32 = 14;
    /// Icon size inside the 36x36 Project Home hero well (18 px).
    pub const HERO_ICON_SIZE_PX: u32 = 18;
    /// Inline state mark size in chat rows (13 px).
    pub const STATE_MARK_SIZE_PX: u32 = 13;
    /// Inline state mark size inside status badges (11 px).
    pub const BADGE_MARK_SIZE_PX: u32 = 11;
    /// Inline badge/tag icon size (12 px).
    pub const SMALL_ICON_SIZE_PX: u32 = 12;
}

/// `Servus.` onboarding wizard metrics (`docs/design/anatomy.md`, `Onboarding (Servus.)`; planned `OnboardingMetrics` in `ChromeTokens.swift`).
pub mod onboarding {
    use super::{radius, spacing};

    /// `OnboardingMetrics.maxWidth`: 1080 px centered max width inside the wizard pane.
    pub const MAX_WIDTH_PX: u32 = 1080;
    /// `OnboardingMetrics.columnRatio` left weight (`7fr`).
    pub const COLUMN_LEFT_FR: i32 = 7;
    /// Step 2 Appearance left weight (`6fr`, giving `retry.ex` more width without clipping `do`).
    pub const APPEARANCE_COLUMN_LEFT_FR: i32 = 6;
    /// `OnboardingMetrics.columnRatio` right weight (`5fr`).
    pub const COLUMN_RIGHT_FR: i32 = 5;
    /// `Spacing.xxl` (`OnboardingMetrics.columnGap`): 20 px gap between the two columns.
    pub const COLUMN_GAP_PX: u32 = spacing::XXL;
    /// `OnboardingMetrics.collapseWidth`: 840 px pane width breakpoint where 7:5 collapses to single column.
    pub const COLLAPSE_WIDTH_PX: u32 = 840;
    /// `Radius.xl` (`OnboardingMetrics.cardRadius`): 12 px card corner radius.
    pub const CARD_RADIUS_PX: u32 = radius::XL;
    /// `Radius.lg`: 8 px inner preview row and code block corner radius.
    pub const INNER_CARD_RADIUS_PX: u32 = radius::LG;
    /// `Radius.md`: 6 px button, input, and segmented control corner radius.
    pub const BUTTON_RADIUS_PX: u32 = radius::MD;
    /// `Radius.sm`: 4 px passive tag corner radius.
    pub const TAG_RADIUS_PX: u32 = radius::SM;
    /// `OnboardingMetrics.headerHeight`: 36 px `surface_bar` card header and code block header height.
    pub const HEADER_HEIGHT_PX: u32 = 36;
    /// `OnboardingMetrics.footerHeight`: 36 px pinned footer height.
    pub const FOOTER_HEIGHT_PX: u32 = 36;
    /// `OnboardingMetrics.stepOpacityCurrent`: 100% opacity on the active step card.
    pub const STEP_OPACITY_CURRENT: f64 = 1.0;
    /// `OnboardingMetrics.stepOpacityCompleted`: 76% opacity on completed step cards.
    pub const STEP_OPACITY_COMPLETED: f64 = 0.76;
    /// `OnboardingMetrics.stepOpacityFuture`: 36% opacity on upcoming step cards.
    pub const STEP_OPACITY_FUTURE: f64 = 0.36;
    /// `OnboardingMetrics.choiceOpacityUnselected`: 72% resting opacity on unselected Step 1 choice cards (100% on hover).
    pub const CHOICE_OPACITY_UNSELECTED: f64 = 0.72;
    /// `OnboardingMetrics.segmentedHeight`: 28 px standard flush segmented control height (`12 px` label).
    pub const SEGMENTED_HEIGHT_PX: u32 = 28;
    /// `OnboardingMetrics.segmentedCompactHeight`: 24 px compact flush segmented control height (`11 px` label).
    pub const SEGMENTED_COMPACT_HEIGHT_PX: u32 = 24;
    /// `OnboardingMetrics.buttonHeight` (primary): 32 px (`Finish ↩`, `Next`).
    pub const BUTTON_PRIMARY_HEIGHT_PX: u32 = 32;
    /// `OnboardingMetrics.buttonHeight` (secondary): 28 px (`Back`, `Skip with defaults`).
    pub const BUTTON_SECONDARY_HEIGHT_PX: u32 = 28;
    /// `OnboardingMetrics.buttonHeight` (compact): 24 px compact toggle buttons.
    pub const BUTTON_COMPACT_HEIGHT_PX: u32 = 24;
    /// `OnboardingMetrics.modifierGap`: 2 px gap between CUA modifier glyphs (`⌃`, `⇧`, `⌥`, `↩`).
    pub const MODIFIER_GAP_PX: u32 = spacing::HAIRLINE;
    /// `Chrome_Onboarding_Core.dc.html`: 40 px italic serif `minga` wordmark in header.
    pub const WORDMARK_SIZE_PX: u32 = 40;
    /// `Chrome_Onboarding_Core.dc.html`: 24 px italic serif `Servus.` greeting in header.
    pub const GREETING_SIZE_PX: u32 = 24;
    /// `Chrome_Onboarding_Core.dc.html`: 20x20 px step number or completion checkmark badge.
    pub const STEP_BADGE_SIZE_PX: u32 = 20;
    /// `Chrome_Onboarding_Core.dc.html`: 16x16 px radio outer ring on Step 1 choice cards.
    pub const RADIO_SIZE_PX: u32 = 16;
    /// `Chrome_Onboarding_Core.dc.html`: 8x8 px radio inner dot on selected Step 1 choice card.
    pub const RADIO_DOT_SIZE_PX: u32 = 8;
    /// Step 2 mini theme preview swatch height.
    pub const SWATCH_HEIGHT_PX: u32 = 44;
    /// Step 2 twist gutter width beside code sample rows.
    pub const TWIST_GUTTER_WIDTH_PX: u32 = 10;
    /// Minimum editable font size (pt).
    pub const MIN_FONT_SIZE: u8 = 6;
    /// Maximum editable font size (pt).
    pub const MAX_FONT_SIZE: u8 = 72;
    /// Character width hint for the inline editable font-size field.
    pub const STEPPER_VALUE_WIDTH_CHARS: i32 = 3;
    /// Step 3 monochrome plugin icon well size (`28x28 px`, `Radius.md`).
    pub const AI_ICON_WELL_SIZE_PX: u32 = 28;
    /// Step 3 compact checkbox size (`15x15 px`, `Radius.sm`).
    pub const AI_CHECKBOX_SIZE_PX: u32 = 15;
    /// Duration the `Copy` button displays `Copied ✓` before reverting.
    pub const COPY_FEEDBACK_MS: u64 = 1500;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn type_steps_grow_and_have_distinct_names() {
        let sizes: Vec<u32> = TypeStep::ALL.iter().map(|s| s.px()).collect();
        assert!(sizes.windows(2).all(|w| w[0] < w[1]));
        let mut names: Vec<&str> = TypeStep::ALL.iter().map(|s| s.name()).collect();
        names.sort_unstable();
        names.dedup();
        assert_eq!(names.len(), TypeStep::ALL.len());
    }

    #[test]
    fn home_metrics_match_anatomy_md() {
        assert_eq!(home::MAX_WIDTH_PX, 1100);
        assert_eq!((home::COLUMN_LEFT_FR, home::COLUMN_RIGHT_FR), (7, 5));
        assert_eq!(home::COLUMN_GAP_PX, 20);
        assert_eq!(home::COLLAPSE_WIDTH_PX, 840);
        assert_eq!(home::CARD_RADIUS_PX, 12);
        assert_eq!(home::CARD_HEADER_HEIGHT_PX, 36);
        assert_eq!(home::CARD_FOOTER_HEIGHT_PX, 36);
        assert_eq!(home::ROW_WELL_SIZE_PX, 28);
        assert_eq!(home::HERO_WELL_SIZE_PX, 36);
        assert_eq!(home::CHATS_MIN_HEIGHT_PX, 420);
        assert_eq!(home::LEADING_BAR_WIDTH_PX, 3);
        assert_eq!(
            (
                home::COMPOSER_PAD_TOP_PX,
                home::COMPOSER_PAD_RIGHT_PX,
                home::COMPOSER_PAD_BOTTOM_PX,
                home::COMPOSER_PAD_LEFT_PX
            ),
            (14, 16, 6, 16)
        );
        assert_eq!(home::COMPOSER_SEND_SIZE_PX, 24);
        assert_eq!((home::COMPOSER_MIN_LINES, home::COMPOSER_MAX_LINES), (2, 6));
        assert_eq!(home::COMPOSER_MIN_HEIGHT_PX, 58);
        assert_eq!(home::COMPOSER_MAX_HEIGHT_PX, 142);
        assert_eq!(home::ACTION_HEIGHT_PX, 28);
        assert_eq!(home::ACTION_WRAP_V_GAP_PX, 6);
        assert_eq!(home::DIALOG_MAX_WIDTH_PX, 560);
        assert_eq!(home::DIALOG_HEADER_HEIGHT_PX, 40);
        assert_eq!(home::DIALOG_BODY_PADDING_PX, 16);
        assert_eq!(home::DIALOG_RADIUS_PX, 12);
        assert_eq!(home::DIALOG_BUTTON_HEIGHT_PX, 28);
        assert_eq!(home::MODIFIER_GAP_PX, 2);
    }

    #[test]
    fn onboarding_metrics_match_anatomy_md() {
        assert_eq!(onboarding::MAX_WIDTH_PX, 1080);
        assert_eq!(
            (onboarding::COLUMN_LEFT_FR, onboarding::COLUMN_RIGHT_FR),
            (7, 5)
        );
        assert_eq!(
            (
                onboarding::APPEARANCE_COLUMN_LEFT_FR,
                onboarding::COLUMN_RIGHT_FR
            ),
            (6, 5)
        );
        assert_eq!(onboarding::COLUMN_GAP_PX, 20);
        assert_eq!(onboarding::COLLAPSE_WIDTH_PX, 840);
        assert_eq!(onboarding::CARD_RADIUS_PX, 12);
        assert_eq!(onboarding::INNER_CARD_RADIUS_PX, 8);
        assert_eq!(onboarding::BUTTON_RADIUS_PX, 6);
        assert_eq!(onboarding::TAG_RADIUS_PX, 4);
        assert_eq!(onboarding::HEADER_HEIGHT_PX, 36);
        assert_eq!(onboarding::FOOTER_HEIGHT_PX, 36);
        assert_eq!(onboarding::STEP_OPACITY_CURRENT, 1.0);
        assert_eq!(onboarding::STEP_OPACITY_COMPLETED, 0.76);
        assert_eq!(onboarding::STEP_OPACITY_FUTURE, 0.36);
        assert_eq!(onboarding::CHOICE_OPACITY_UNSELECTED, 0.72);
        assert_eq!(onboarding::SEGMENTED_HEIGHT_PX, 28);
        assert_eq!(onboarding::SEGMENTED_COMPACT_HEIGHT_PX, 24);
        assert_eq!(onboarding::BUTTON_PRIMARY_HEIGHT_PX, 32);
        assert_eq!(onboarding::BUTTON_SECONDARY_HEIGHT_PX, 28);
        assert_eq!(onboarding::BUTTON_COMPACT_HEIGHT_PX, 24);
        assert_eq!(onboarding::MODIFIER_GAP_PX, 2);
        assert_eq!(
            (onboarding::MIN_FONT_SIZE, onboarding::MAX_FONT_SIZE),
            (6, 72)
        );
    }
}
