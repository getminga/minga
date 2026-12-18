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
}
