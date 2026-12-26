/// The macOS title bar: traffic lights, the wordmark and the centred focused-file title, nothing else (#4806).

@testable import MingaUI
import AppKit
import Foundation
import MingaProtocol
import SwiftUI
import Testing
import ViewInspector

@Suite("Title bar")
@MainActor
struct TitleBarTests {
    @Test("the title bar shows only the wordmark and focused file with the sidebar open")
    func titleBarShowsOnlyWordmarkAndFile() throws {
        let gui = GUIState()
        PreviewFixtures.populateFileTree(gui.fileTreeState)
        gui.fileTreeState.visible = true
        gui.sidebarHostState.update(activeId: "file_tree", sidebars: [
            Wire.SidebarMetadata(
                id: "file_tree", displayName: "File Tree", semanticKind: "file_tree", icon: "folder",
                order: 10, visible: true, focused: true, preferredWidth: 30, badgeCount: nil
            )
        ])
        gui.statusBarState.gitBranch = "main"
        _ = gui.presentFocusedFile(GUIFileIdentity(basename: "retry.ex", directory: "lib/minga_agent", isFocused: true))

        let root = contentView(gui, chrome: .preview)
        let titleBar = try root.inspect().find(TitleBarContent.self)
        let strings = Set(titleBar.findAll(ViewType.Text.self).compactMap { try? $0.string() })

        #expect(strings == ["minga", "retry.ex", "lib/minga_agent"])
        // The file tree keeps its own header, now at the top of the sidebar column instead of in the title bar.
        _ = try root.inspect().find(FileTreeHeaderView.self)
        #expect((try? titleBar.find(FileTreeHeaderView.self)) == nil)
    }

    @Test("the mounted wordmark and title align with the traffic lights, or the centre of the full-screen bar")
    func mountedTitleBarGeometry() throws {
        let gui = GUIState()
        let file = "integration_decoder.exs"
        let parent = "components/supervision/services/message_processing/protocols/runtime/ledger"
        gui.presentFocusedFile(GUIFileIdentity(basename: file, directory: parent, isFocused: true))
        let basenameWidth = (file as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: Typography.Step.body.rawValue, weight: .semibold)
        ]).width
        let directoryFont = NSFont.systemFont(ofSize: Typography.Step.body.rawValue)
        let pathWidth = (parent as NSString).size(withAttributes: [.font: directoryFont]).width
        let suffixWidth = ("…ledger" as NSString).size(withAttributes: [.font: directoryFont]).width

        let cases: [(Bool, CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (false, 32, 82, 18, 37),
            (false, 40, 82, 18, 40),
            (true, 40, 12, 15, 30)
        ]
        for (isFullScreen, nativeHeight, wordmarkX, centerY, barHeight) in cases {
            let native = NativeTitleBarGeometry(
                nativeHeight: nativeHeight, trafficLightFrame: CGRect(x: 9, y: 11, width: 61, height: 14)
            )
            let recorder = AnatomyPartRecorder()
            let chrome = WindowChrome(isFullScreen: isFullScreen, nativeTitleBar: native, title: "Minga",
                                      backgroundIsDark: true)
            let bounds = NSRect(x: 0, y: 0, width: 480, height: 300)
            let host = NSHostingView(rootView: contentView(gui, chrome: chrome).environment(\.anatomyPartRecorder, recorder))
            host.frame = bounds
            host.layoutSubtreeIfNeeded()

            let wordmark = try #require(recorder.frames.first { $0.name == "titleBar.wordmark" })
            let basename = try #require(recorder.frames.first { $0.name == "titleBar.basename" })
            let directory = try #require(recorder.frames.first { $0.name == "titleBar.directory" })
            #expect(directory.text == parent)
            #expect(abs(basename.frame.width - basenameWidth) < 1)
            #expect(directory.frame.width >= suffixWidth)
            #expect(directory.frame.width < pathWidth)
            let editor = try #require(recorder.frames.first { $0.name == "test.editor" })
            #expect(abs(wordmark.frame.minX - wordmarkX) < 0.5)
            #expect(abs(basename.frame.union(directory.frame).midX - bounds.midX) < 0.5)
            #expect(abs(wordmark.frame.midY - centerY) < 0.5)
            #expect(abs(basename.frame.midY - centerY) < 0.5)
            #expect(abs(directory.frame.midY - centerY) < 0.5)
            #expect(editor.frame.minY == barHeight)
        }
    }

    @Test("the title bar does not widen the editor beyond a narrow window")
    func narrowTitleBarKeepsEditorWidth() throws {
        let gui = GUIState()
        gui.presentFocusedFile(GUIFileIdentity(
            basename: "project_search_retry_timeout_policy.ex",
            directory: "lib/ledger/distinct_directory_with_a_very_long_identity",
            isFocused: true
        ))

        let widths: [CGFloat] = [200, 240]
        for width in widths {
            let recorder = AnatomyPartRecorder()
            let host = NSHostingView(rootView: contentView(gui, chrome: .preview).environment(\.anatomyPartRecorder, recorder))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 480)
            host.layoutSubtreeIfNeeded()

            let editor = try #require(recorder.frames.first { $0.name == "test.editor" })
            #expect(abs(editor.frame.minX) < 0.5)
            #expect(abs(editor.frame.width - width) < 0.5)
        }
    }

    @Test("a file at the project root is centered without a directory")
    func mountedRootFileTitle() throws {
        let gui = GUIState()
        gui.presentFocusedFile(GUIFileIdentity(basename: "mix.exs", directory: "", isFocused: true))
        let recorder = AnatomyPartRecorder()
        let host = NSHostingView(rootView: contentView(gui, chrome: .preview).environment(\.anatomyPartRecorder, recorder))
        host.frame = NSRect(x: 0, y: 0, width: 480, height: 300)
        host.layoutSubtreeIfNeeded()

        let basename = try #require(recorder.frames.first { $0.name == "titleBar.basename" })
        #expect(abs(basename.frame.midX - host.bounds.midX) < 0.5)
        #expect(!recorder.frames.contains { $0.name == "titleBar.directory" })
    }

    @Test("anatomy recording keeps mounted subtrees separate")
    func anatomyRecordingIsScoped() {
        let left = AnatomyPartRecorder()
        let right = AnatomyPartRecorder()
        let host = NSHostingView(rootView: HStack {
            Text("Left").anatomyPart("test.left", text: "Left").environment(\.anatomyPartRecorder, left)
            Text("Right").anatomyPart("test.right", text: "Right").environment(\.anatomyPartRecorder, right)
            Text("Unrecorded").anatomyPart("test.unrecorded", text: "Unrecorded")
        })
        host.frame = CGRect(x: 0, y: 0, width: 480, height: 100)
        host.layoutSubtreeIfNeeded()

        #expect(left.frames.map(\.name) == ["test.left"])
        #expect(right.frames.map(\.name) == ["test.right"])
    }

    @Test("the focused title passes hits through to the AppKit window drag region")
    func titleHitsWindowDragRegion() throws {
        let gui = GUIState()
        gui.presentFocusedFile(GUIFileIdentity(basename: "retry.ex", directory: "lib/minga_agent", isFocused: true))
        let bounds = NSRect(x: 0, y: 0, width: 480, height: 300)
        let window = NSWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: contentView(gui, chrome: .preview))
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        for y in [15.0, 34.0] {
            let hit = try #require(host.hitTest(NSPoint(x: bounds.midX, y: bounds.maxY - y)))
            #expect(hit !== host)
            #expect(hit.mouseDownCanMoveWindow)
        }
    }

    @Test("the wordmark uses Instrument Serif italic, and the system serif italic when it did not load")
    func wordmarkFontFallsBackToSystemSerif() {
        #expect(WordmarkFont.font(available: true) == Font.custom("InstrumentSerif-Italic", fixedSize: 15))
        #expect(WordmarkFont.font(available: false) == Font.system(size: 15, design: .serif).italic())
    }

    @Test("the production app bundles the wordmark font and its license, and CoreText can register the face")
    func bundledWordmarkFontRegisters() throws {
        let app = try #require(ProcessInfo.processInfo.environment["MINGA_TEST_PRODUCTION_APP_PATH"])
        let bundle = try #require(Bundle(url: URL(fileURLWithPath: app)))
        _ = try #require(bundle.url(forResource: "InstrumentSerif-Italic", withExtension: "ttf", subdirectory: "Fonts"))
        _ = try #require(bundle.url(forResource: "InstrumentSerif-OFL", withExtension: "txt", subdirectory: "Fonts"))
        #expect(WordmarkFont.registerBundledFont(in: bundle) == nil)
        #expect(WordmarkFont.isAvailable)
    }

    @Test("onboarding hides the focused file title and restores it on exit")
    func onboardingTitlePresentation() throws {
        let gui = GUIState()
        let file = GUIFileIdentity(basename: "retry.ex", directory: "lib/minga_agent", isFocused: true)
        _ = gui.presentFocusedFile(file)

        let before = ContentView<EmptyView>.titlePresentation(
            focusedFile: file,
            onboardingVisible: false,
            chromeTitle: "retry.ex — minga_agent"
        )
        #expect(before.focusedFile == file)
        #expect(before.navigationTitle == file.accessibilityName)

        let during = ContentView<EmptyView>.titlePresentation(
            focusedFile: file,
            onboardingVisible: true,
            chromeTitle: "minga · Setup"
        )
        #expect(during.focusedFile == nil)
        #expect(during.navigationTitle == "minga · Setup")

        gui.onboardingState.update(snapshot: PreviewFixtures.onboardingSnapshot(stepIndex: 0))
        let setupChrome = WindowChrome(isFullScreen: false, title: "minga · Setup", backgroundIsDark: true)
        let setupRoot = contentView(gui, chrome: setupChrome)
        let setupTitleBar = try setupRoot.inspect().find(TitleBarContent.self)
        let setupStrings = Set(setupTitleBar.findAll(ViewType.Text.self).compactMap { try? $0.string() })
        #expect(setupStrings == ["minga", "minga · Setup"])

        gui.onboardingState.hide()
        let after = ContentView<EmptyView>.titlePresentation(
            focusedFile: file,
            onboardingVisible: false,
            chromeTitle: "retry.ex — minga_agent"
        )
        #expect(after.focusedFile == file)
        #expect(after.navigationTitle == file.accessibilityName)

        let restoredChrome = WindowChrome(isFullScreen: false, title: "retry.ex — minga_agent", backgroundIsDark: true)
        let restoredRoot = contentView(gui, chrome: restoredChrome)
        let restoredTitleBar = try restoredRoot.inspect().find(TitleBarContent.self)
        let restoredStrings = Set(restoredTitleBar.findAll(ViewType.Text.self).compactMap { try? $0.string() })
        #expect(restoredStrings == ["minga", "retry.ex", "lib/minga_agent"])
    }

    private func contentView(_ gui: GUIState, chrome: WindowChrome) -> some View {
        ContentView(gui: gui, encoder: { nil }, editorGeometry: { .preview }, chrome: chrome,
                    onAgentChatVisibleChange: { _ in }) {
            Color.clear.anatomyPart("test.editor")
        }
    }
}
