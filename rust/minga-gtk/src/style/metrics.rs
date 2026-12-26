//! Spacing, corner radius and type steps, carried by hand from the macOS app.
//!
//! `docs/design_tokens.toml` holds roles, not these values, so each one is copied here from `macos/Sources/Views/Shared/ChromeTokens.swift` and cites the Swift name it came from. A macOS point is one GTK CSS pixel at scale 1. Change a value only when the Swift file changes.

/// The Swift file every value in this module came from.
pub const SOURCE: &str = "macos/Sources/Views/Shared/ChromeTokens.swift";

/// Chrome gaps, from `enum Spacing`.
pub mod spacing {
    /// `Spacing.pixel`: optical separation for compact badges and rules.
    pub const PIXEL: u32 = 1;
    /// `Spacing.hairline`: badge internals and tight vertical rhythm.
    pub const HAIRLINE: u32 = 2;
    /// `Spacing.xs`: tight inline groups.
    pub const XS: u32 = 4;
    /// `Spacing.sm`: compact row gaps and vertical control padding.
    pub const SM: u32 = 6;
    /// `Spacing.md`: default control gaps and insets.
    pub const MD: u32 = 8;
    /// `Spacing.lg`: comfortable rows and panel insets.
    pub const LG: u32 = 12;
    /// `Spacing.xl`: separation between groups.
    pub const XL: u32 = 16;
    /// `Spacing.xxl`: section padding.
    pub const XXL: u32 = 20;
    /// `Spacing.panel`: spacious empty-state and dialog insets.
    pub const PANEL: u32 = 24;
    /// `Spacing.section`: major section breaks.
    pub const SECTION: u32 = 32;
}

/// Chrome corner treatments, from `enum Radius`.
pub mod radius {
    /// `Radius.accent`: a narrow active-row accent, not a rounded card.
    pub const ACCENT: u32 = 1;
    /// `Radius.sm`: compact rows, badges and fields.
    pub const SM: u32 = 4;
    /// `Radius.md`: small panels and controls.
    pub const MD: u32 = 6;
    /// `Radius.lg`: overlays and cards.
    pub const LG: u32 = 8;
    /// `Radius.xl`: large cards and prompt capsules.
    pub const XL: u32 = 12;
}

/// The least height of a clickable row: `EmptyStateMetrics.actionPitch`, "every clickable row is at least 24pt tall".
pub const ROW_PITCH: u32 = 24;

/// Shared measurements and background fills for bottom list drawers (`macos/Sources/Views/EditorChrome/ListDrawerChrome.swift`).
pub mod list_drawer {
    use super::{TypeStep, spacing};

    /// `ListDrawerMetrics.headerHeight`: 42 px header band for a 24 px pill with 9 px above and below.
    pub const HEADER_HEIGHT_PX: u32 = 42;
    /// `ListDrawerMetrics.headerGap`: 10 px between header items.
    pub const HEADER_GAP_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `ListDrawerMetrics.sideInset`: 16 px shared horizontal rail for drawer headers and rows.
    pub const SIDE_INSET_PX: u32 = spacing::XL;
    /// `ListDrawerMetrics.pillHeight`: 24 px header and action pills.
    pub const PILL_HEIGHT_PX: u32 = 24;
    /// `ListDrawerMetrics.pillSide`: 10 px horizontal inner padding inside a header button.
    pub const PILL_SIDE_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `ListDrawerMetrics.rowHeight`: 32 px minimum list row height.
    pub const ROW_HEIGHT_PX: u32 = 32;
    /// `ListDrawerMetrics.rowGap`: 2 px hairline gap between adjacent rows.
    pub const ROW_GAP_PX: u32 = spacing::HAIRLINE;
    /// `ListDrawerMetrics.selectionEdgeWidth`: 3 px flush leading edge stripe.
    pub const SELECTION_EDGE_WIDTH_PX: u32 = 3;
    /// `ListDrawerMetrics.iconWidth`: 14 px leading icon column width.
    pub const ICON_WIDTH_PX: u32 = TypeStep::Title.px();
    /// `ListDrawerMetrics.chipSide`: 7 px horizontal padding for metadata chips.
    pub const CHIP_SIDE_PX: u32 = spacing::MD - spacing::PIXEL;
    /// `ListDrawerMetrics.monoLineHeight`: 18 px line pitch for 12 px monospaced output and diff lines.
    pub const MONO_LINE_HEIGHT_PX: u32 = 18;
    /// `ListDrawerMetrics.dividerHitHeight`: 5 px resize hit target over the 1 px top divider.
    pub const DIVIDER_HIT_HEIGHT_PX: u32 = 5;
    /// `ListDrawerMetrics.minimumHeight`: 96 px minimum height of a bottom list drawer.
    pub const MINIMUM_HEIGHT_PX: u32 = 96;
    /// `ListDrawerMetrics.defaultShare`: 40% default height share of the editor column.
    pub const DEFAULT_SHARE: f64 = 0.4;
    /// `ListDrawerMetrics.minimumShare`: 15% minimum resize share.
    pub const MINIMUM_SHARE: f64 = 0.15;
    /// `ListDrawerMetrics.maximumShare`: 70% maximum resize share.
    pub const MAXIMUM_SHARE: f64 = 0.7;

    /// `ListDrawerFill.row`: faint full-width row fill over the drawer surface.
    pub const FILL_ROW: f64 = 0.035;
    /// `ListDrawerFill.header`: tinted header band fill over the drawer surface.
    pub const FILL_HEADER: f64 = 0.045;
    /// `ListDrawerFill.chip`: rounded header pill and row action pill fill.
    pub const FILL_CHIP: f64 = 0.08;
    /// `ListDrawerFill.tint`: attention row tint (`NeedsYou`, `Failed`).
    pub const FILL_TINT: f64 = 0.12;
    /// `ListDrawerFill.selected`: selected row highlight opacity.
    pub const FILL_SELECTED: f64 = 0.45;
}

/// Shared measurements for the 32 px split pane header rail (`PaneHeaderMetrics` in `ChromeTokens.swift`).
pub mod pane_header {
    use super::{TypeStep, spacing};

    /// `PaneHeaderMetrics.height`: 32 px flat Xcode-style Jump Bar height.
    pub const HEIGHT_PX: u32 = spacing::SECTION;
    /// `PaneHeaderMetrics.railPaddingH`: 16 px horizontal rail inset.
    pub const RAIL_PADDING_H_PX: u32 = spacing::XL;
    /// `PaneHeaderMetrics.iconSize`: 14 px header icon size.
    pub const ICON_SIZE_PX: u32 = TypeStep::Title.px();
    /// `PaneHeaderMetrics.breadcrumbIconSize`: 12 px folder breadcrumb icon size.
    pub const BREADCRUMB_ICON_SIZE_PX: u32 = TypeStep::Body.px();
    /// `PaneHeaderMetrics.breadcrumbChevronSize`: 10 px breadcrumb chevron size.
    pub const BREADCRUMB_CHEVRON_SIZE_PX: u32 = TypeStep::Caption.px();
    /// `PaneHeaderMetrics.breadcrumbGap`: 4 px spacing between breadcrumb segments and chevrons.
    pub const BREADCRUMB_GAP_PX: u32 = spacing::XS;
    /// `PaneHeaderMetrics.iconToTitleGap`: 8 px gap between icon and title.
    pub const ICON_TO_TITLE_GAP_PX: u32 = spacing::MD;
    /// `PaneHeaderMetrics.secondaryToMetaGap`: 8 px gap between file identity and review badge.
    pub const SECONDARY_TO_META_GAP_PX: u32 = spacing::MD;
    /// `PaneHeaderMetrics.modifiedDotSize`: 5 px dot diameter.
    pub const MODIFIED_DOT_SIZE_PX: u32 = 5;
    /// `PaneHeaderMetrics.hairlineHeight`: 1 px hairline divider height.
    pub const HAIRLINE_HEIGHT_PX: u32 = spacing::PIXEL;
    /// `PaneHeaderMetrics.focusUnderlineHeight`: 2 px bottom focus underline height.
    pub const FOCUS_UNDERLINE_HEIGHT_PX: u32 = spacing::HAIRLINE;
    /// `PaneHeaderMetrics.focusedSurfaceBarTintOpacity`: 60% surface bar tint over surface when focused.
    pub const FOCUSED_SURFACE_BAR_TINT_OPACITY: f64 = 0.60;
    /// `PaneHeaderMetrics.unfocusedReviewOpacity`: 75% title text opacity when unfocused.
    pub const UNFOCUSED_REVIEW_OPACITY: f64 = 0.75;
    /// `PaneHeaderMetrics.unfocusedHairlineOpacity`: 35% border opacity for bottom hairlines.
    pub const UNFOCUSED_HAIRLINE_OPACITY: f64 = 0.35;
    /// `PaneHeaderMetrics.breadcrumbChevronOpacity`: 55% chevron opacity between segments.
    pub const BREADCRUMB_CHEVRON_OPACITY: f64 = 0.55;
}

/// Direction A Review sidebar measurements (`TaskReviewMetrics` in `ChromeTokens.swift` and `TaskReviewFit.rowPitch` in `TaskReviewPaneState.swift`).
pub mod task_review {
    use super::{pane_header, radius, spacing};

    /// `TaskReviewFit.rowPitch`: 28 px native list row pitch.
    pub const ROW_PITCH_PX: u32 = 28;
    /// `TaskReviewMetrics.headerPaddingH`: 16 px horizontal inset for the 32 px Review header rail.
    pub const HEADER_PADDING_H_PX: u32 = pane_header::RAIL_PADDING_H_PX;
    /// `TaskReviewMetrics.cardOuterMarginH`: 12 px horizontal outer inset around the Task Summary card and Decision Pill Bar.
    pub const CARD_OUTER_MARGIN_H_PX: u32 = spacing::LG;
    /// `TaskReviewMetrics.cardOuterMarginTop`: 10 px top inset above the Task Summary card.
    pub const CARD_OUTER_MARGIN_TOP_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `TaskReviewMetrics.cardPaddingH`: 12 px inner horizontal padding inside the Task Summary card.
    pub const CARD_PADDING_H_PX: u32 = spacing::LG;
    /// `TaskReviewMetrics.cardPaddingV`: 10 px inner vertical padding inside the Task Summary card.
    pub const CARD_PADDING_V_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `TaskReviewMetrics.cardRadius`: 8 px corner radius of the recessed Task Summary card.
    pub const CARD_RADIUS_PX: u32 = radius::LG;
    /// `TaskReviewMetrics.progressBarHeight`: 3 px slim segmented progress bar height.
    pub const PROGRESS_BAR_HEIGHT_PX: u32 = 3;
    /// `TaskReviewMetrics.pillHeight`: 25 px height of clickable decision pills in the pinned action bar.
    pub const PILL_HEIGHT_PX: u32 = 25;
    /// `TaskReviewMetrics.pillPaddingH`: 8 px horizontal inner padding of decision pills.
    pub const PILL_PADDING_H_PX: u32 = spacing::MD;
    /// `TaskReviewMetrics.pillGap`: 6 px gap between decision pills.
    pub const PILL_GAP_PX: u32 = spacing::SM;
    /// `TaskReviewMetrics.overflowButtonSize`: 22 px hit size for the overflow menu button and Close pill in the header rail.
    pub const OVERFLOW_BUTTON_SIZE_PX: u32 = 22;
    /// `TaskReviewMetrics.keyColumnMinWidth`: 17 px minimum width of the aligned monospaced shortcut key column.
    pub const KEY_COLUMN_MIN_WIDTH_PX: u32 = 17;
    /// `TaskReviewMetrics.pendingDotSize`: 5 px pending dot diameter on unreviewed hunk rows.
    pub const PENDING_DOT_SIZE_PX: u32 = pane_header::MODIFIED_DOT_SIZE_PX;
    /// `TaskReviewMetrics.hunkLeading`: 32 px leading indent for hunk rows beneath a file row.
    pub const HUNK_LEADING_PX: u32 = spacing::SECTION;
    /// `TaskReviewMetrics.diffContainerRadius`: 6 px corner radius of the recessed inline diff container and pills.
    pub const DIFF_CONTAINER_RADIUS_PX: u32 = radius::MD;
    /// `TaskReviewMetrics.diffLineHeight`: 20 px height of one diff line inside the grouped horizontal scroll box.
    pub const DIFF_LINE_HEIGHT_PX: u32 = 20;
    /// `TaskReviewMetrics.pillBarMarginBottom`: 10 px outer margin below the Decision Pill Bar before the pinned bottom hairline.
    pub const PILL_BAR_MARGIN_BOTTOM_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `TaskReviewMetrics.estimatedPinnedHeight`: 172 px conservative pinned-top height fallback before the first geometry measurement pass.
    pub const ESTIMATED_PINNED_HEIGHT_PX: u32 = 172;
}

/// Conversation rail, sticky prompt bar, and milestone metrics (`ConversationMetrics` in `ChromeTokens.swift`).
pub mod conversation {
    use super::spacing;

    /// `ConversationMetrics.readingMaxWidth`: 760 px centered reading column max width.
    pub const READING_MAX_WIDTH_PX: u32 = 760;
    /// `ConversationMetrics.cardRadius`: 10 px corner radius for popup panels, cards, and modals.
    pub const CARD_RADIUS_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `ConversationMetrics.proseFontSize`: 13.5 px answer prose and user prompt size.
    pub const PROSE_FONT_SIZE_PX: &str = "13.5px";
    /// `ConversationMetrics.proseLineHeight`: 21.5 px line height for 13.5 px prose.
    pub const PROSE_LINE_HEIGHT_PX: &str = "21.5px";
    /// `ConversationMetrics.proseOpacity`: 0.78 regular prose opacity so semibold and headings stay at 100%.
    pub const PROSE_OPACITY: f64 = 0.78;
    /// `ConversationMetrics.proseLineSpacing`: 5 px gap between separate prose lines inside a paragraph.
    pub const PROSE_LINE_GAP_PX: u32 = spacing::XS + spacing::PIXEL;
    /// `ConversationMetrics.paragraphGap`: 12 px vertical gap between adjacent prose paragraphs.
    pub const PARAGRAPH_GAP_PX: u32 = spacing::LG;
    /// `ConversationMetrics.listItemGap`: 6 px vertical gap between adjacent list items.
    pub const LIST_ITEM_GAP_PX: u32 = spacing::SM;
    /// `ConversationMetrics.listBeforeGap`: 10 px vertical gap before a list.
    pub const LIST_BEFORE_GAP_PX: u32 = spacing::MD + spacing::HAIRLINE;
    /// `ConversationMetrics.listAfterGap`: 14 px vertical gap after a list.
    pub const LIST_AFTER_GAP_PX: u32 = spacing::LG + spacing::HAIRLINE;
    /// `ConversationMetrics.headingBeforeGap`: 16 px vertical gap before a heading.
    pub const HEADING_BEFORE_GAP_PX: u32 = spacing::XL;
    /// `ConversationMetrics.headingAfterGap`: 8 px vertical gap after a heading.
    pub const HEADING_AFTER_GAP_PX: u32 = spacing::MD;
    /// `ConversationMetrics.listIndentStep`: 16 px hanging-indent marker column and nested indent step.
    pub const LIST_INDENT_STEP_PX: u32 = spacing::XL;
    /// `ConversationMetrics.listMarkerOpacity`: 0.35 muted bullet and ordinal marker opacity.
    pub const LIST_MARKER_OPACITY: f64 = 0.35;
    /// `ConversationMetrics.userCardFillOpacity`: 0.52 neutral `surface_raised` fill opacity for user prompts.
    pub const USER_CARD_FILL_OPACITY: f64 = 0.52;
    /// `ConversationMetrics.userCardFillOpacityLight`: 0.28 softer `surface_raised` fill opacity for user prompts on light themes.
    pub const USER_CARD_FILL_OPACITY_LIGHT: f64 = 0.28;
    /// `ConversationMetrics.userCardBorderOpacity`: 0.18 hairline neutral border opacity for user prompts.
    pub const USER_CARD_BORDER_OPACITY: f64 = 0.18;
    /// `ConversationMetrics.userCardBorderOpacityLight`: 0.24 softer hairline neutral border opacity for user prompts on light themes.
    pub const USER_CARD_BORDER_OPACITY_LIGHT: f64 = 0.24;
    /// `ConversationMetrics.approvalEdgeWidth`: 2.5 px leading `needs_you` bar on focused approval cards.
    pub const APPROVAL_EDGE_WIDTH_PX: &str = "2.5px";
    /// `ConversationMetrics.approvalFocusedTintOpacity`: 0.065 subtle `needs_you` wash on active approval cards.
    pub const APPROVAL_FOCUSED_TINT_OPACITY: f64 = 0.065;
    /// `ConversationMetrics.approvalBorderOpacity`: 0.38 warm `needs_you` border opacity while the composer holds focus.
    pub const APPROVAL_BORDER_OPACITY: f64 = 0.38;
    /// `ConversationMetrics.approvalUnfocusedBorderOpacity`: 0.45 muted border opacity on unfocused approval cards.
    pub const APPROVAL_UNFOCUSED_BORDER_OPACITY: f64 = 0.45;
    /// `ConversationMetrics.questionOptionFontSize`: 12.5 px option label size in the question card.
    pub const QUESTION_OPTION_FONT_SIZE_PX: &str = "12.5px";

    /// `ConversationMetrics.railMaxHeight`: 240 px maximum scroll height for the expanded activity rail body.
    pub const RAIL_MAX_HEIGHT_PX: u32 = 240;
    /// `ConversationMetrics.railRuleWidth`: 1.5 px subtle left rule width for expanded activity rails.
    pub const RAIL_RULE_WIDTH_PX: &str = "1.5px";
    /// `ConversationMetrics.railHeaderPaddingV`: 4 px vertical padding inside the quiet borderless disclosure line.
    pub const RAIL_HEADER_PADDING_V_PX: u32 = spacing::XS;
    /// `ConversationMetrics.railBodyPaddingTop`: 6 px top padding inside the expanded activity rail body.
    pub const RAIL_BODY_PADDING_TOP_PX: u32 = spacing::SM;
    /// `ConversationMetrics.railBodyPaddingBottom`: 6 px bottom padding inside the expanded activity rail body.
    pub const RAIL_BODY_PADDING_BOTTOM_PX: u32 = spacing::SM;
    /// `ConversationMetrics.railRowMinHeight`: 24 px minimum row height for compact steps inside an activity rail.
    pub const RAIL_ROW_MIN_HEIGHT_PX: u32 = 24;
    /// `ConversationMetrics.stickyBarPaddingV`: 6 px vertical padding inside the sticky prompt anchor bar.
    pub const STICKY_BAR_PADDING_V_PX: u32 = spacing::SM;
    /// `ConversationMetrics.stickyBarPaddingH`: 12 px horizontal padding inside the sticky prompt anchor bar.
    pub const STICKY_BAR_PADDING_H_PX: u32 = spacing::LG;
    /// `ConversationMetrics.milestoneMaxLength`: 72 chars maximum stripped length for short single-line system milestones.
    pub const MILESTONE_MAX_LENGTH: usize = 72;
    /// `ConversationMetrics.timeGapThresholdMs`: 900,000 ms (15 min) gap threshold before a relative-time divider appears.
    pub const TIME_GAP_THRESHOLD_MS: u64 = 15 * 60 * 1_000;
    /// `ConversationMetrics.dividerRuleOpacity`: 0.11 subtle hairline opacity for centered milestone and relative-time dividers.
    pub const DIVIDER_RULE_OPACITY: f64 = 0.11;
    /// `ConversationMetrics.hoverMetaPillOpacity`: 0.92 backing opacity for the hover-only timestamp and usage pill.
    pub const HOVER_META_PILL_OPACITY: f64 = 0.92;
    /// `ConversationMetrics.hoverMetaBorderOpacity`: 0.35 hairline border opacity for the hover-only timestamp and usage pill.
    pub const HOVER_META_BORDER_OPACITY: f64 = 0.35;
    /// `ConversationMetrics.focusBarWidth`: 2.5 px leading focus accent bar width on keyboard-focused transcript items.
    pub const FOCUS_BAR_WIDTH_PX: &str = "2.5px";
    /// `ConversationMetrics.focusWashOpacity`: 0.06 subtle focus wash opacity behind keyboard-focused transcript items.
    pub const FOCUS_WASH_OPACITY: f64 = 0.06;
    /// `ConversationMetrics.focusRailWashOpacity`: 0.06 subtle focus wash opacity behind keyboard-focused activity rails.
    pub const FOCUS_RAIL_WASH_OPACITY: f64 = 0.06;
    /// `ConversationMetrics.focusBorderOpacity`: 0.65 focus border opacity on keyboard-focused user prompt cards.
    pub const FOCUS_BORDER_OPACITY: f64 = 0.65;
}

/// Act menu overlay measurements (`macos/Sources/Views/Overlays/ActMenuOverlay.swift`).
pub mod act_menu {
    use super::{spacing, task_review};

    /// Minimum panel width (`docs/design/anatomy.md`, Popover and menu).
    pub const MIN_WIDTH_PX: u32 = 280;
    /// Maximum panel width (`ActMenuOverlay.swift:21`, `min(420, size.width - 2 * Spacing.md)`).
    pub const MAX_WIDTH_PX: u32 = 420;
    /// Window edge clamp inset (`ActMenuOverlay.swift:21, 33`, `Spacing.md`).
    pub const WINDOW_INSET_PX: u32 = spacing::MD;
    /// Vertical gap between anchor rect and panel (`ActMenuOverlay.swift:33`, `Spacing.xs`).
    pub const ANCHOR_GAP_PX: u32 = spacing::XS;
    /// Leading role accent edge width (`ActMenuOverlay.swift:158`, `Spacing.hairline + Spacing.pixel`).
    pub const EDGE_WIDTH_PX: u32 = spacing::HAIRLINE + spacing::PIXEL;
    /// Minimum height of a decision bar card (`ActMenuOverlay.swift:363`).
    pub const DECISION_MIN_HEIGHT_PX: u32 = 48;
    /// Minimum height of a list action row (`ActMenuOverlay.swift:363`).
    pub const ROW_MIN_HEIGHT_PX: u32 = 28;
    /// Leading key column minimum width in decision cards (`ActMenuOverlay.swift:288`, `TaskReviewMetrics.keyColumnMinWidth`).
    pub const DECISION_KEY_WIDTH_PX: u32 = task_review::KEY_COLUMN_MIN_WIDTH_PX;
    /// Leading key column minimum width in list rows (`ActMenuOverlay.swift:267`, `Spacing.panel`).
    pub const ROW_KEY_WIDTH_PX: u32 = spacing::PANEL;
    /// Leading detail indent under decision cards (`ActMenuOverlay.swift:302`, `TaskReviewMetrics.keyColumnMinWidth + Spacing.md`).
    pub const DECISION_DETAIL_INDENT_PX: u32 = task_review::KEY_COLUMN_MIN_WIDTH_PX + spacing::MD;
    /// Selected list row accent stripe width (`ActMenuOverlay.swift:389`, `Spacing.hairline`).
    pub const ROW_STRIPE_WIDTH_PX: u32 = spacing::HAIRLINE;
    /// Selected list row accent stripe leading inset (`ActMenuOverlay.swift:390`, `Spacing.xs`).
    pub const ROW_STRIPE_INSET_PX: u32 = spacing::XS;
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

/// A named chrome text size, from `Typography.Step`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TypeStep {
    Tiny,
    Symbol,
    Micro,
    Caption,
    Small,
    Body,
    Emphasis,
    Title,
    Toolbar,
    Heading,
    Illustration,
    Completion,
    Action,
}

impl TypeStep {
    /// Every step, smallest first, in the order `Typography.Step` declares them.
    pub const ALL: [TypeStep; 13] = [
        TypeStep::Tiny,
        TypeStep::Symbol,
        TypeStep::Micro,
        TypeStep::Caption,
        TypeStep::Small,
        TypeStep::Body,
        TypeStep::Emphasis,
        TypeStep::Title,
        TypeStep::Toolbar,
        TypeStep::Heading,
        TypeStep::Illustration,
        TypeStep::Completion,
        TypeStep::Action,
    ];

    /// The size in points (`Typography.Step.rawValue`), which is also CSS pixels.
    pub const fn px(self) -> u32 {
        match self {
            TypeStep::Tiny => 7,
            TypeStep::Symbol => 8,
            TypeStep::Micro => 9,
            TypeStep::Caption => 10,
            TypeStep::Small => 11,
            TypeStep::Body => 12,
            TypeStep::Emphasis => 13,
            TypeStep::Title => 14,
            TypeStep::Toolbar => 15,
            TypeStep::Heading => 16,
            TypeStep::Illustration => 20,
            TypeStep::Completion => 22,
            TypeStep::Action => 24,
        }
    }

    /// The Swift case name, which is also the style class suffix: `minga-text-body`.
    pub const fn name(self) -> &'static str {
        match self {
            TypeStep::Tiny => "tiny",
            TypeStep::Symbol => "symbol",
            TypeStep::Micro => "micro",
            TypeStep::Caption => "caption",
            TypeStep::Small => "small",
            TypeStep::Body => "body",
            TypeStep::Emphasis => "emphasis",
            TypeStep::Title => "title",
            TypeStep::Toolbar => "toolbar",
            TypeStep::Heading => "heading",
            TypeStep::Illustration => "illustration",
            TypeStep::Completion => "completion",
            TypeStep::Action => "action",
        }
    }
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

    /// The body of the Swift declaration that starts with `header`, up to the closing brace at `indent`.
    fn block<'a>(swift: &'a str, header: &str, indent: &str) -> &'a str {
        let start = swift
            .find(header)
            .unwrap_or_else(|| panic!("ChromeTokens.swift has no `{header}`"));
        let rest = &swift[start..];
        let end = rest
            .find(&format!("\n{indent}}}\n"))
            .expect("the declaration closes");
        &rest[..=end]
    }

    #[test]
    fn values_match_chrome_tokens_swift() {
        let swift = include_str!("../../../../macos/Sources/Views/Shared/ChromeTokens.swift");

        let step = block(swift, "public enum Step", "    ");
        for step_case in TypeStep::ALL {
            let line = format!("case {} = {}\n", step_case.name(), step_case.px());
            assert!(step.contains(&line), "Typography.Step has no `{line}`");
        }

        let spacing_block = block(swift, "public enum Spacing", "");
        let pairs = [
            ("pixel", spacing::PIXEL),
            ("hairline", spacing::HAIRLINE),
            ("xs", spacing::XS),
            ("sm", spacing::SM),
            ("md", spacing::MD),
            ("lg", spacing::LG),
            ("xl", spacing::XL),
            ("xxl", spacing::XXL),
            ("panel", spacing::PANEL),
            ("section", spacing::SECTION),
        ];
        for (name, px) in pairs {
            let line = format!("static let {name}: CGFloat = {px}\n");
            assert!(spacing_block.contains(&line), "Spacing has no `{line}`");
        }

        let radius_block = block(swift, "public enum Radius", "");
        let pairs = [
            ("accent", radius::ACCENT),
            ("sm", radius::SM),
            ("md", radius::MD),
            ("lg", radius::LG),
            ("xl", radius::XL),
        ];
        for (name, px) in pairs {
            let line = format!("static let {name}: CGFloat = {px}\n");
            assert!(radius_block.contains(&line), "Radius has no `{line}`");
        }

        let empty = block(swift, "public enum EmptyStateMetrics", "");
        let line = format!("static let actionPitch: CGFloat = {ROW_PITCH}\n");
        assert!(empty.contains(&line), "EmptyStateMetrics has no `{line}`");
    }

    #[test]
    fn values_match_list_drawer_chrome_swift() {
        let swift =
            include_str!("../../../../macos/Sources/Views/EditorChrome/ListDrawerChrome.swift");

        let fill = block(swift, "enum ListDrawerFill", "");
        for (name, val) in [
            ("row", list_drawer::FILL_ROW),
            ("header", list_drawer::FILL_HEADER),
            ("chip", list_drawer::FILL_CHIP),
            ("tint", list_drawer::FILL_TINT),
            ("selected", list_drawer::FILL_SELECTED),
        ] {
            let line = format!("static let {name} = {val}\n");
            assert!(fill.contains(&line), "ListDrawerFill has no `{line}`");
        }

        let metrics = block(swift, "enum ListDrawerMetrics", "");
        for line in [
            format!(
                "static let headerHeight: CGFloat = {}\n",
                list_drawer::HEADER_HEIGHT_PX
            ),
            format!(
                "static let rowHeight: CGFloat = {}\n",
                list_drawer::ROW_HEIGHT_PX
            ),
            format!(
                "static let selectionEdgeWidth: CGFloat = {}\n",
                list_drawer::SELECTION_EDGE_WIDTH_PX
            ),
            format!(
                "static let monoLineHeight: CGFloat = {}\n",
                list_drawer::MONO_LINE_HEIGHT_PX
            ),
            format!(
                "static let dividerHitHeight: CGFloat = {}\n",
                list_drawer::DIVIDER_HIT_HEIGHT_PX
            ),
            format!(
                "static let minimumHeight: CGFloat = {}\n",
                list_drawer::MINIMUM_HEIGHT_PX
            ),
            format!(
                "static let defaultShare: CGFloat = {}\n",
                list_drawer::DEFAULT_SHARE
            ),
            format!(
                "static let minimumShare: CGFloat = {}\n",
                list_drawer::MINIMUM_SHARE
            ),
            format!(
                "static let maximumShare: CGFloat = {}\n",
                list_drawer::MAXIMUM_SHARE
            ),
        ] {
            assert!(metrics.contains(&line), "ListDrawerMetrics has no `{line}`");
        }
    }

    #[test]
    fn values_match_task_review_tokens_swift() {
        let swift = include_str!("../../../../macos/Sources/Views/Shared/ChromeTokens.swift");
        let pane_state =
            include_str!("../../../../macos/Sources/Views/EditorChrome/TaskReviewPaneState.swift");

        let pane_header_block = block(swift, "public enum PaneHeaderMetrics", "");
        for line in [
            "static let height: CGFloat = Spacing.section\n".to_string(),
            "static let railPaddingH: CGFloat = Spacing.xl\n".to_string(),
            "static let iconSize: CGFloat = Typography.Step.title.rawValue\n".to_string(),
            "static let breadcrumbIconSize: CGFloat = Typography.Step.body.rawValue\n".to_string(),
            "static let breadcrumbChevronSize: CGFloat = Typography.Step.caption.rawValue\n"
                .to_string(),
            "static let breadcrumbGap: CGFloat = Spacing.xs\n".to_string(),
            "static let iconToTitleGap: CGFloat = Spacing.md\n".to_string(),
            "static let secondaryToMetaGap: CGFloat = Spacing.md\n".to_string(),
            format!(
                "static let modifiedDotSize: CGFloat = {}\n",
                pane_header::MODIFIED_DOT_SIZE_PX
            ),
            "static let hairlineHeight: CGFloat = Spacing.pixel\n".to_string(),
            "static let focusUnderlineHeight: CGFloat = Spacing.hairline\n".to_string(),
            format!(
                "static let focusedSurfaceBarTintOpacity = {:.2}\n",
                pane_header::FOCUSED_SURFACE_BAR_TINT_OPACITY
            ),
            format!(
                "static let unfocusedReviewOpacity = {:.2}\n",
                pane_header::UNFOCUSED_REVIEW_OPACITY
            ),
            format!(
                "static let unfocusedHairlineOpacity = {:.2}\n",
                pane_header::UNFOCUSED_HAIRLINE_OPACITY
            ),
            format!(
                "static let breadcrumbChevronOpacity = {:.2}\n",
                pane_header::BREADCRUMB_CHEVRON_OPACITY
            ),
        ] {
            assert!(
                pane_header_block.contains(&line),
                "PaneHeaderMetrics has no `{line}`"
            );
        }

        let tr_block = block(swift, "public enum TaskReviewMetrics", "");
        for line in [
            format!(
                "static let progressBarHeight: CGFloat = {}\n",
                task_review::PROGRESS_BAR_HEIGHT_PX
            ),
            format!(
                "static let pillHeight: CGFloat = {}\n",
                task_review::PILL_HEIGHT_PX
            ),
            format!(
                "static let overflowButtonSize: CGFloat = {}\n",
                task_review::OVERFLOW_BUTTON_SIZE_PX
            ),
            format!(
                "static let keyColumnMinWidth: CGFloat = {}\n",
                task_review::KEY_COLUMN_MIN_WIDTH_PX
            ),
            format!(
                "static let diffLineHeight: CGFloat = {}\n",
                task_review::DIFF_LINE_HEIGHT_PX
            ),
            format!(
                "static let estimatedPinnedHeight: CGFloat = {}\n",
                task_review::ESTIMATED_PINNED_HEIGHT_PX
            ),
        ] {
            assert!(
                tr_block.contains(&line),
                "TaskReviewMetrics has no `{line}`"
            );
        }

        let fit_block = block(pane_state, "public struct TaskReviewFit", "");
        let row_pitch_line = format!(
            "static let rowPitch: CGFloat = {}\n",
            task_review::ROW_PITCH_PX
        );
        assert!(
            fit_block.contains(&row_pitch_line),
            "TaskReviewFit has no `{row_pitch_line}`"
        );
    }

    #[test]
    fn values_match_conversation_rail_tokens_swift() {
        let swift = include_str!("../../../../macos/Sources/Views/Shared/ChromeTokens.swift");
        let conv_block = block(swift, "public enum ConversationMetrics", "");
        for line in [
            format!(
                "static let readingMaxWidth: CGFloat = {}\n",
                conversation::READING_MAX_WIDTH_PX
            ),
            format!(
                "static let proseFontSize: CGFloat = {}\n",
                conversation::PROSE_FONT_SIZE_PX.trim_end_matches("px")
            ),
            format!(
                "static let proseLineHeight: CGFloat = {}\n",
                conversation::PROSE_LINE_HEIGHT_PX.trim_end_matches("px")
            ),
            format!(
                "static let proseOpacity: Double = {}\n",
                conversation::PROSE_OPACITY
            ),
            "static let paragraphGap: CGFloat = Spacing.lg\n".to_string(),
            "static let listItemGap: CGFloat = Spacing.sm\n".to_string(),
            "static let listBeforeGap: CGFloat = Spacing.md + Spacing.hairline\n".to_string(),
            "static let listAfterGap: CGFloat = Spacing.lg + Spacing.hairline\n".to_string(),
            "static let headingBeforeGap: CGFloat = Spacing.xl\n".to_string(),
            "static let headingAfterGap: CGFloat = Spacing.md\n".to_string(),
            format!(
                "static let listMarkerOpacity: Double = {}\n",
                conversation::LIST_MARKER_OPACITY
            ),
            format!(
                "static let userCardFillOpacity: Double = {}\n",
                conversation::USER_CARD_FILL_OPACITY
            ),
            format!(
                "static let userCardFillOpacityLight: Double = {}\n",
                conversation::USER_CARD_FILL_OPACITY_LIGHT
            ),
            format!(
                "static let userCardBorderOpacity: Double = {}\n",
                conversation::USER_CARD_BORDER_OPACITY
            ),
            format!(
                "static let userCardBorderOpacityLight: Double = {}\n",
                conversation::USER_CARD_BORDER_OPACITY_LIGHT
            ),
            format!(
                "static let approvalEdgeWidth: CGFloat = {}\n",
                conversation::APPROVAL_EDGE_WIDTH_PX.trim_end_matches("px")
            ),
            format!(
                "static let approvalFocusedTintOpacity: Double = {}\n",
                conversation::APPROVAL_FOCUSED_TINT_OPACITY
            ),
            format!(
                "static let approvalBorderOpacity: Double = {}\n",
                conversation::APPROVAL_BORDER_OPACITY
            ),
            format!(
                "static let approvalUnfocusedBorderOpacity: Double = {}\n",
                conversation::APPROVAL_UNFOCUSED_BORDER_OPACITY
            ),
            format!(
                "static let questionOptionFontSize: CGFloat = {}\n",
                conversation::QUESTION_OPTION_FONT_SIZE_PX.trim_end_matches("px")
            ),
            format!(
                "static let railMaxHeight: CGFloat = {}\n",
                conversation::RAIL_MAX_HEIGHT_PX
            ),
            format!(
                "static let railRuleWidth: CGFloat = {}\n",
                conversation::RAIL_RULE_WIDTH_PX.trim_end_matches("px")
            ),
            format!(
                "static let railRowMinHeight: CGFloat = {}\n",
                conversation::RAIL_ROW_MIN_HEIGHT_PX
            ),
            format!(
                "static let milestoneMaxLength: Int = {}\n",
                conversation::MILESTONE_MAX_LENGTH
            ),
            format!(
                "static let focusBarWidth: CGFloat = {}\n",
                conversation::FOCUS_BAR_WIDTH_PX.trim_end_matches("px")
            ),
            format!(
                "static let focusWashOpacity: Double = {}\n",
                conversation::FOCUS_WASH_OPACITY
            ),
            format!(
                "static let focusRailWashOpacity: Double = {}\n",
                conversation::FOCUS_RAIL_WASH_OPACITY
            ),
            format!(
                "static let focusBorderOpacity: Double = {}\n",
                conversation::FOCUS_BORDER_OPACITY
            ),
        ] {
            assert!(
                conv_block.contains(&line),
                "ConversationMetrics has no `{line}`"
            );
        }
        assert_eq!(
            conversation::PROSE_LINE_GAP_PX,
            spacing::XS + spacing::PIXEL
        );
        assert_eq!(conversation::PARAGRAPH_GAP_PX, spacing::LG);
        assert_eq!(conversation::LIST_ITEM_GAP_PX, spacing::SM);
        assert_eq!(
            conversation::LIST_BEFORE_GAP_PX,
            spacing::MD + spacing::HAIRLINE
        );
        assert_eq!(
            conversation::LIST_AFTER_GAP_PX,
            spacing::LG + spacing::HAIRLINE
        );
        assert_eq!(conversation::HEADING_BEFORE_GAP_PX, spacing::XL);
        assert_eq!(conversation::HEADING_AFTER_GAP_PX, spacing::MD);
    }

    #[test]
    fn values_match_act_menu_overlay_swift() {
        let swift = include_str!("../../../../macos/Sources/Views/Overlays/ActMenuOverlay.swift");
        for needle in [
            format!(
                "min({}, size.width - 2 * Spacing.md)",
                act_menu::MAX_WIDTH_PX
            ),
            "inset: Spacing.md, gap: Spacing.xs".to_string(),
            "width: Spacing.hairline + Spacing.pixel".to_string(),
            format!(
                "minHeight: decision ? {} : {}",
                act_menu::DECISION_MIN_HEIGHT_PX,
                act_menu::ROW_MIN_HEIGHT_PX
            ),
            "key(row.key).frame(minWidth: TaskReviewMetrics.keyColumnMinWidth".to_string(),
            "key(row.key).frame(minWidth: Spacing.panel".to_string(),
            ".padding(.leading, TaskReviewMetrics.keyColumnMinWidth + Spacing.md)".to_string(),
            "width: Spacing.hairline".to_string(),
            ".padding(.leading, Spacing.xs)".to_string(),
        ] {
            assert!(
                swift.contains(&needle),
                "ActMenuOverlay.swift has no `{needle}`"
            );
        }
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
