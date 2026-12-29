import AppKit
import MingaProtocol
import MingaUI
import SwiftUI

/// There is no committed theme or editor command target before the first frame.
package struct StartupRecoveryView: View {
    private let reason: String
    private let output: StartupOutput?
    private let editing: StartupEditing
    private let retry: ((Bool) -> Void)?
    private let safeModeAvailable: Bool
    private let quit: () -> Void
    @State private var snapshot: StartupOutput.Snapshot = .empty
    @State private var reviewing = false
    @State private var logAvailable = false
    @State private var openingLog = false

    package init(reason: String, output: StartupOutput?, editing: StartupEditing, retry: ((Bool) -> Void)?, safeModeAvailable: Bool, quit: @escaping () -> Void) {
        self.editing = editing
        self.reason = reason
        self.output = output
        self.retry = retry
        self.safeModeAvailable = safeModeAvailable
        self.quit = quit
    }

    package var body: some View {
        GeometryReader { geometry in
            let compact = geometry.size.width < 240
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.md) {
                    header
                    Text(verbatim: reason)
                        .font(Typography.font(.emphasis))
                        .fixedSize(horizontal: false, vertical: true)
                        .anatomyPart("startup.reason", text: reason)
                        .padding(.bottom, Spacing.lg)
                    logHeading
                    StartupText(text: .constant(snapshot.text), editable: false, active: !reviewing, editing: editing, retry: retry, logStart: snapshot.start)
                        .frame(height: min(320, max(110, geometry.size.height * 0.4)))
                        .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
                        .anatomyPart("startup.log")
                    actions
                        .padding(.top, Spacing.md)
                        .anatomyPart("startup.actions")
                }
                .frame(maxWidth: 656)
                .padding(compact ? Spacing.md : Spacing.panel)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            .sheet(isPresented: $reviewing) {
                ReportSheet(reason: reason, report: output?.report ?? StartupReport(), output: output?.snapshot ?? .empty, editing: editing)
                    .frame(width: min(640, max(300, geometry.size.width - Spacing.panel)), height: min(520, max(320, geometry.size.height - Spacing.section)))
            }
        }
        .foregroundStyle(BundledFrappe.roleColor(.text))
        .background(BundledFrappe.roleColor(.surface).ignoresSafeArea())
        .task {
            guard let output else { return }
            snapshot = output.snapshot
            for await _ in output.changes { snapshot = output.snapshot }
        }
        .task {
            guard let output else { return }
            for await _ in output.logChanges {
                logAvailable = await output.fullLog != nil
            }
        }
        .task(id: openingLog) {
            guard openingLog, let output else { return }
            defer { openingLog = false }
            let url = await output.fullLog
            guard !Task.isCancelled else { return }
            if let url {
                NSWorkspace.shared.open(url)
            } else {
                logAvailable = false
            }
        }
    }

    private var header: some View {
        HStack(spacing: Spacing.lg) {
            Text(verbatim: "minga")
                .font(.custom(WordmarkFont.postScriptName, fixedSize: Typography.Step.illustration.rawValue))
                .foregroundStyle(BundledFrappe.roleColor(.minga))
            HStack(spacing: Spacing.sm) {
                StateMark(state: .failed, color: BundledFrappe.roleColor(.failure))
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
                Text(SpineState.failed.word).font(Typography.font(.emphasis, weight: .semibold))
            }
            .foregroundStyle(BundledFrappe.roleColor(.failure))
        }
        .accessibilityAddTraits(.isHeader)
        .anatomyPart("startup.header")
    }

    private var logHeading: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) { logControls(stacked: false) }
            VStack(alignment: .leading, spacing: Spacing.md) { logControls(stacked: true) }
        }
        .buttonStyle(RecoveryButtonStyle(compact: true))
        .anatomyPart("startup.logHeading")
    }

    @ViewBuilder private func logControls(stacked: Bool) -> some View {
        Text("Startup log").font(Typography.font(.emphasis, weight: .semibold)).fixedSize()
        if !stacked { Spacer(minLength: Spacing.md) }
        if logAvailable {
            Button("Open Full Log") { openingLog = true }
                .disabled(openingLog)
        }
        Button("Report Bug") { reviewing = true }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.md) { buttons(stacked: false) }
                // Keep the same breakpoint when Safe Mode or Retry is absent.
                .frame(minWidth: 400)
            VStack(spacing: Spacing.md) { buttons(stacked: true) }
        }
    }

    @ViewBuilder private func buttons(stacked: Bool) -> some View {
        if let retry {
            Button { retry(false) } label: { RecoveryLabel("Retry Startup", key: "↩") }
                .buttonStyle(RecoveryButtonStyle(primary: true, stacked: stacked))
                .keyboardShortcut(reviewing ? nil : .defaultAction)
        }
        if !stacked { Spacer(minLength: Spacing.md) }
        if let retry, safeModeAvailable {
            Button("Restart in Safe Mode") { retry(true) }
                .buttonStyle(RecoveryButtonStyle(stacked: stacked))
        }
        Button(action: quit) { RecoveryLabel("Quit Minga", key: "⌘Q") }
            .buttonStyle(RecoveryButtonStyle(stacked: stacked))
    }
}

private struct ReportSheet: View {
    let report: StartupReport
    let editing: StartupEditing
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String

    init(reason: String, report: StartupReport, output: StartupOutput.Snapshot, editing: StartupEditing) {
        self.editing = editing
        self.report = report
        let info = Bundle.main.infoDictionary
        _draft = State(initialValue: report.draft(
            reason: reason, output: output,
            version: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            build: info?["CFBundleVersion"] as? String ?? "unknown",
            system: ProcessInfo.processInfo.operatingSystemVersionString
        ))
    }

    var body: some View {
        let review = report.review(draft)
        VStack(alignment: .leading, spacing: Spacing.lg) {
            Text("Report Bug").font(Typography.font(.title, weight: .semibold)).accessibilityAddTraits(.isHeader)
            Text("Remove private details. Open GitHub puts this draft in the browser URL.")
                .font(Typography.font(.emphasis))
                .fixedSize(horizontal: false, vertical: true)
            StartupText(text: $draft, editable: true, active: true, editing: editing)
                .clipShape(RoundedRectangle(cornerRadius: Radius.lg))
                .overlay(RoundedRectangle(cornerRadius: Radius.lg).stroke(BundledFrappe.roleColor(.focus)))
                .anatomyPart("startup.reportEditor")
            if review == .credential {
                warning("Remove credentials from the draft before opening GitHub.")
            } else if review == .unverified {
                warning("Too many credentials appeared during startup to check this draft. Open GitHub is unavailable.")
            } else if review == .tooLong {
                warning("The link exceeds 7,000 bytes. Remove older log lines or shorten the description.")
            }
            HStack(spacing: Spacing.md) {
                Spacer()
                Button { dismiss() } label: { RecoveryLabel("Cancel", key: "esc") }
                    .buttonStyle(RecoveryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("Open GitHub") {
                    guard case .ready(let url) = report.review(draft) else { return }
                    NSWorkspace.shared.open(url)
                }
                .buttonStyle(RecoveryButtonStyle(primary: true))
                .disabled(review == .credential || review == .unverified || review == .tooLong)
            }
        }
        .padding(Spacing.panel)
        .foregroundStyle(BundledFrappe.roleColor(.text))
        .background(BundledFrappe.roleColor(.surface).ignoresSafeArea())
    }

    private func warning(_ message: String) -> some View {
        Text(message).font(Typography.font(.body)).foregroundStyle(BundledFrappe.roleColor(.failure))
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RecoveryLabel: View {
    let title: String
    let key: String

    init(_ title: String, key: String) {
        self.title = title
        self.key = key
    }

    var body: some View {
        HStack(spacing: Spacing.md) {
            Text(title)
            Text(key).font(Typography.font(.small, weight: .semibold)).opacity(0.7).accessibilityHidden(true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

private struct RecoveryButtonStyle: ButtonStyle {
    var primary = false
    var stacked = false
    var compact = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Typography.font(.body, weight: .medium))
            .foregroundStyle(BundledFrappe.roleColor(primary ? .surface : .text))
            .fixedSize(horizontal: !stacked, vertical: true)
            .padding(.horizontal, Spacing.lg)
            .frame(maxWidth: stacked ? .infinity : nil, minHeight: compact ? 24 : 28)
            .background(BundledFrappe.roleColor(primary ? .focus : .surfaceRaised), in: RoundedRectangle(cornerRadius: Radius.md))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.5)
    }
}
