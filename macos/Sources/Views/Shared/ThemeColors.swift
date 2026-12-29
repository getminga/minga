/// Observable theme colors driven by the BEAM via the gui_theme protocol message.
///
/// All SwiftUI chrome views reference this shared instance for their colors. Initial values are neutral bootstrap colors used only before the first BEAM gui_theme command arrives. Theme selection belongs to the BEAM.

import Foundation
import SwiftUI
import MingaProtocol

public enum AnchoredOverlaySide: Equatable, Sendable {
    case above
    case below
}

public struct AnchoredOverlayContext: Equatable, Sendable {
    public let side: AnchoredOverlaySide
    public let maxHeight: CGFloat

    public var showsAbove: Bool {
        side == .above
    }

    public var shadowYOffset: CGFloat {
        side == .above ? -5 : 5
    }
}

private struct AnchoredOverlayContextKey: EnvironmentKey {
    static let defaultValue = AnchoredOverlayContext(side: .below, maxHeight: .infinity)
}

public extension EnvironmentValues {
    var anchoredOverlayContext: AnchoredOverlayContext {
        get { self[AnchoredOverlayContextKey.self] }
        set { self[AnchoredOverlayContextKey.self] = newValue }
    }
}

/// Bundled Frappé roles for native windows before gui_theme exists. Independent
/// of the editor's mutable ThemeColors. See docs/design/themes.md.
public enum BundledFrappe {
    /// The canonical RGB triplet for each generated role.
    public static func rgb(_ role: ColorRole) -> UInt32 {
        switch role {
        case .you, .focus: 0x8CAAEE
        case .minga: 0xCA9EE6
        case .mingaShade: 0x574F6E
        case .needsYou: 0xEF9F76
        case .failure: 0xF8ADB0
        case .done: 0xA6D189
        case .warning: 0xE5C890
        case .waiting, .border: 0x838BA7
        case .info: 0x81C8BE
        case .group: 0xBABBF1
        case .text: 0xC6D0F5
        case .textMuted: 0x949CBB
        case .surface: 0x303446
        case .surfaceRaised: 0x414559
        case .surfaceBar: 0x292C3C
        case .youShade: 0x454F6D
        case .mingaKept: 0xA484BE
        }
    }

    /// Resolves a role without reading or applying an editor theme.
    public static func roleColor(_ role: ColorRole) -> Color { color(rgb(role)) }
}

/// Thread-safe observable theme colors for SwiftUI chrome.
@Observable
public final class ThemeColors {
    public init() {}
    // ── Editor ──
    public var editorBg: Color = color(0x000000)
    public var editorFg: Color = color(0xFFFFFF)

    // ── File tree ──
    public var treeBg: Color = color(0x000000)
    public var treeFg: Color = color(0xFFFFFF)
    public var treeSelectionBg: Color = color(0x333333)
    public var treeDirFg: Color = color(0xFFFFFF)
    public var treeActiveFg: Color = color(0xFFFFFF)
    public var treeHeaderBg: Color = color(0x000000)
    public var treeHeaderFg: Color = color(0xFFFFFF)
    public var treeSeparatorFg: Color = color(0x666666)
    public var treeGitModified: Color = color(0xFFAA00)
    public var treeGitStaged: Color = color(0x00AA00)
    public var treeGitUntracked: Color = color(0x00AA00)
    public var treeSelectionFg: Color = color(0xFFFFFF)
    public var treeGuideFg: Color = color(0x666666)

    // ── Tab bar ──
    public var tabBg: Color = color(0x000000)
    public var tabActiveBg: Color = color(0x333333)
    public var tabActiveFg: Color = color(0xFFFFFF)
    public var tabInactiveFg: Color = color(0x999999)
    public var tabModifiedFg: Color = color(0xFFAA00)
    public var tabSeparatorFg: Color = color(0x666666)
    public var tabCloseHoverFg: Color = color(0xFF0000)
    public var tabAttentionFg: Color = color(0xFFAA00)

    // ── Popup (which-key, completion) ──
    public var popupBg: Color = color(0x000000)
    public var popupFg: Color = color(0xFFFFFF)
    public var popupBorder: Color = color(0x666666)
    public var popupSelBg: Color = color(0x333333)
    public var popupSelFg: Color = color(0xFFFFFF)
    public var popupKeyFg: Color = color(0xFFFFFF)
    public var popupGroupFg: Color = color(0xFFFFFF)
    public var popupDescFg: Color = color(0xFFFFFF)

    // ── Modeline / status bar ──
    public var modelineBarBg: Color = color(0x000000)
    public var modelineBarFg: Color = color(0xFFFFFF)
    public var modelineInfoBg: Color = color(0x333333)
    public var modelineInfoFg: Color = color(0xFFFFFF)
    public var modeNormalBg: Color = color(0xFFFFFF)
    public var modeNormalFg: Color = color(0x000000)
    public var modeInsertBg: Color = color(0xFFFFFF)
    public var modeInsertFg: Color = color(0x000000)
    public var modeVisualBg: Color = color(0xFFFFFF)
    public var modeVisualFg: Color = color(0x000000)
    public var statusbarAccentFg: Color = color(0xFFFFFF)

    // ── Gutter ──
    public var gutterFg: Color = color(0x999999)
    public var gutterCurrentFg: Color = color(0xFFFFFF)
    public var gutterErrorFg: Color = color(0xFF0000)
    public var gutterWarningFg: Color = color(0xFFAA00)
    public var gutterInfoFg: Color = color(0x00AAFF)
    public var gutterHintFg: Color = color(0x999999)
    public var gutterFoldFg: Color = color(0x999999)
    public var gitAddedFg: Color = color(0x00AA00)
    public var gitModifiedFg: Color = color(0x00AAFF)
    public var gitDeletedFg: Color = color(0xFF0000)

    // ── Document highlights + Selection ──
    public var highlightReadBg: Color = color(0x333333)
    public var highlightWriteBg: Color = color(0x333333)
    public var selectionBg: Color = color(0x333333)

    // Raw SIMD3 values for Metal renderer (highlight + selection).
    public var highlightReadBgSIMD: SIMD3<Float> = SIMD3<Float>(
        Float((0x333333 >> 16) & 0xFF) / 255.0,
        Float((0x333333 >> 8) & 0xFF) / 255.0,
        Float(0x333333 & 0xFF) / 255.0
    )
    public var highlightWriteBgSIMD: SIMD3<Float> = SIMD3<Float>(
        Float((0x333333 >> 16) & 0xFF) / 255.0,
        Float((0x333333 >> 8) & 0xFF) / 255.0,
        Float(0x333333 & 0xFF) / 255.0
    )
    public var selectionBgSIMD: SIMD3<Float> = SIMD3<Float>(
        Float((0x333333 >> 16) & 0xFF) / 255.0,
        Float((0x333333 >> 8) & 0xFF) / 255.0,
        Float(0x333333 & 0xFF) / 255.0
    )

    // Raw 24-bit RGB values for Metal renderer.
    // Updated alongside the Color properties when gui_theme slots arrive.
    public var editorFgRGB: UInt32 = 0xFFFFFF
    public var gutterFgRGB: UInt32 = 0x999999
    public var gutterCurrentFgRGB: UInt32 = 0xFFFFFF
    public var gutterErrorFgRGB: UInt32 = 0xFF0000
    public var gutterWarningFgRGB: UInt32 = 0xFFAA00
    public var gutterInfoFgRGB: UInt32 = 0x00AAFF
    public var gutterHintFgRGB: UInt32 = 0x999999
    public var gutterFoldFgRGB: UInt32 = 0x999999
    public var gitAddedFgRGB: UInt32 = 0x00AA00
    public var gitModifiedFgRGB: UInt32 = 0x00AAFF
    public var gitDeletedFgRGB: UInt32 = 0xFF0000

    // ── Agent status (shared across tab badges, chat header) ──
    public var agentStatusIdle: Color = color(0x999999)
    public var agentStatusWorking: Color = color(0x00AA00)
    public var agentStatusIterating: Color = color(0x00AA00)
    public var agentStatusNeedsYou: Color = color(0xFFAA00)
    public var agentStatusDone: Color = color(0xFFFFFF)
    public var agentStatusErrored: Color = color(0xFF0000)

    // ── Agent chat theme ──
    public var agentPanelBg: Color = color(0x000000)
    public var agentHeaderBg: Color = color(0x000000)
    public var agentHeaderFg: Color = color(0xFFFFFF)
    public var agentUserBorder: Color = color(0xFFFFFF)
    public var agentUserLabel: Color = color(0xFFFFFF)
    public var agentAssistantBorder: Color = color(0x00AA00)
    public var agentAssistantLabel: Color = color(0x00AA00)
    public var agentInputBorder: Color = color(0xFFFFFF)
    public var agentInputBg: Color = color(0x000000)
    public var agentInputPlaceholder: Color = color(0x999999)
    public var agentTextFg: Color = color(0xFFFFFF)
    public var agentToolBorder: Color = color(0xFFAA00)
    public var agentToolHeader: Color = color(0xFFAA00)
    public var agentCodeBg: Color = color(0x000000)
    public var agentCodeBorder: Color = color(0x666666)

    // ── Accent ──
    public var accent: Color = color(0xFFFFFF)

    // ── Design token colour roles (docs/design_tokens.toml) ──
    /// Colours for the design token roles, keyed by role. Filled from the role slots of gui_theme.
    public private(set) var roleColors: [ColorRole: Color] = [:]
    private var roleRGB: [ColorRole: UInt32] = [:]

    /// The theme's colour for a design token role. Until a role slot arrives, use its corresponding chrome colour.
    public func roleColor(_ role: ColorRole) -> Color {
        if let color = roleColors[role] { return color }
        switch role {
        case .surface: return editorBg
        case .surfaceRaised: return popupBg
        case .surfaceBar: return modelineBarBg
        case .border: return popupBorder
        case .focus, .you: return accent
        case .textMuted: return gutterFg
        default: return editorFg
        }
    }

    public func roleColorRGB(_ role: ColorRole) -> UInt32 {
        roleRGB[role] ?? editorFgRGB
    }

    /// The role's colour once the theme has sent it, or nil; for fills, where a text fallback would be wrong.
    public func sentRoleColorRGB(_ role: ColorRole) -> UInt32? {
        roleRGB[role]
    }

    /// Whether the theme's committed `surface` role is light, using the same luminance formula as `WhichKeyOverlay`.
    public var isLightSurface: Bool {
        let rgb = sentRoleColorRGB(.surface) ?? 0
        let r = Int((rgb >> 16) & 0xFF)
        let g = Int((rgb >> 8) & 0xFF)
        let b = Int(rgb & 0xFF)
        return (r * 299 + g * 587 + b * 114) > 128_000
    }

    /// WCAG 2.1 relative luminance of a 24-bit sRGB color (`0.0` black to `1.0` white).
    public nonisolated static func relativeLuminance(rgb: UInt32) -> Double {
        func linear(_ byte: UInt32) -> Double {
            let channel = Double(byte & 0xFF) / 255.0
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb >> 16) + 0.7152 * linear(rgb >> 8) + 0.0722 * linear(rgb)
    }

    /// WCAG 2.1 contrast ratio between two 24-bit sRGB colors (`1.0` to `21.0`).
    public nonisolated static func contrastRatio(_ first: UInt32, _ second: UInt32) -> Double {
        let l1 = relativeLuminance(rgb: first)
        let l2 = relativeLuminance(rgb: second)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    /// Selects a WCAG AA (`>= 4.5:1`) foreground ink for a solid fill such as a cursor-covered inline capsule.
    ///
    /// On light fills (relative luminance > 0.179, e.g. AstroDark and Catppuccin Frappé `.focus`), prefers `surfaceRGB` when it clears 4.5:1 and falls back to black otherwise. On dark fills (e.g. Catppuccin Latte `.focus`), uses crisp white (`0xFFFFFF`).
    public nonisolated static func contrastingInkRGB(on fillRGB: UInt32, surfaceRGB: UInt32) -> UInt32 {
        let whiteRGB: UInt32 = 0xFFFFFF
        let blackRGB: UInt32 = 0x000000
        let surfaceContrast = contrastRatio(surfaceRGB, fillRGB)
        let whiteContrast = contrastRatio(whiteRGB, fillRGB)
        if relativeLuminance(rgb: fillRGB) > 0.179 {
            if surfaceContrast >= 4.5 { return surfaceRGB }
            return contrastRatio(blackRGB, fillRGB) >= whiteContrast ? blackRGB : whiteRGB
        }
        return whiteContrast >= surfaceContrast ? whiteRGB : surfaceRGB
    }

    /// Scrim tint behind modal overlays, lighter on light surfaces.
    public var overlayScrim: Color { Color.black.opacity(isLightSurface ? 0.14 : 0.34) }

    /// Elevation shadow colour beneath modal overlays, lighter on light surfaces.
    public var overlayShadow: Color { Color.black.opacity(isLightSurface ? 0.20 : 0.48) }

    /// The theme's colour for a state, through the state's colour role.
    public func stateColor(_ state: SpineState) -> Color {
        roleColor(state.role)
    }

    public private(set) var hasAppliedTheme = false

    // ── Shared chrome text tiers ──
    public var chromeSecondaryFg: Color { editorFg.opacity(0.78) }
    public var chromeMutedFg: Color { editorFg.opacity(0.62) }
    public var chromeDisabledFg: Color { editorFg.opacity(0.42) }
    public var popupSecondaryFg: Color { popupFg.opacity(0.78) }
    public var popupMutedFg: Color { popupFg.opacity(0.62) }
    public var popupDisabledFg: Color { popupFg.opacity(0.42) }
    public var modelineSecondaryFg: Color { modelineBarFg.opacity(0.78) }
    public var modelineMutedFg: Color { modelineBarFg.opacity(0.62) }
    public var modelineDisabledFg: Color { modelineBarFg.opacity(0.42) }
    public var treeSecondaryFg: Color { treeFg.opacity(0.78) }
    public var treeMutedFg: Color { treeFg.opacity(0.62) }
    public var treeDisabledFg: Color { treeFg.opacity(0.42) }
    // Inactive tab icons use secondary ink. Labels use full ink; the fill and top accent bar mark the active tab.
    public var tabSecondaryFg: Color { tabActiveFg.opacity(0.78) }
    public var agentSecondaryFg: Color { agentTextFg.opacity(0.78) }
    public var agentMutedFg: Color { agentTextFg.opacity(0.62) }
    public var agentDisabledFg: Color { agentTextFg.opacity(0.42) }

    /// Converts a wire-encoded 8-bit RGB triple into a SwiftUI `Color`.
    public static func wireColor(r: UInt8, g: UInt8, b: UInt8) -> Color {
        Color(
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0
        )
    }

    /// Apply a batch of color slot updates from the gui_theme protocol message.
    public func applySlots(_ slots: [(UInt8, UInt8, UInt8, UInt8)]) {
        hasAppliedTheme = true

        for (slotId, r, g, b) in slots {
            let c = Color(
                red: Double(r) / 255.0,
                green: Double(g) / 255.0,
                blue: Double(b) / 255.0
            )
            let rgb = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            applySlot(slotId, color: c, rgb: rgb)
        }
    }

    private func rgbToSIMD3(_ rgb: UInt32) -> SIMD3<Float> {
        SIMD3<Float>(
            Float((rgb >> 16) & 0xFF) / 255.0,
            Float((rgb >> 8) & 0xFF) / 255.0,
            Float(rgb & 0xFF) / 255.0
        )
    }

    private func applySlot(_ slot: UInt8, color c: Color, rgb: UInt32) {
        if let role = ColorRole(rawValue: slot) {
            roleColors[role] = c
            roleRGB[role] = rgb
            return
        }

        switch slot {
        case GUI_COLOR_EDITOR_BG: editorBg = c
        case GUI_COLOR_EDITOR_FG: editorFg = c; editorFgRGB = rgb
        case GUI_COLOR_TREE_BG: treeBg = c
        case GUI_COLOR_TREE_FG: treeFg = c
        case GUI_COLOR_TREE_SELECTION_BG: treeSelectionBg = c
        case GUI_COLOR_TREE_DIR_FG: treeDirFg = c
        case GUI_COLOR_TREE_ACTIVE_FG: treeActiveFg = c
        case GUI_COLOR_TREE_HEADER_BG: treeHeaderBg = c
        case GUI_COLOR_TREE_HEADER_FG: treeHeaderFg = c
        case GUI_COLOR_TREE_SEPARATOR_FG: treeSeparatorFg = c
        case GUI_COLOR_TREE_GIT_MODIFIED: treeGitModified = c
        case GUI_COLOR_TREE_GIT_STAGED: treeGitStaged = c
        case GUI_COLOR_TREE_GIT_UNTRACKED: treeGitUntracked = c
        case GUI_COLOR_TREE_SELECTION_FG: treeSelectionFg = c
        case GUI_COLOR_TREE_GUIDE_FG: treeGuideFg = c
        case GUI_COLOR_TAB_BG: tabBg = c
        case GUI_COLOR_TAB_ACTIVE_BG: tabActiveBg = c
        case GUI_COLOR_TAB_ACTIVE_FG: tabActiveFg = c
        case GUI_COLOR_TAB_INACTIVE_FG: tabInactiveFg = c
        case GUI_COLOR_TAB_MODIFIED_FG: tabModifiedFg = c
        case GUI_COLOR_TAB_SEPARATOR_FG: tabSeparatorFg = c
        case GUI_COLOR_TAB_CLOSE_HOVER_FG: tabCloseHoverFg = c
        case GUI_COLOR_TAB_ATTENTION_FG: tabAttentionFg = c
        case GUI_COLOR_POPUP_BG: popupBg = c
        case GUI_COLOR_POPUP_FG: popupFg = c
        case GUI_COLOR_POPUP_BORDER: popupBorder = c
        case GUI_COLOR_POPUP_SEL_BG: popupSelBg = c
        case GUI_COLOR_POPUP_SEL_FG: popupSelFg = c
        case GUI_COLOR_POPUP_KEY_FG: popupKeyFg = c
        case GUI_COLOR_POPUP_GROUP_FG: popupGroupFg = c
        case GUI_COLOR_POPUP_DESC_FG: popupDescFg = c
        case GUI_COLOR_MODELINE_BAR_BG: modelineBarBg = c
        case GUI_COLOR_MODELINE_BAR_FG: modelineBarFg = c
        case GUI_COLOR_MODELINE_INFO_BG: modelineInfoBg = c
        case GUI_COLOR_MODELINE_INFO_FG: modelineInfoFg = c
        case GUI_COLOR_MODE_NORMAL_BG: modeNormalBg = c
        case GUI_COLOR_MODE_NORMAL_FG: modeNormalFg = c
        case GUI_COLOR_MODE_INSERT_BG: modeInsertBg = c
        case GUI_COLOR_MODE_INSERT_FG: modeInsertFg = c
        case GUI_COLOR_MODE_VISUAL_BG: modeVisualBg = c
        case GUI_COLOR_MODE_VISUAL_FG: modeVisualFg = c
        case GUI_COLOR_STATUSBAR_ACCENT_FG: statusbarAccentFg = c
        case GUI_COLOR_ACCENT: accent = c
        case GUI_COLOR_GUTTER_FG: gutterFg = c; gutterFgRGB = rgb
        case GUI_COLOR_GUTTER_CURRENT_FG: gutterCurrentFg = c; gutterCurrentFgRGB = rgb
        case GUI_COLOR_GUTTER_ERROR_FG: gutterErrorFg = c; gutterErrorFgRGB = rgb
        case GUI_COLOR_GUTTER_WARNING_FG: gutterWarningFg = c; gutterWarningFgRGB = rgb
        case GUI_COLOR_GUTTER_INFO_FG: gutterInfoFg = c; gutterInfoFgRGB = rgb
        case GUI_COLOR_GUTTER_HINT_FG: gutterHintFg = c; gutterHintFgRGB = rgb
        case GUI_COLOR_GUTTER_FOLD_FG: gutterFoldFg = c; gutterFoldFgRGB = rgb
        case GUI_COLOR_GIT_ADDED_FG: gitAddedFg = c; gitAddedFgRGB = rgb
        case GUI_COLOR_GIT_MODIFIED_FG: gitModifiedFg = c; gitModifiedFgRGB = rgb
        case GUI_COLOR_GIT_DELETED_FG: gitDeletedFg = c; gitDeletedFgRGB = rgb
        case GUI_COLOR_HIGHLIGHT_READ_BG:
            highlightReadBg = c
            highlightReadBgSIMD = rgbToSIMD3(rgb)
        case GUI_COLOR_HIGHLIGHT_WRITE_BG:
            highlightWriteBg = c
            highlightWriteBgSIMD = rgbToSIMD3(rgb)
        case GUI_COLOR_SELECTION_BG:
            selectionBg = c
            selectionBgSIMD = rgbToSIMD3(rgb)
        case GUI_COLOR_AGENT_STATUS_IDLE: agentStatusIdle = c
        case GUI_COLOR_AGENT_STATUS_WORKING: agentStatusWorking = c
        case GUI_COLOR_AGENT_STATUS_ITERATING: agentStatusIterating = c
        case GUI_COLOR_AGENT_STATUS_NEEDS_YOU: agentStatusNeedsYou = c
        case GUI_COLOR_AGENT_STATUS_DONE: agentStatusDone = c
        case GUI_COLOR_AGENT_STATUS_ERRORED: agentStatusErrored = c
        case GUI_COLOR_AGENT_PANEL_BG: agentPanelBg = c
        case GUI_COLOR_AGENT_HEADER_BG: agentHeaderBg = c
        case GUI_COLOR_AGENT_HEADER_FG: agentHeaderFg = c
        case GUI_COLOR_AGENT_USER_BORDER: agentUserBorder = c
        case GUI_COLOR_AGENT_USER_LABEL: agentUserLabel = c
        case GUI_COLOR_AGENT_ASSISTANT_BORDER: agentAssistantBorder = c
        case GUI_COLOR_AGENT_ASSISTANT_LABEL: agentAssistantLabel = c
        case GUI_COLOR_AGENT_INPUT_BORDER: agentInputBorder = c
        case GUI_COLOR_AGENT_INPUT_BG: agentInputBg = c
        case GUI_COLOR_AGENT_INPUT_PLACEHOLDER: agentInputPlaceholder = c
        case GUI_COLOR_AGENT_TEXT_FG: agentTextFg = c
        case GUI_COLOR_AGENT_TOOL_BORDER: agentToolBorder = c
        case GUI_COLOR_AGENT_TOOL_HEADER: agentToolHeader = c
        case GUI_COLOR_AGENT_CODE_BG: agentCodeBg = c
        case GUI_COLOR_AGENT_CODE_BORDER: agentCodeBorder = c
        default: break
        }
    }

}

private struct MotionPausedKey: EnvironmentKey {
    static let defaultValue = false
}

extension ThemeColors {
    /// Converts a 24-bit RGB integer sent over the protocol into a SwiftUI `Color`.
    public func rgbColor(_ rgb: UInt32) -> Color {
        color(rgb)
    }

    /// Reference 5-dot swatch palette (`surface`, `minga`, `focus`, `done`, `needs_you`) for bundled onboarding themes.
    /// Values match `docs/design/themes.md`.
    public static func onboardingSwatches(for themeID: String) -> [Color] {
        switch themeID {
        case "catppuccin_frappe":
            return [color(0x303446), color(0xCA9EE6), color(0x8CAAEE), color(0xA6D189), color(0xEF9F76)]
        case "catppuccin_latte":
            return [color(0xEFF1F5), color(0x8839EF), color(0x1650C0), color(0x388E25), color(0xD35400)]
        case "astrodark":
            return [color(0x1A1D23), color(0xDD97F1), color(0x50A4E9), color(0x75AD47), color(0xF5983A)]
        default:
            return []
        }
    }
}

public extension EnvironmentValues {
    /// True when the host needs frames that do not move. The storyboard and preview captures compare frames until three are identical, and a mark that turns never settles. A view pauses continuous motion when this or Reduce Motion is on.
    var motionPaused: Bool {
        get { self[MotionPausedKey.self] }
        set { self[MotionPausedKey.self] = newValue }
    }
}

private struct ThemeColorsEnvironmentKey: @MainActor EnvironmentKey {
    static let defaultValue = ThemeColors()
}

extension EnvironmentValues {
    public var themeColors: ThemeColors {
        get { self[ThemeColorsEnvironmentKey.self] }
        set { self[ThemeColorsEnvironmentKey.self] = newValue }
    }
}

/// File-private helper to create a Color from a 24-bit RGB integer.
/// Used by ThemeColors property defaults and applySlot.
private func color(_ rgb: UInt32) -> Color {
    Color(
        red: Double((rgb >> 16) & 0xFF) / 255.0,
        green: Double((rgb >> 8) & 0xFF) / 255.0,
        blue: Double(rgb & 0xFF) / 255.0
    )
}
