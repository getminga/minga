import SwiftUI

/// Places the sidebar column and the content beside it, and narrows the sidebar before the content becomes unreadable.
///
/// The leading subview (sidebar and resize handle, or their toolbar counterparts) takes its ideal width when the container has room. An empty leading subview takes no width.
/// When the container is narrower than that ideal plus `contentMinimum`, the leading subview gives up width down to its own minimum, so the content keeps `contentMinimum`.
/// The layout only changes the presented width. Whether the sidebar is visible stays a BEAM decision, and the user's chosen width is kept for when the window widens again.
///
/// The toolbar row and the body row use the same layout with leading subviews of equal minimum and ideal widths, so the sidebar header stays aligned with the sidebar below it.
struct SidebarSplitLayout: Layout {
    let contentMinimum: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let leadingWidth = leadingWidth(proposal: proposal, leading: subviews[0])
        let leadingSize = subviews[0].sizeThatFits(ProposedViewSize(width: leadingWidth, height: proposal.height))
        let trailingSize = subviews[1].sizeThatFits(ProposedViewSize(width: proposal.width.map { max($0 - leadingWidth, 0) }, height: proposal.height))
        return CGSize(width: leadingWidth + trailingSize.width, height: max(leadingSize.height, trailingSize.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let leadingWidth = leadingWidth(proposal: ProposedViewSize(width: bounds.width, height: bounds.height), leading: subviews[0])
        let trailingWidth = max(bounds.width - leadingWidth, 0)
        // Vertically centered, as the HStack this layout replaces placed them.
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: leadingWidth, height: bounds.height)
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX + leadingWidth, y: bounds.midY),
            anchor: .leading,
            proposal: ProposedViewSize(width: trailingWidth, height: bounds.height)
        )
    }

    private func leadingWidth(proposal: ProposedViewSize, leading: LayoutSubview) -> CGFloat {
        let ideal = leading.sizeThatFits(ProposedViewSize(width: nil, height: proposal.height)).width
        guard let available = proposal.width else { return ideal }
        let minimum = leading.sizeThatFits(ProposedViewSize(width: 0, height: proposal.height)).width
        return SidebarSizing.presentedLeadingWidth(available: available, ideal: ideal, minimum: minimum, contentMinimum: contentMinimum)
    }
}

nonisolated package struct SidebarLayoutContext: Equatable, Sendable {
    package let token: UInt64
    package let epoch: UInt64
    package let verticalDividerCount: Int

    package init(token: UInt64, epoch: UInt64, verticalDividerCount: Int) {
        self.token = token
        self.epoch = epoch
        self.verticalDividerCount = verticalDividerCount
    }
}

nonisolated package struct SidebarCapacitySample: Equatable, Sendable {
    package let context: SidebarLayoutContext
    package let slots: UInt8

    package init(context: SidebarLayoutContext, slots: UInt8) {
        self.context = context
        self.slots = slots
    }
}

nonisolated package struct SidebarLayoutObservation: Sendable {
    let context: SidebarLayoutContext?
    let cellWidth: CGFloat
    let report: @MainActor @Sendable (SidebarCapacitySample) -> Void

    package init(
        context: SidebarLayoutContext?, cellWidth: CGFloat,
        report: @escaping @MainActor @Sendable (SidebarCapacitySample) -> Void
    ) {
        self.context = context
        self.cellWidth = cellWidth
        self.report = report
    }
}

nonisolated private struct SidebarLayoutObservationKey: EnvironmentKey {
    static let defaultValue: SidebarLayoutObservation? = nil
}

extension EnvironmentValues {
    package var sidebarLayoutObservation: SidebarLayoutObservation? {
        get { self[SidebarLayoutObservationKey.self] }
        set { self[SidebarLayoutObservationKey.self] = newValue }
    }
}

/// A pre-sidebar proposal. The dock and the widest split row are reserved before
/// either sidebar gets space. The dock still occupies its own width inside the editor column.
struct SidebarWidthBudget {
    let dockWidth: CGFloat
    private let room: CGFloat

    init(width: CGFloat, dockWidth: CGFloat, verticalDividerCount: Int) {
        self.dockWidth = dockWidth
        let protectedContent = SidebarSizing.contentMinWidth
            + CGFloat(verticalDividerCount) * (SidebarSizing.contentMinWidth + 1)
        room = max(0, width - dockWidth - protectedContent)
    }

    var slots: UInt8 {
        let minimum = SidebarSizing.narrowMinWidth
        if room >= 2 * minimum { return 2 }
        return room >= minimum ? 1 : 0
    }

    /// Reserve both minima first. Temporary fit constraints never write either preference.
    func allocation(left: CGFloat, right: CGFloat, rightFocused: Bool) -> (left: CGFloat, right: CGFloat) {
        let minimum = SidebarSizing.narrowMinWidth
        guard room >= minimum else { return (0, 0) }
        let rightFirst = rightFocused && right > 0
        let first = rightFirst ? right : left
        let second = rightFirst ? left : right
        let reserve = second > 0 && room >= 2 * minimum ? minimum : 0
        let primary = min(first, room - reserve)
        let secondary = room - primary >= minimum ? min(second, room - primary) : 0
        return rightFirst ? (secondary, primary) : (primary, secondary)
    }
}
