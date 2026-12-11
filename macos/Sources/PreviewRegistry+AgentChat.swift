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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: PreviewFixtures.agentChatMessages())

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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
                Wire.ChatMessage(beamId: 1, content: .user(text: "Refactor the buffer module to separate read and write concerns into distinct GenServer processes.")),
                Wire.ChatMessage(beamId: 2, content: .thinking(text: "The buffer module currently mixes read-only queries (content, line count, syntax tree) with mutation operations (insert, delete, undo/redo). Splitting these would let readers proceed without blocking on writes, improving latency for completions and diagnostics that only need a snapshot.", collapsed: false)),
                Wire.ChatMessage(beamId: 3, content: .toolCall(name: "read", summary: "lib/minga/buffer/process.ex", status: 0, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 0, result: "", previewKind: 0, previewLines: [])),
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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
                Wire.ChatMessage(beamId: 1, content: .user(text: "Run the full test suite and fix any failures.")),
                Wire.ChatMessage(beamId: 2, content: .thinking(text: "I'll run the tests first to identify failures before making changes.", collapsed: true)),
                Wire.ChatMessage(beamId: 3, content: .toolCall(name: "read", summary: "mix.exs", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 62, result: "Read 48 lines", previewKind: 0, previewLines: [])),
                // A shell command that needs network: the BEAM offers to trust its kind of command for the session or always in this project.
                Wire.ChatMessage(beamId: 4, content: .approvalToolCall(name: "shell", summary: "Run `gh pr view 42`?", toolCallId: "tc-approve-1", sessionId: "session-approval-preview", requestId: "request-approval-preview", previewKind: 2, previewLines: ["$ gh pr view 42", "cwd: /Users/me/code/minga"], offer: Wire.ApprovalOffer(
                    accessLines: ["Network access", "Why: read the pull request's description"],
                    ruleText: "`gh pr view` with network",
                    actions: [
                        Wire.ApprovalAction(key: "y", decision: .approve, label: "Allow once"),
                        Wire.ApprovalAction(key: "l", decision: .approveRuleSession, label: "Trust `gh pr view` with network for this session"),
                        Wire.ApprovalAction(key: "a", decision: .approveRuleProject, label: "Always for this project"),
                        Wire.ApprovalAction(key: "n", decision: .reject, label: "Deny"),
                    ],
                    keyHint: composerFocused ? AgentComposerHint(keys: "esc esc", action: "answer with keys") : nil
                ))),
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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
                Wire.ChatMessage(beamId: 1, content: .user(text: "Deploy the staging environment.")),
                Wire.ChatMessage(beamId: 2, content: .thinking(text: "I'll check the deployment configuration and run the staging deploy script.", collapsed: true)),
                Wire.ChatMessage(beamId: 3, content: .toolCall(name: "shell", summary: "mix release --env=staging", status: 1, isError: false, collapsed: true, autoApprovedScope: 2, durationMs: 4200, result: "Release built successfully", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 4, content: .toolCall(name: "shell", summary: "scripts/deploy.sh staging", status: 2, isError: true, collapsed: false, autoApprovedScope: 2, durationMs: 12400, result: "Error: SSH connection to staging-01.internal timed out after 30s\nexit code: 1", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 5, content: .system(text: "Tool execution failed. The deploy script could not reach the staging host.", isError: true)),
                Wire.ChatMessage(beamId: 6, content: .assistant(text: "The deploy failed because the staging host is unreachable. Check that the VPN is connected and that staging-01.internal is responding to SSH on port 22.")),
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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
                Wire.ChatMessage(beamId: 1, content: .system(text: "Agent session started.", isError: false)),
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
        state.applyTranscript(mode: 0, epoch: 1, baseCount: 0, messages: [
                Wire.ChatMessage(beamId: 1, content: .user(text: "Add input validation to the user registration form.")),
                Wire.ChatMessage(beamId: 2, content: .thinking(text: "I need to add validation for email format, password strength, and required fields.", collapsed: true)),
                Wire.ChatMessage(beamId: 3, content: .toolCall(name: "read", summary: "lib/minga/accounts/registration.ex", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 95, result: "Read 82 lines", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 4, content: .toolCall(name: "edit", summary: "Add changeset validations", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 210, result: "Applied 3 edits", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 5, content: .toolCall(name: "edit", summary: "Add error message helpers", status: 1, isError: false, collapsed: true, autoApprovedScope: 1, durationMs: 145, result: "Applied 1 edit", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 6, content: .toolCall(name: "shell", summary: "mix test test/minga/accounts/registration_test.exs", status: 1, isError: false, collapsed: true, autoApprovedScope: 2, durationMs: 3400, result: "8 tests, 0 failures", previewKind: 0, previewLines: [])),
                Wire.ChatMessage(beamId: 7, content: .assistant(text: "I added input validation to the registration changeset: email format check via a regex, password minimum length of 8 characters with at least one digit, and validate_required on name, email, and password. All 8 tests pass.")),
                Wire.ChatMessage(beamId: 8, content: .usage(input: 96_000, output: 2_150, cacheRead: 48_000, cacheWrite: 960, costMicros: 287_000)),
            ]
        )

        return productionAgentChatView(state: state, width: 760, height: 600)
    }
}
