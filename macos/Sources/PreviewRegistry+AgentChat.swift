import MingaUI
import SwiftUI
import MingaProtocol

@MainActor
extension PreviewRegistry {

    // MARK: - AgentChatView

    static func agentChatPreview() -> some View {
        agentChatView(width: 760, height: 600)
    }

    static func agentChatView(width: CGFloat, height: CGFloat) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Make the notification card use the configured theme",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 52,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: PreviewFixtures.agentChatMessages())

        return productionAgentChatView(state: state, width: width, height: height)
    }

    // MARK: - AgentChatStreaming

    static func agentChatStreamingPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .thinking,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: [
                .user(id: 1, text: "Refactor the buffer module to separate read and write concerns into distinct GenServer processes."),
                .thinking(id: 2, text: "The buffer module currently mixes read-only queries (content, line count, syntax tree) with mutation operations (insert, delete, undo/redo). Splitting these would let readers proceed without blocking on writes, improving latency for completions and diagnostics that only need a snapshot.", collapsed: false),
                .toolCall(id: 3, name: "read", summary: "lib/minga/buffer/process.ex", status: 0, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "", previewKind: 0, previewLines: []),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatLiveThinking

    static func agentChatLiveThinkingPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .thinking,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: [
                .user(id: 1, text: "Clarify why 429 retries grow unboundedly."),
                .thinking(id: 2, text: "Checked Retry.delay/1 and backoff limits in lib/retry.ex.", collapsed: true, durationMs: 4_200),
                .toolCall(id: 3, name: "read_file", summary: "lib/retry.ex", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 80, result: "ok", previewKind: 0, previewLines: [], step: Wire.ToolStep(text: "Read lib/retry.ex", state: 6)),
                .assistant(id: 4, text: "Delay is attempt * 100 ms with no upper bound."),
                .user(id: 5, text: "Now check whether callers depend on the return shape."),
                .thinking(id: 6, text: "Searching callers of Retry.delay/1 across lib/ and test/.\nCallers pass only the attempt count.\nThey expect a non-negative millisecond integer.\nKeeping the signature intact means we can clamp inside delay/1.", collapsed: false, durationMs: 0),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatApproval

    /// With `composerFocused`, the composer holds the keys in Insert mode, so the BEAM sends the card a key hint and the card draws its controls without their keys.
    static func agentChatApprovalPreview(composerFocused: Bool = false) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: composerFocused ? "Also check the" : "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: composerFocused ? 14 : 0,
            promptMode: composerFocused ? .insert : .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            promptFocused: composerFocused
        )
        state.seed(messages: [
                .user(id: 1, text: "Run the full test suite and fix any failures."),
                .thinking(id: 2, text: "I'll run the tests first to identify failures before making changes.", collapsed: true),
                .toolCall(id: 3, name: "read", summary: "mix.exs", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 62, result: "Read 48 lines", previewKind: 0, previewLines: []),
                // A shell command that needs network: the BEAM offers to trust its kind of command for the session or always in this project.
                .approvalToolCall(id: 4, name: "shell", summary: "Run `gh pr view 42`?", toolCallId: "tc-approve-1", sessionId: "session-approval-preview", requestId: "request-approval-preview", previewKind: 2, previewLines: ["$ gh pr view 42", "cwd: /Users/me/code/minga"], offer: Wire.ApprovalOffer(
                    accessLines: ["Network access", "Why: read the pull request's description"],
                    ruleText: "`gh pr view` with network",
                    actions: [
                        Wire.ApprovalAction(key: "y", decision: .approve, label: "Allow once"),
                        Wire.ApprovalAction(key: "l", decision: .approveRuleSession, label: "Trust `gh pr view` with network for this session"),
                        Wire.ApprovalAction(key: "a", decision: .approveRuleProject, label: "Always for this project"),
                        Wire.ApprovalAction(key: "n", decision: .reject, label: "Deny"),
                    ],
                    keyHint: composerFocused ? AgentComposerHint(keys: "esc esc", action: "answer with keys") : nil
                )),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatError

    static func agentChatErrorPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .error,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: [
                .user(id: 1, text: "Deploy the staging environment."),
                .thinking(id: 2, text: "I'll check the deployment configuration and run the staging deploy script.", collapsed: true),
                .toolCall(id: 3, name: "shell", summary: "mix release --env=staging", status: 1, isError: false, collapsed: true, autoApprovedScope: 2, durationMs: 4200, result: "Release built successfully", previewKind: 0, previewLines: []),
                .toolCall(id: 4, name: "shell", summary: "scripts/deploy.sh staging", status: 2, isError: true, collapsed: false, autoApprovedScope: 2, durationMs: 12400, result: "Error: SSH connection to staging-01.internal timed out after 30s\nexit code: 1", previewKind: 0, previewLines: []),
                .system(id: 5, text: "Tool execution failed. The deploy script could not reach the staging host.", isError: true),
                .assistant(id: 6, text: "The deploy failed because the staging host is unreachable. Check that the VPN is connected and that staging-01.internal is responding to SSH on port 22."),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatCompletion

    static func agentChatCompletionPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "/",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 1,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: Wire.PromptCompletion(
                type: 1,
                selected: 1,
                anchorLine: 0,
                anchorCol: 0,
                candidates: [
                    .init(name: "clear", detail: "Start a fresh session", id: "clear", group: "Conversation"),
                    .init(name: "compact", detail: "Summarise older history to free context", id: "compact", group: "Conversation"),
                    .init(name: "resume", detail: "Resume a saved agent session", id: "resume", group: "Conversation"),
                    .init(name: "model", detail: "Change model and provider", id: "model", group: "Agent"),
                    .init(name: "thinking", detail: "Set the thinking level", id: "thinking", group: "Agent"),
                    .init(name: "plan", detail: "Plan mode: destructive tools blocked", id: "plan", group: "Agent"),
                ]
            )
        )
        state.seed(messages: [
                .system(id: 1, text: "Agent session started.", isError: false),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatSummary

    static func agentChatSummaryPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: [
                .user(id: 1, text: "Add input validation to the user registration form."),
                .thinking(id: 2, text: "I need to add validation for email format, password strength, and required fields.", collapsed: true),
                .toolCall(id: 3, name: "read", summary: "lib/minga/accounts/registration.ex", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 95, result: "Read 82 lines", previewKind: 0, previewLines: []),
                .toolCall(id: 4, name: "edit", summary: "Add changeset validations", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 210, result: "Applied 3 edits", previewKind: 0, previewLines: []),
                .toolCall(id: 5, name: "edit", summary: "Add error message helpers", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 145, result: "Applied 1 edit", previewKind: 0, previewLines: []),
                .toolCall(id: 6, name: "shell", summary: "mix test test/minga/accounts/registration_test.exs", status: 1, isError: false, collapsed: true, autoApprovedScope: 2, durationMs: 3400, result: "8 tests, 0 failures", previewKind: 0, previewLines: []),
                .assistant(id: 7, text: "I added input validation to the registration changeset: email format check via a regex, password minimum length of 8 characters with at least one digit, and validate_required on name, email, and password. All 8 tests pass."),
                .usage(id: 8, input: 96_000, output: 2_150, cacheRead: 48_000, cacheWrite: 960, costMicros: 287_000),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatRollingRail

    static func agentChatRollingRailPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "high",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        var messages: [ChatMessageEntry] = [
            .user(id: 1, text: "Also look at why `Gemini 4 Hydrogen` says `High` when it doesn't emit reasoning tokens.")
        ]
        var nextID = 2
        let toolSteps: [(String, String, String, UInt32)] = [
            ("read_file", "lib/minga_editor/commands/agent_sub_state.ex (1-616)", "Read lib/minga_editor/commands/agent_sub_state.ex (1-616)", 100),
            ("grep", "describe_model|thinking_levels in session.ex", "Searched for describe_model|thinking_levels in session.ex", 800),
            ("read_file", "lib/minga_agent/session/model_switch.ex (1-25)", "Read ~/code/self/minga/lib/minga_agent/session/model_switch.ex (1-25)", 120),
            ("run_command", "rg -n \"project_connection_model\" ~/code/self/minga/lib/", "Ran `rg -n \"project_connection_model\" ~/code/self/minga/lib/`", 700),
            ("read_file", "lib/minga/extension/providers.ex", "Read lib/minga/extension/providers.ex", 100),
            ("run_command", "ls -la ~/.local/share/minga/extensions", "Ran `ls -la ~/.local/share/minga/extensions`", 400),
            ("grep", "thinking in test/minga_editor/input/", "Searched for thinking in test/minga_editor/input/", 200),
            ("edit_file", "lib/minga_agent/session/model_switch.ex", "Edited lib/minga_agent/session/model_switch.ex", 180)
        ]
        for (idx, item) in toolSteps.enumerated() {
            messages.append(.thinking(id: nextID, text: "Checking step \(idx + 1)", collapsed: true))
            nextID += 1
            messages.append(.toolCall(id: nextID,
                name: item.0, summary: item.1, status: 1, isError: false, collapsed: true,
                autoApprovedScope: 1, durationMs: item.3, result: "ok", previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: item.2, state: 6)
            ))
            nextID += 1
        }
        messages.append(.toolCall(id: nextID,
            name: "run_command", summary: "rg -n \"refresh_external_model|report_models\" ~/code/self/minga/lib/",
            status: 0, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "",
            previewKind: 0, previewLines: [],
            step: Wire.ToolStep(text: "Running `rg -n \"refresh_external_model|report_models\" ~/code/self/minga/lib/`", state: 1)
        ))
        state.seed(messages: messages)

        let queue = Wire.AgentQueue(
            focused: false,
            origin: .init(workspaceID: 1, recordID: "rolling-rail"),
            title: "Queued",
            summary: "1 queued",
            removedNote: "",
            selectedID: nil,
            hints: [],
            pending: [
                Wire.AgentQueue.Row(
                    identity: .init(id: 1, revision: 1),
                    kind: .followUp,
                    label: "1",
                    preview: "Also when I type in `backticks` my entry in the chat list should render inline code.",
                    attachmentCount: 0,
                    moreLines: 0,
                    sendNow: true,
                    attachments: []
                )
            ],
            removed: [],
            empty: nil
        )

        return productionAgentChatView(state: state, queue: queue, width: 760, height: 600)
    }

    // MARK: - AgentChatEmptyQueue

    static func agentChatEmptyQueuePreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.seed(messages: [
            .user(id: 1, text: "Verify `QueueSurface` auto-close"),
            .assistant(id: 2, text: "The queue closed automatically after the last item was consumed.")
        ])

        let queue = Wire.AgentQueue(
            focused: true,
            origin: .init(workspaceID: 1, recordID: "empty-queue"),
            title: "Queued",
            summary: "0 queued",
            removedNote: "",
            selectedID: nil,
            hints: [.init(action: .close, key: "q", label: "close")],
            pending: [],
            removed: [],
            empty: Wire.EmptyList(glyph: "", title: "Nothing queued", why: "", selected: 0, actions: [])
        )

        return productionAgentChatView(state: state, queue: queue, width: 760, height: 600)
    }

    // MARK: - AgentChatStickyPrompt

    static func agentChatStickyPromptPreview() -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        var longLines: [String] = ["Detailed analysis across the codebase:"]
        for i in 1...28 {
            longLines.append("\(i). Verified module \(i) invariants and edge cases for `AgentActivityRailView` and `ToolArgSummary`.")
        }
        state.seed(messages: [
            .user(id: 1, text: "Why does `Gemini 4 Hydrogen` display `High` when it doesn't emit reasoning tokens?"),
            .toolCall(id: 2,
                name: "read_file", summary: "lib/minga_agent/session/model_switch.ex", status: 1, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 120, result: "ok", previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Read ~/code/self/minga/lib/minga_agent/session/model_switch.ex (1-25)", state: 6)
            ),
            .toolCall(id: 3,
                name: "grep", summary: "describe_model in lib/", status: 1, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 420, result: "ok", previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Searched for describe_model in lib/", state: 6)
            ),
            .assistant(id: 4, text: longLines.joined(separator: "\n\n"))
        ])

        return productionAgentChatView(state: state, width: 760, height: 600)
    }

    // MARK: - AgentChatMarkdownFrappe / AgentChatMarkdownLatte

    static func agentChatMarkdownFrappePreview() -> some View {
        agentChatMarkdownPreview(
            themeSlots: catppuccinFrappeSlots(),
            codeFg: 0xA6D189,
            keywordFg: 0xCA9EE6,
            atomFg: 0xEF9F76
        )
    }

    static func agentChatMarkdownLattePreview() -> some View {
        agentChatMarkdownPreview(
            themeSlots: catppuccinLatteSlots(),
            codeFg: 0x40A02B,
            keywordFg: 0x8839EF,
            atomFg: 0xFE640B
        )
    }

    // MARK: - AgentChatMarkdownTable (AstroDark / Frappe / Latte)

    static func agentChatMarkdownTableAstroDarkPreview() -> some View {
        agentChatMarkdownTablePreview(
            themeSlots: astroDarkSlots(),
            codeFg: 0x98BE65,
            linkFg: 0x50A4E9
        )
    }

    static func agentChatMarkdownTableFrappePreview() -> some View {
        agentChatMarkdownTablePreview(
            themeSlots: catppuccinFrappeSlots(),
            codeFg: 0xA6D189,
            linkFg: 0x8CAAEE
        )
    }

    static func agentChatMarkdownTableLattePreview() -> some View {
        agentChatMarkdownTablePreview(
            themeSlots: catppuccinLatteSlots(),
            codeFg: 0x40A02B,
            linkFg: 0x1E66F5
        )
    }

    private static func agentChatMarkdownTablePreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        codeFg: UInt32,
        linkFg: UInt32
    ) -> some View {
        func run(
            _ text: String,
            fg: UInt32 = 0,
            bold: Bool = false,
            italic: Bool = false,
            underline: Bool = false,
            code: Bool = false,
            linkURL: String? = nil
        ) -> Wire.StyledTextRun {
            Wire.StyledTextRun(
                text: text,
                fgR: UInt8((fg >> 16) & 0xFF),
                fgG: UInt8((fg >> 8) & 0xFF),
                fgB: UInt8(fg & 0xFF),
                bgR: 0,
                bgG: 0,
                bgB: 0,
                bold: bold,
                italic: italic,
                underline: underline,
                code: code,
                linkURL: linkURL
            )
        }

        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            promptFocused: true
        )

        let blocks: [Wire.AgentMarkdownBlock] = [
            Wire.AgentMarkdownBlock(
                id: 1, kind: .heading, flags: 0,
                lines: [[run("Table rendering (#6513)", bold: true)]],
                level: 2, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 2, kind: .paragraph, flags: 0,
                lines: [[run("Repro table from ticket #6513 with inline formatting preserved:")]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 3, kind: .table, flags: 0, lines: [],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0,
                tableAlignments: [.left, .center, .right],
                tableHeaderCells: [
                    [run("Situation", bold: true)],
                    [run("What to show", bold: true)],
                    [run("Ref", bold: true)],
                ],
                tableRows: [
                    [
                        [run("Local")],
                        [run("Show "), run("bold", bold: true), run(" and "), run("inline code", fg: codeFg, code: true), run(".")],
                        [run("docs", fg: linkFg, underline: true, linkURL: "https://example.com")],
                    ],
                    [
                        [run("Remote")],
                        [run("Show the "), run("host", italic: true), run(" with "), run("mix test", fg: codeFg, code: true), run(".")],
                        [run("42 ms")],
                    ],
                ]
            ),
            Wire.AgentMarkdownBlock(
                id: 4, kind: .paragraph, flags: 0,
                lines: [[run("Wide table scrolling horizontally while keeping cells readable:")]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 5, kind: .table, flags: 0, lines: [],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0,
                tableAlignments: [.left, .left, .center, .right, .left],
                tableHeaderCells: [
                    [run("Layer", bold: true)],
                    [run("Module", bold: true)],
                    [run("Kind", bold: true)],
                    [run("Version", bold: true)],
                    [run("Notes", bold: true)],
                ],
                tableRows: [
                    [
                        [run("Wire")],
                        [run("agent_conversation.rs", fg: codeFg, code: true)],
                        [run("0x08", fg: codeFg, code: true)],
                        [run("v149")],
                        [run("Validates 1..=64 cols and alignments 0..=3")],
                    ],
                    [
                        [run("Model")],
                        [run("conversation_text.rs", fg: codeFg, code: true)],
                        [run("UTF-8")],
                        [run("v149")],
                        [run("Header and body cells checked before commit")],
                    ],
                ]
            ),
        ]

        state.seed(messages: [
            .user(id: 1, text: "Render the GFM tables from #6513."),
            .assistantMarkdown(id: 2, blocks: blocks),
        ])

        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    private static func agentChatMarkdownPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        codeFg: UInt32,
        keywordFg: UInt32,
        atomFg: UInt32
    ) -> some View {
        func run(_ text: String, fg: UInt32 = 0, bold: Bool = false, code: Bool = false) -> Wire.StyledTextRun {
            Wire.StyledTextRun(
                text: text,
                fgR: UInt8((fg >> 16) & 0xFF),
                fgG: UInt8((fg >> 8) & 0xFF),
                fgB: UInt8(fg & 0xFF),
                bgR: 0,
                bgG: 0,
                bgB: 0,
                bold: bold,
                italic: false,
                underline: false,
                code: code,
                linkURL: nil
            )
        }

        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            promptFocused: true
        )

        let blocks: [Wire.AgentMarkdownBlock] = [
            Wire.AgentMarkdownBlock(
                id: 1, kind: .heading, flags: 0,
                lines: [[run("Markdown polish summary", bold: true)]],
                level: 2, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 2, kind: .paragraph, flags: 0,
                lines: [[
                    run("Prose inherits primary text via "),
                    run("default_fg/1", fg: codeFg, code: true),
                    run(" returning "),
                    run("0", bold: true),
                    run(", so "),
                    run("Catppuccin", bold: true),
                    run(" themes never borrow syntax variables."),
                ]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 3, kind: .spacer, flags: 0, lines: [],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 1,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 4, kind: .paragraph, flags: 0,
                lines: [
                    [
                        run("Blank lines collapse to a "),
                        run("single paragraph gap", bold: true),
                        run(" while separate lines inside a paragraph share full reading leading."),
                    ],
                    [
                        run("Inline spans like "),
                        run("MarkdownHighlight.code_bg/1", fg: codeFg, code: true),
                        run(" paint over the active theme surface."),
                    ],
                ],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 5, kind: .listItem, flags: 0,
                lines: [[run("• "), run("Heading hierarchy", bold: true), run(": levels 1, 2, and 3 step cleanly down from 16 pt to 14 pt.")]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 6, kind: .listItem, flags: 0,
                lines: [[run("• "), run("Quiet activity rail", bold: true), run(": folded completed rails drop to regular weight and muted ink.")]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 7, kind: .listItem, flags: 0,
                lines: [[run("• "), run("Normal-mode composer", bold: true), run(": placeholder clears the block cursor cleanly.")]],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "", label: "", targetPath: "", capabilityFlags: 0
            ),
            Wire.AgentMarkdownBlock(
                id: 8, kind: .codeBlock, flags: 0x01,
                lines: [
                    [run("defp ", fg: keywordFg, code: true), run("code_bg", code: true), run("(theme), ", code: true), run("do: ", fg: keywordFg, code: true), run("theme_color(theme, \"code_bg\", ", code: true), run("0", fg: atomFg, code: true), run(")", code: true)],
                    [run("defp ", fg: keywordFg, code: true), run("header_fg", code: true), run("(_theme), ", code: true), run("do: ", fg: keywordFg, code: true), run("0", fg: atomFg, code: true)],
                ],
                level: 0, indent: 0, ordered: false, ordinal: 0, height: 0,
                language: "elixir", label: "Elixir", targetPath: "lib/minga_editor/agent/markdown_highlight.ex", capabilityFlags: 0
            ),
        ]

        state.seed(messages: [
            .user(id: 1, text: "Check `MarkdownHighlight` colors and spacing in `AgentChatView`."),
            .toolCall(
                id: 2, name: "read_file", summary: "lib/minga_editor/agent/markdown_highlight.ex",
                status: 1, isError: false, collapsed: true, autoApprovedScope: 1,
                durationMs: 140, result: "ok", previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Read lib/minga_editor/agent/markdown_highlight.ex", state: 6)
            ),
            .toolCall(
                id: 3, name: "edit_file", summary: "lib/minga_editor/agent/markdown_highlight.ex",
                status: 1, isError: false, collapsed: true, autoApprovedScope: 1,
                durationMs: 220, result: "ok", previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Edited lib/minga_editor/agent/markdown_highlight.ex", state: 6)
            ),
            .assistantMarkdown(id: 4, blocks: blocks),
        ])

        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    private static func mergingPreviewSlots(_ overrides: [UInt8: UInt32]) -> [(UInt8, UInt8, UInt8, UInt8)] {
        var merged: [UInt8: (UInt8, UInt8, UInt8)] = [:]
        for (slot, r, g, b) in PreviewFixtures.themeSlots {
            merged[slot] = (r, g, b)
        }
        for (slot, rgb) in overrides {
            merged[slot] = (UInt8((rgb >> 16) & 0xFF), UInt8((rgb >> 8) & 0xFF), UInt8(rgb & 0xFF))
        }
        return merged.sorted { $0.key < $1.key }.map { slot, rgb in
            (slot, rgb.0, rgb.1, rgb.2)
        }
    }

    static func catppuccinFrappeSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        var slots: [UInt8: UInt32] = [
            GUI_COLOR_EDITOR_BG: 0x303446, GUI_COLOR_EDITOR_FG: 0xC6D0F5,
            GUI_COLOR_POPUP_BG: 0x292C3C, GUI_COLOR_POPUP_FG: 0xC6D0F5,
            GUI_COLOR_POPUP_BORDER: 0x838BA7,
            GUI_COLOR_MODELINE_BAR_BG: 0x292C3C, GUI_COLOR_MODELINE_BAR_FG: 0xC6D0F5,
            GUI_COLOR_GUTTER_FG: 0x838BA7,
            GUI_COLOR_ACCENT: 0x8CAAEE,
            GUI_COLOR_AGENT_PANEL_BG: 0x303446, GUI_COLOR_AGENT_HEADER_BG: 0x292C3C,
            GUI_COLOR_AGENT_HEADER_FG: 0x8CAAEE, GUI_COLOR_AGENT_INPUT_BORDER: 0x8CAAEE,
            GUI_COLOR_AGENT_INPUT_BG: 0x292C3C, GUI_COLOR_AGENT_INPUT_PLACEHOLDER: 0x949CBB,
            GUI_COLOR_AGENT_TEXT_FG: 0xC6D0F5, GUI_COLOR_AGENT_TOOL_BORDER: 0xE5C890,
            GUI_COLOR_AGENT_TOOL_HEADER: 0xE5C890, GUI_COLOR_AGENT_CODE_BG: 0x232634,
            GUI_COLOR_AGENT_CODE_BORDER: 0x626880,
        ]
        for role in ColorRole.allCases { slots[role.rawValue] = BundledFrappe.rgb(role) }
        return mergingPreviewSlots(slots)
    }

    static func astroDarkSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        mergingPreviewSlots([
            ColorRole.you.rawValue: 0x50A4E9,
            ColorRole.minga.rawValue: 0xDD97F1,
            ColorRole.mingaShade.rawValue: 0x4B3C57,
            ColorRole.needsYou.rawValue: 0xF5983A,
            ColorRole.failure.rawValue: 0xF8747E,
            ColorRole.done.rawValue: 0x75AD47,
            ColorRole.warning.rawValue: 0xD09214,
            ColorRole.waiting.rawValue: 0x696C76,
            ColorRole.info.rawValue: 0x50A4E9,
            ColorRole.group.rawValue: 0x50A4E9,
            ColorRole.text.rawValue: 0xADB0BB,
            ColorRole.textMuted.rawValue: 0x858892,
            ColorRole.surface.rawValue: 0x1A1D23,
            ColorRole.surfaceRaised.rawValue: 0x14161B,
            ColorRole.surfaceBar.rawValue: 0x111317,
            ColorRole.border.rawValue: 0x696C76,
            ColorRole.focus.rawValue: 0x50A4E9,
            ColorRole.youShade.rawValue: 0x263C51,
            ColorRole.mingaKept.rawValue: 0xAC79BE,
            GUI_COLOR_EDITOR_BG: 0x1A1D23, GUI_COLOR_EDITOR_FG: 0xADB0BB,
            GUI_COLOR_POPUP_BG: 0x111317, GUI_COLOR_POPUP_FG: 0xADB0BB,
            GUI_COLOR_POPUP_BORDER: 0x696C76,
            GUI_COLOR_MODELINE_BAR_BG: 0x111317, GUI_COLOR_MODELINE_BAR_FG: 0xADB0BB,
            GUI_COLOR_GUTTER_FG: 0x696C76,
            GUI_COLOR_ACCENT: 0x50A4E9,
        ])
    }

    static func catppuccinLatteSlots() -> [(UInt8, UInt8, UInt8, UInt8)] {
        mergingPreviewSlots([
            ColorRole.you.rawValue: 0x1E66F5,
            ColorRole.minga.rawValue: 0x8839EF,
            ColorRole.mingaShade.rawValue: 0xD5C3F4,
            ColorRole.needsYou.rawValue: 0xD35400,
            ColorRole.failure.rawValue: 0xA80F2F,
            ColorRole.done.rawValue: 0x388E25,
            ColorRole.warning.rawValue: 0x694104,
            ColorRole.waiting.rawValue: 0x7C7F93,
            ColorRole.info.rawValue: 0x179299,
            ColorRole.group.rawValue: 0x1650C0,
            ColorRole.text.rawValue: 0x4C4F69,
            ColorRole.textMuted.rawValue: 0x5C5F77,
            ColorRole.surface.rawValue: 0xEFF1F5,
            ColorRole.surfaceRaised.rawValue: 0xCCD0DA,
            ColorRole.surfaceBar.rawValue: 0xE6E9EF,
            ColorRole.border.rawValue: 0x7C7F93,
            ColorRole.focus.rawValue: 0x1650C0,
            ColorRole.youShade.rawValue: 0xBFD1F5,
            ColorRole.mingaKept.rawValue: 0xA267F1,
            GUI_COLOR_EDITOR_BG: 0xEFF1F5, GUI_COLOR_EDITOR_FG: 0x4C4F69,
            GUI_COLOR_POPUP_BG: 0xE6E9EF, GUI_COLOR_POPUP_FG: 0x4C4F69,
            GUI_COLOR_POPUP_BORDER: 0x7C7F93,
            GUI_COLOR_MODELINE_BAR_BG: 0xE6E9EF, GUI_COLOR_MODELINE_BAR_FG: 0x4C4F69,
            GUI_COLOR_GUTTER_FG: 0x7C7F93,
            GUI_COLOR_ACCENT: 0x1E66F5,
            GUI_COLOR_AGENT_PANEL_BG: 0xEFF1F5, GUI_COLOR_AGENT_HEADER_BG: 0xE6E9EF,
            GUI_COLOR_AGENT_HEADER_FG: 0x1E66F5, GUI_COLOR_AGENT_INPUT_BORDER: 0x1E66F5,
            GUI_COLOR_AGENT_INPUT_BG: 0xE6E9EF, GUI_COLOR_AGENT_INPUT_PLACEHOLDER: 0x5C5F77,
            GUI_COLOR_AGENT_TEXT_FG: 0x4C4F69, GUI_COLOR_AGENT_TOOL_BORDER: 0xDF8E1D,
            GUI_COLOR_AGENT_TOOL_HEADER: 0xDF8E1D, GUI_COLOR_AGENT_CODE_BG: 0xE6E9EF,
            GUI_COLOR_AGENT_CODE_BORDER: 0xACB0BE,
        ])
    }

    static func agentChatScratchPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)]
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "claude-sonnet-5",
            thinkingLevel: "low",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.setModelPill("Sonnet 5 · Low")
        state.setWorkingFolder(AgentWorkingFolder(
            kind: .scratch,
            label: "Scratch",
            path: "/Users/me/.local/share/minga/scratch/session-42",
            detail: "File and shell tools run in this chat's isolated scratch folder. Move it to a project anytime with SPC m p.",
            canMove: true
        ))
        state.seed(messages: [
            .system(id: 1, text: "Minga is working in a scratch folder. Move it to a project anytime with SPC m p.", isError: false),
            .user(id: 2, text: "Draft a tiny script to check CSV column counts."),
            .assistant(id: 3, text: "I can draft that here in the scratch folder, or you can move this chat into a project anytime."),
        ])
        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    static func agentChatFolderProjectPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        narrow: Bool = false,
        remote: Bool = false
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Keep working on the working-folder badge placement",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 49,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.setModelPill("Sonnet 4 · Medium")
        state.setWorkingFolder(AgentWorkingFolder(
            kind: .project,
            label: "Project · minga",
            path: remote ? "/srv/devbox/minga" : "/Users/me/code/minga",
            detail: "",
            canMove: !remote,
            remoteHost: remote ? "devbox" : "",
            remoteStatus: remote ? .reconnecting : .local
        ))
        // Deliberately omit any folder-change notice so the persistent badge alone tells the user where tools run.
        state.seed(messages: [
            .user(id: 1, text: "Check the composer badge layout after moving out of Scratch."),
            .assistant(id: 2, text: "The folder-change notice has scrolled away, and the badge beside the model selector still shows Project · minga."),
        ])
        let width: CGFloat = narrow ? 320 : 760
        return productionAgentChatView(state: state, width: width, height: 600, themeSlots: themeSlots)
    }

    static func agentChatFolderLongPathPopoverPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        narrow: Bool = false
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .idle,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Keep working on the working-folder popover layout",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 50,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.setModelPill("Sonnet 4 · Medium")
        state.setWorkingFolder(AgentWorkingFolder(
            kind: .project,
            label: "Project · fix-6688-skill-completion",
            path: "/Users/jsmestad/code/self/minga-worktrees/fix-6688-skill-completion",
            detail: "",
            canMove: true
        ))
        state.seed(messages: [
            .user(id: 1, text: "Check the working-folder popover on a long worktree path."),
            .assistant(id: 2, text: "The folder name sits in the heading, the full path wraps inside a bounded width, and Move chat to project stays reachable."),
        ])
        let width: CGFloat = narrow ? 320 : 760
        return productionAgentChatView(state: state, width: width, height: 600, themeSlots: themeSlots)
            .environment(\.storyboardWorkingFolderPopoverOpen, true)
    }

    static func agentChatSendErrorRecoveryPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        pending: Bool = false
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .error,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Keep my unfinished draft untouched",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 34,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.setModelPill("Sonnet 4 · Medium")
        state.setSendErrorRecovery(
            AgentSendErrorRecovery(
                messageID: 4,
                offer: 42,
                kind: .retry,
                actionLabel: pending ? "Retrying…" : "Retry",
                pending: pending
            )
        )
        state.seed(messages: [
            .user(id: 1, text: "Earlier check that timed out."),
            .system(id: 2, text: "Couldn't reach the model provider. Check your network connection, then try again.", isError: true),
            .user(id: 3, text: "Summarize the failing migration diff and suggest a fix."),
            .system(id: 4, text: "Couldn't reach the model provider. Check your network connection, then try again.", isError: true),
        ])
        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    static func agentChatTimeoutContinuePreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)],
        pending: Bool = false
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .error,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "Keep my unfinished draft untouched",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 34,
            promptMode: .insert,
            promptVisibleRows: 1,
            promptCompletion: nil
        )
        state.setModelPill("Sonnet 4 · Medium")
        state.setSendErrorRecovery(
            AgentSendErrorRecovery(
                messageID: 4,
                offer: 43,
                kind: .retry,
                actionLabel: pending ? "Continuing…" : "Continue",
                pending: pending
            )
        )
        state.seed(messages: [
            .user(id: 1, text: "Summarize the failing migration diff and suggest a fix."),
            .toolCall(id: 2, name: "read_file", summary: "priv/repo/migrations/20261230_add_index.exs", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 42, result: "ok", previewKind: 0, previewLines: [], step: Wire.ToolStep(text: "Read priv/repo/migrations/20261230_add_index.exs", state: 6)),
            .assistant(id: 3, text: "The index creation fails on existing duplicate rows in `session_events`."),
            .system(id: 4, text: "The model response timed out after completed tool work. Your partial response and tool history are preserved. Select Continue to ask the model to finish.", isError: true),
        ])
        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    // MARK: - AgentChatRunningCommands (AstroDark / Frappe / Latte)

    private static func makePreviewStopTarget() -> AgentStopTarget {
        AgentStopTarget(sessionID: "preview", requestID: "req-1", keyHint: "esc")
    }

    static func agentChatRunningCommandsPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)]
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            stopTarget: makePreviewStopTarget()
        )
        let startedMs = UInt64(Date().addingTimeInterval(-12).timeIntervalSince1970 * 1_000)
        let longCmd = #"rg -n "foo|bar" lib/ && echo `date` | sed 's/a/*b*/g' | head -n 5"#
        state.seed(messages: [
            .user(id: 1, text: "Check formatting, tests, and git status."),
            .toolCall(
                id: 2, name: "read_file", summary: "lib/minga_editor/editor.ex", status: 1, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 80, result: "ok",
                previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Read lib/minga_editor/editor.ex", state: 6)
            ),
            .toolCall(
                id: 3, name: "shell", summary: "mix format --check-formatted", status: 1, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 420, result: "ok",
                previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Ran `mix format --check-formatted`", state: 6)
            ),
            .toolCall(
                id: 4, name: "shell", summary: "mix test", status: 2, isError: true,
                collapsed: true, autoApprovedScope: 1, durationMs: 1_240, result: "1 failure",
                previewKind: 0, previewLines: [],
                step: Wire.ToolStep(text: "Ran `mix test` · 1 failure", state: 5)
            ),
            .toolCall(
                id: 5, name: "shell", summary: longCmd, status: 1, isError: false,
                collapsed: false, autoApprovedScope: 1, durationMs: 310, result: "",
                previewKind: 0, previewLines: ["$ \(longCmd)"],
                step: Wire.ToolStep(text: "Ran `\(longCmd)`", state: 6)
            ),
            .assistant(id: 6, text: "One test failed. Checking the working tree before patching."),
            .user(id: 7, text: "Show git status."),
            .toolCall(
                id: 8, name: "shell", summary: "git status --short", status: 0, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "",
                previewKind: 0, previewLines: ["$ git status --short"],
                step: Wire.ToolStep(text: "Running `git status --short`", state: 1, startedAtUnixMs: startedMs, stopKey: "esc")
            ),
        ])
        return productionAgentChatView(state: state, width: 760, height: 600, themeSlots: themeSlots)
    }

    static func agentChatRunningCommandsNarrowPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)]
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .executingTool,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            stopTarget: makePreviewStopTarget()
        )
        let startedMs = UInt64(Date().addingTimeInterval(-12).timeIntervalSince1970 * 1_000)
        let longCmd = #"rg -n "foo|bar" lib/ && echo `date` | sed 's/a/*b*/g' | head -n 5"#
        state.seed(messages: [
            .user(id: 1, text: "Search for matches."),
            .toolCall(
                id: 2, name: "shell", summary: longCmd, status: 0, isError: false,
                collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "",
                previewKind: 0, previewLines: ["$ \(longCmd)"],
                step: Wire.ToolStep(text: "Running `\(longCmd)`", state: 1, startedAtUnixMs: startedMs, stopKey: "esc")
            ),
        ])
        return productionAgentChatView(state: state, width: 380, height: 360, themeSlots: themeSlots)
    }

    static func agentChatWorkingPlaceholderPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)]
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .thinking,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            stopTarget: makePreviewStopTarget()
        )
        state.seed(messages: [
            .user(id: 1, text: "Inspect why the build is slow."),
        ])
        return productionAgentChatView(state: state, width: 760, height: 360, themeSlots: themeSlots)
    }

    static func agentChatStoppingPreview(
        themeSlots: [(UInt8, UInt8, UInt8, UInt8)]
    ) -> some View {
        let state = AgentChatState()
        state.update(
            visible: true,
            status: .thinking,
            model: "anthropic:claude-sonnet-4",
            thinkingLevel: "medium",
            prompt: "",
            promptLineCount: 1,
            promptCursorLine: 0,
            promptCursorCol: 0,
            promptMode: .normal,
            promptVisibleRows: 1,
            promptCompletion: nil,
            stopTarget: makePreviewStopTarget(),
            stopping: true
        )
        state.seed(messages: [
            .user(id: 1, text: "Check formatting, tests, and git status."),
        ])
        return productionAgentChatView(state: state, width: 760, height: 360, themeSlots: themeSlots)
    }
}
