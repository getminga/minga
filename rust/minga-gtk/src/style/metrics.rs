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
    /// `ListDrawerMetrics.pillSide`: 11 px horizontal inner padding inside a pill.
    pub const PILL_SIDE_PX: u32 = spacing::LG - spacing::PIXEL;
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
}
