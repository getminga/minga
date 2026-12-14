package ui

import (
	"fmt"
	"image/color"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

type agentPanel struct {
	animationFrame   uint64
	animationRunning bool
	lastPromptFit    protocol.AgentPromptFit
}

func (m Model) agentAnimating(chat protocol.AgentChat) bool {
	// Under reduced motion the working mark holds its first frame.
	if !m.motion.enabled() || !chat.Visible || chat.Lifecycle != protocol.AgentChatConversation {
		return false
	}
	if chat.Status == 5 {
		return false
	}
	return m.transcript != nil && m.transcript.hasAnimatedMessages()
}

func (a *agentPanel) tick() {
	a.animationFrame++
}

func (a *agentPanel) spinner() string {
	frames := generated.StateWorking.Token().Frames
	return frames[int(a.animationFrame)%len(frames)]
}

// handleKey resolves read and collapse shortcuts against stable resident message IDs.
func (a *agentPanel) handleKey(chat protocol.AgentChat, messages *residentTranscript, msg tea.KeyPressMsg) ([]byte, bool) {
	if !chat.Visible || chat.Lifecycle != protocol.AgentChatConversation {
		return nil, false
	}
	key := msg.Key()
	if !key.Mod.Contains(tea.ModCtrl) || !key.Mod.Contains(tea.ModAlt) {
		return nil, false
	}
	switch key.Code {
	case 'o', 'O':
		message, ok := messages.latest(transcriptSummaryRetainedOutput)
		if !ok {
			return nil, false
		}
		return protocol.EncodeGUIAgentReadRetainedOutput(message.ID, message.RetainedOutputOffer), true
	case 'x', 'X':
		messageID, ok := latestToolMessageID(messages)
		if !ok {
			return nil, false
		}
		return protocol.EncodeGUIAgentToolToggle(messageID), true
	case 'z', 'Z':
		messageID, ok := latestThinkingMessageID(messages)
		if !ok {
			return nil, false
		}
		return protocol.EncodeGUIAgentToolToggle(messageID), true
	default:
		return nil, false
	}
}

// Ctrl+Alt+O is intercepted by Update only for a visible, focused parent conversation
// when neither Help nor the child peek has taken its keyboard route.
func (m Model) retainedOutputKeyHint() bool {
	component, _ := m.focusedComponent()
	chat, visible := m.agentChat()
	_, peekFocused := m.focusedSubagentPeek()
	_, help := m.activeAgentHelpRect()
	return component == "agent" && visible && chat.Lifecycle == protocol.AgentChatConversation && !peekFocused && !help
}

func (a *agentPanel) panelHeight(height int) int {
	return min(max(height/2, 8), 18)
}

const (
	agentKindUser              byte = 0x01
	agentKindAssistant         byte = 0x02
	agentKindThinking          byte = 0x03
	agentKindTool              byte = 0x04
	agentKindSystem            byte = 0x05
	agentKindUsage             byte = 0x06
	agentKindStyled            byte = 0x07
	agentKindStyledTool        byte = 0x08
	agentKindApprovalTool      byte = 0x09
	agentKindAssistantMarkdown byte = 0x0A
	// agentKindSentNow is a message you sent into a working turn: it stays inside Minga's reply, where Minga read it.
	agentKindSentNow byte = 0x10
)

const (
	// agentThinkingLiveLines is how many of its newest lines a live thought shows.
	agentThinkingLiveLines = 3
	agentToolExpandedLines = 10
)

func (m Model) renderAgentChatPanel(chat protocol.AgentChat) []string {
	return m.renderAgentChatPanelWithLimit(chat, max(m.width, 1), m.agent.panelHeight(m.height))
}

func (m Model) renderAgentChatInRect(chat protocol.AgentChat, width, limit int) []string {
	if limit <= 0 {
		return nil
	}
	p := m.palette()
	contentWidth := max(width-2, 1)
	lines := m.renderAgentChatPanelWithLimit(chat, contentWidth, limit)
	blank := lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(strings.Repeat(" ", width))
	for index, line := range lines {
		lines[index] = m.insetAgentLine(line, width)
	}
	for len(lines) < limit {
		lines = append(lines, blank)
	}
	return takeLines(lines, limit)
}

func (m Model) insetAgentLine(line string, width int) string {
	p := m.palette()
	if width <= 1 {
		return line
	}
	inset := lipgloss.NewStyle().Background(p.AgentPanel()).Render(" ")
	return fitAgentTranscriptRow(inset+line, width, lipgloss.NewStyle().Background(p.AgentPanel()))
}

func (m Model) renderAgentChatPanelWithLimit(chat protocol.AgentChat, width int, limit int) []string {
	limit = max(limit, 1)
	empty := chat.Question == nil && chat.Pending == "" && strings.TrimSpace(chat.Prompt) == "" && m.transcript.len() == 0
	// Beside another window the header is the pane's label row, which the BEAM
	// reserved above this rect, so the conversation keeps every row it was given.
	if limit <= 2 || chat.PaneLabel != protocol.PaneLabelNone {
		return m.renderAgentMainColumn(chat, width, limit, empty)
	}
	lines := []string{m.renderAgentHeader(chat, width)}

	lines = append(lines, m.renderAgentMainColumn(chat, width, limit-1, empty)...)
	return takeLines(lines, limit)
}

func (m Model) agentPanelHeight() int {
	return m.agent.panelHeight(m.height)
}

func (m Model) renderAgentMainColumn(chat protocol.AgentChat, width int, budget int, empty bool) []string {
	composer := m.renderAgentComposerWithLimit(chat, width, m.agentComposerBudget(chat, budget))
	// The completion popup floats: it is painted over the rows directly above
	// the queue and composer and takes no rows from anything, so the transcript,
	// question, queue and composer keep their size, position and fit.
	above := budget - len(composer) - m.queueViewport.box.Height
	completion := m.renderAgentPromptCompletion(chat.Completion, width, above)
	if chat.Lifecycle != protocol.AgentChatConversation {
		transcriptBudget := budget - len(composer)
		lines := m.renderAgentLifecycleNotice(chat, width, transcriptBudget)
		lines = append(lines, m.renderAgentResidentTranscript(transcriptBudget-len(lines), width)...)
		for len(lines) < transcriptBudget {
			lines = append(lines, m.renderAgentBlankLine(width))
		}
		return append(overlayBottom(lines, completion), composer...)
	}
	available := above
	note := m.questionQueueNote(chat.Question, width, available)
	available -= len(note)
	lines := make([]string, 0, budget)
	card := m.layoutQuestion(chat.Question, width, available)
	_, statusHeight, contentBudget, messageBudget := agentMainColumnBudgets(chat, len(composer), budget-m.queueViewport.box.Height-len(card.rows)-len(note))
	messageCount := m.transcript.len()
	sparse := chat.Question == nil && messageCount <= 1 && chat.Pending == "" && strings.TrimSpace(chat.Prompt) == ""
	if chat.Pending != "" && len(lines) < contentBudget {
		lines = append(lines, m.renderAgentNotice("◆ approval", chat.Pending, width))
	}

	if len(lines) < contentBudget {
		lines = append(lines, m.renderAgentTranscriptHeader(width))
	}

	messageLines := m.renderAgentResidentTranscript(messageBudget, width)
	lines = append(lines, messageLines...)

	if empty && len(lines) < contentBudget {
		lines = append(lines, takeLines(m.renderAgentEmptyState(width), max(contentBudget-len(lines), 0))...)
	} else if sparse && len(lines) < contentBudget {
		lines = append(lines, takeLines(m.renderAgentLandingState(width), max(contentBudget-len(lines), 0))...)
	}

	for len(lines) < contentBudget {
		lines = append(lines, m.renderAgentBlankLine(width))
	}
	if statusHeight > 0 {
		lines = append(lines, m.renderAgentTranscriptSummary(chat, width))
	}
	for _, row := range card.rows {
		lines = append(lines, row.text)
	}
	lines = append(lines, note...)
	lines = overlayBottom(lines, completion)
	lines = m.appendAgentQueue(lines)
	lines = append(lines, composer...)
	return takeLines(lines, budget)
}

// overlayBottom paints popup over the last rows of lines without changing how
// many rows there are.
func overlayBottom(lines, popup []string) []string {
	if len(popup) == 0 {
		return lines
	}
	start := max(len(lines)-len(popup), 0)
	out := append([]string(nil), lines[:start]...)
	return append(out, popup[len(popup)-(len(lines)-start):]...)
}

// renderAgentLifecycleNotice draws a non-conversation chat: a glyph and
// headline, the BEAM's sentence about the cause, the one action it offers as a
// clickable zone with its key hint, then the muted draft note. The headline,
// action label, key hint and note are rendered exactly as sent; an empty note
// draws no line.
func (m Model) renderAgentLifecycleNotice(chat protocol.AgentChat, width, budget int) []string {
	if budget <= 0 {
		return nil
	}
	p := m.palette()
	surface := lipgloss.NewStyle().Background(p.SurfaceAlt())
	headline := lipgloss.NewStyle().Bold(true).Foreground(p.Text()).Background(p.SurfaceAlt())
	secondary := lipgloss.NewStyle().Foreground(p.Text()).Background(p.SurfaceAlt())
	muted := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.SurfaceAlt())
	row := func(content string) string {
		return surface.Width(width).Render(fitStyled(content, width))
	}

	glyph := lipgloss.NewStyle().Bold(true).Foreground(p.State(generated.StateNeedsYou)).Background(p.SurfaceAlt()).Render(generated.StateNeedsYou.Token().Glyph)
	if chat.Lifecycle == protocol.AgentChatStarting {
		glyph = lipgloss.NewStyle().Foreground(p.AgentStatusWorking()).Background(p.SurfaceAlt()).Render(m.agentSpinner())
	}
	lines := []string{row(glyph + surface.Render(" ") + headline.Render(chat.LifecycleNotice.Headline))}
	indent := surface.Render(gap(spaceXL))
	wrapWidth := max(width-lipgloss.Width(indent)-noticeInset.cols(), 1)
	appendWrapped := func(text string, style lipgloss.Style) bool {
		for _, part := range strings.Split(ansi.Wrap(text, wrapWidth, ""), "\n") {
			if len(lines) >= budget {
				return false
			}
			lines = append(lines, row(indent+style.Render(part)))
		}
		return true
	}
	if chat.Lifecycle == protocol.AgentChatFailed && chat.LifecycleReason != "" &&
		!appendWrapped(chat.LifecycleReason, secondary) {
		return lines
	}
	if remedy := chat.LifecycleRemedy; chat.Lifecycle == protocol.AgentChatFailed &&
		remedy.Kind != protocol.AgentStartRemedyNone {
		if len(lines) >= budget {
			return lines
		}
		button := lipgloss.NewStyle().Bold(true).Foreground(p.SelectionText()).Background(p.AgentStatusNeedsYou()).Padding(padding(spaceHairline, spaceSM)).Render(remedy.Label)
		action := m.zones.Mark(agentStartRemedyZoneID(remedy.Kind), button)
		if remedy.KeyHint != "" {
			action += surface.Render(" ") + muted.Render(remedy.KeyHint)
		}
		lines = append(lines, row(indent+action))
	}
	if note := chat.LifecycleNotice.Note; note != "" {
		appendWrapped(note, muted)
	}
	return lines
}

func agentMainColumnBudgets(chat protocol.AgentChat, composerRows int, budget int) (composerHeight int, statusHeight int, contentBudget int, messageBudget int) {
	composerHeight = min(composerRows, max(budget, 0))
	transcriptBudget := max(budget-composerHeight, 0)
	if transcriptBudget >= 4 {
		statusHeight = 1
	}
	contentBudget = max(transcriptBudget-statusHeight, 0)
	chromeRows := 1
	if chat.Pending != "" {
		chromeRows++
	}
	messageBudget = max(contentBudget-chromeRows, 0)
	return composerHeight, statusHeight, contentBudget, messageBudget
}

func (m Model) agentTranscriptPageSize() int {
	chat, ok := m.agentChat()
	if !ok {
		return 1
	}
	body := m.parentAgentBody()
	limit := body.Height
	mainWidth := max(body.Width-2, 1)
	mainBudget := max(limit-agentPanelHeaderRows(limit), 0)
	composerRows := agentComposerAllocation(chat, mainWidth, m.agentComposerBudget(chat, mainBudget)).height
	available := mainBudget - composerRows - m.queueViewport.box.Height
	note := m.questionQueueNote(chat.Question, mainWidth, available)
	available -= len(note)
	if chat.Lifecycle != protocol.AgentChatConversation {
		transcriptBudget := mainBudget - composerRows
		notice := m.renderAgentLifecycleNotice(chat, mainWidth, transcriptBudget)
		return max(transcriptBudget-len(notice), 1)
	}
	card := m.layoutQuestion(chat.Question, mainWidth, available)
	_, _, _, messageBudget := agentMainColumnBudgets(chat, composerRows, mainBudget-m.queueViewport.box.Height-len(card.rows)-len(note))
	return max(messageBudget, 1)
}

func (m Model) renderAgentBlankLine(width int) string {
	p := m.palette()
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(strings.Repeat(" ", max(width, 1)))
}

// The leading edge of a turn is one column down every row of it, filled with its speaker's colour, so each message
// and each reply reads as its own box. It is a coloured cell rather than a glyph, so copied text carries no edge.

// agentTurnBodyWidth is the width a message draws in once its turn edge takes the first column.
func agentTurnBodyWidth(width int) int {
	return max(width-1, 1)
}

// agentTurnSpeaker is the colour role of the speaker a message belongs to: yours for what you sent, Minga's for its
// reply (prose, thinking, tool steps and approval cards), and none for system notes and usage.
func agentTurnSpeaker(message protocol.AgentChatMessage) (generated.ColorRole, bool) {
	switch message.Kind {
	case agentKindUser:
		return generated.ColorRoleYou, true
	case agentKindSystem, agentKindUsage:
		return 0, false
	default:
		return generated.ColorRoleMinga, true
	}
}

// withAgentTurnEdge prefixes each of a message's rows with its turn edge, in a pane width columns wide. A row that
// already fills the pane (a grapheme wider than the text column) keeps every column, so the edge yields to text.
func (m Model) withAgentTurnEdge(message protocol.AgentChatMessage, rows []string, width int) []string {
	if len(rows) == 0 {
		return rows
	}
	p := m.palette()
	edge := lipgloss.NewStyle().Background(p.AgentPanel()).Render(" ")
	if role, ok := agentTurnSpeaker(message); ok {
		edge = lipgloss.NewStyle().Background(p.Role(role)).Render(" ")
	}
	out := make([]string, len(rows))
	for index, row := range rows {
		if displayWidth(row) >= width {
			out[index] = row
			continue
		}
		out[index] = edge + row
	}
	return out
}

// renderAgentTranscriptSeparator is the blank row between conversation blocks:
// the calm transcript has no rules between messages.
func (m Model) renderAgentTranscriptSeparator(width int) string {
	return lipgloss.NewStyle().Background(m.editorBackground()).Width(width).Render("")
}

func (m Model) renderAgentTranscriptHeader(width int) string {
	p := m.palette()
	label := lipgloss.NewStyle().Bold(true).Foreground(p.Muted()).Background(p.AgentPanel()).Render(" Transcript ")
	rule := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Render(strings.Repeat("─", max(width-lipgloss.Width(label), 0)))
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(label+rule, width))
}

func (m Model) renderAgentEarlierMessagesHidden(width int) string {
	p := m.palette()
	label := " earlier messages hidden · open History "
	return lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Width(width).Align(lipgloss.Center).Render(fit(label, width))
}

func (m Model) renderAgentTranscriptSummary(chat protocol.AgentChat, width int) string {
	p := m.palette()
	var summary string
	if total, ok := m.agentMessageTotal(); ok {
		summary = pluralCount(total, "message")
	}
	if chat.ThinkingLevel != "" {
		if summary != "" {
			summary += " · "
		}
		summary += "thinking " + chat.ThinkingLevel
	}
	// A change made during a turn waits for the next model request; it is named
	// right after the level in use, so both read together.
	if chat.PendingModelChange != "" {
		if summary != "" {
			summary += " · "
		}
		summary += chat.PendingModelChange
	}
	if chat.ContextLabel != "" {
		if summary != "" {
			summary += " · "
		}
		summary += chat.ContextLabel
	}
	if chat.Title != "" && chat.ModelName != "" {
		provider, model := splitAgentModelName(chat.ModelName)
		if provider != "" {
			model = provider + " / " + model
		}
		if summary != "" {
			summary = model + " · " + summary
		} else {
			summary = model
		}
	}
	return lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Width(width).Render(fit(" "+summary, width))
}

func (m Model) renderAgentLandingState(width int) []string {
	p := m.palette()
	title := lipgloss.NewStyle().Bold(true).Foreground(p.Accent()).Background(p.AgentPanel()).Render("Minga is ready")
	subtitle := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Render("Ask in plain language, or start with a slash command.")
	section := lipgloss.NewStyle().Bold(true).Foreground(p.Muted()).Background(p.AgentPanel()).Render("Suggested next moves")
	return []string{
		m.renderAgentBlankLine(width),
		lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(gap(spaceXL)+title+gap(spaceXL)+subtitle, width)),
		m.renderAgentBlankLine(width),
		lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(gap(spaceXL)+section, width)),
		m.renderAgentSuggestionRow(width, "/explain", "Explain this file", "/tests", "Find failing tests"),
		m.renderAgentSuggestionRow(width, "/review", "Review changes", "/edit", "Edit current buffer"),
		m.renderAgentSuggestionRow(width, "/run", "Run a command", "/plan", "Draft a plan"),
	}
}

func (m Model) renderAgentSuggestionRow(width int, leftCommand string, leftLabel string, rightCommand string, rightLabel string) string {
	p := m.palette()
	columnWidth := max((width-6)/2, 12)
	left := m.renderAgentSuggestionAction(leftCommand, leftLabel, columnWidth)
	right := m.renderAgentSuggestionAction(rightCommand, rightLabel, columnWidth)
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(gap(spaceXL)+left+gap(spaceXL)+right, width))
}

func (m Model) renderAgentSuggestionAction(command string, label string, width int) string {
	p := m.palette()
	cmd := lipgloss.NewStyle().Bold(true).Foreground(p.Accent()).Background(p.AgentPanel()).Render(command)
	text := lipgloss.NewStyle().Foreground(p.AgentText()).Background(p.AgentPanel()).Render(gap(spaceXS) + firstCompactLine(label, max(width-lipgloss.Width(command)-spaceXS.cols(), 4)))
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(cmd+text, width))
}

// renderAgentPaneLabel draws the conversation's header in the label row the BEAM
// reserved above its pane, using the ADR-0009 state glyph, "Minga", and goal title
// on the same surface as a file pane's label.
func (m Model) renderAgentPaneLabel(chat protocol.AgentChat, width int) string {
	focused := chat.PaneLabel == protocol.PaneLabelFocused
	palette := m.palette()
	bg := m.windowLabelSurface(focused)
	fill := lipgloss.NewStyle().Background(bg)
	if width <= 2 {
		return fill.Width(max(width, 0)).Render("")
	}
	base := textBody.style(palette).Background(bg)
	muted := palette.slotOr(byte(generated.ColorRoleTextMuted), themeTabInactiveFG)
	nameStyle := base.Foreground(muted)
	if focused {
		nameStyle = base.Bold(true).Foreground(palette.slotOr(byte(generated.ColorRoleText), themeEditorFG))
	}
	mark := ""
	if state, ok := generated.SpineStateForAgentStatus(chat.Status); ok {
		token := state.Token()
		mark = base.Foreground(palette.Role(token.Role)).Render(token.Glyph) + base.Render(gap(spaceSM))
	}
	title := ""
	if chat.Title != "" {
		title = base.Foreground(muted).Render(gap(windowLabelGap) + sanitizeTerminalText(chat.Title))
	}
	inset := fill.Render(" ")
	body := fitStyled(mark+nameStyle.Render("Minga")+title, width-2)
	return fill.Width(width).Render(fitStyled(inset+body+inset, width))
}

func (m Model) renderAgentHeader(chat protocol.AgentChat, width int) string {
	return m.renderAgentHeaderOn(chat, width, m.palette().AgentHeader())
}

func (m Model) renderAgentHeaderOn(chat protocol.AgentChat, width int, headerBG color.Color) string {
	p := m.palette()
	headerFG := p.AgentHeaderText()
	base := lipgloss.NewStyle().Foreground(headerFG).Background(headerBG).Width(width)
	provider, modelName := splitAgentModelName(chat.ModelName)
	modelName = nonEmpty(modelName, "no model")
	// The model pill reads the model and its thinking level in one label, "Sonnet 5 · Low"; a terminal has no hover,
	// so the provider stays beside it where the header is wide enough. Clicking it opens the model list.
	if chat.ModelPill != "" {
		modelName = chat.ModelPill + " ▾"
	}

	icon := lipgloss.NewStyle().Bold(true).Foreground(headerFG).Background(headerBG).Render(agentHeaderIcon())
	label := lipgloss.NewStyle().Bold(true).Foreground(headerFG).Background(headerBG).Render(" " + nonEmpty(chat.Title, "Agent"))
	model := lipgloss.NewStyle().Foreground(headerFG).Background(headerBG).Render(modelName)
	muted := lipgloss.NewStyle().Foreground(p.Muted()).Background(headerBG)

	title := icon + label
	if state, ok := generated.SpineStateForAgentStatus(chat.Status); ok && chat.Title != "" {
		token := state.Token()
		title = lipgloss.NewStyle().Foreground(p.Role(token.Role)).Background(headerBG).Render(token.Glyph+" "+token.Word) + label
	}
	identity := model
	if provider != "" && width >= 52 {
		identity = muted.Render(provider) + muted.Render(" / ") + model
	}
	if chat.Title == "" && width < 34 {
		title = icon
	}

	right := ""
	if chat.ThinkingLevel != "" && chat.ModelPill == "" && width >= 56 {
		right = muted.Render("◌ " + chat.ThinkingLevel)
	}
	helpLabel := "[Help]"
	if width < 10 {
		helpLabel = "Help"
	}
	if width < len(helpLabel) {
		helpLabel = "?"
	}
	help := m.zones.Mark(zoneIDAgentHeaderHelp, muted.Render(helpLabel))
	if width >= 34 {
		history := m.zones.Mark(zoneIDAgentHistory, muted.Render("[History]"))
		help = history + " " + help
	}
	prefix := title + muted.Render(gap(spaceXL))
	const tasksLabel = "[Tasks]"
	if width >= 50 && lipgloss.Width(prefix+identity+right+help)+len(tasksLabel)+3 <= width {
		tasks := m.zones.Mark(zoneIDAgentChecklist, muted.Render(tasksLabel))
		help = tasks + " " + help
	}
	const queueLabel = "[Queue]"
	if width >= 44 && lipgloss.Width(prefix+identity+right+help)+len(queueLabel)+3 <= width {
		queue := m.zones.Mark(zoneIDAgentQueue, muted.Render(queueLabel))
		help += " " + queue
	}
	closeControl := m.zones.Mark(zoneIDConversationClose, muted.Render("×"))
	if lipgloss.Width(help+" "+closeControl) > width {
		return base.Render(help)
	}
	help = help + " " + closeControl
	helpWidth := lipgloss.Width(help)
	if width <= helpWidth {
		return base.Render(help)
	}
	rightBudget := max(width-helpWidth-1, 0)
	right = fitStyled(right, min(lipgloss.Width(right), rightBudget))
	leftBudget := max(width-lipgloss.Width(right)-helpWidth-2, 0)
	if leftBudget == 0 {
		prefix = ""
	} else {
		prefix = clipWithEllipsis(prefix, leftBudget)
	}
	identityBudget := max(leftBudget-lipgloss.Width(prefix), 0)
	identity = lipgloss.NewStyle().Inline(true).MaxWidth(identityBudget).Render(identity)
	if identityBudget == 0 {
		identity = ""
	}
	left := prefix + m.zones.Mark(zoneIDAgentModel, identity)
	helpGap := muted.Render(gap(spaceXS))
	spacer := muted.Render(strings.Repeat(" ", max(width-lipgloss.Width(left)-lipgloss.Width(right)-helpWidth-lipgloss.Width(helpGap), 0)))
	return base.Render(fitStyled(left+spacer+right+helpGap+help, width))
}

func agentHeaderIcon() string {
	return "󰚩"
}

func splitAgentModelName(value string) (string, string) {
	parts := strings.SplitN(strings.TrimSpace(value), ":", 2)
	if len(parts) == 2 {
		return parts[0], parts[1]
	}
	return "", strings.TrimSpace(value)
}

func nonEmpty(value string, fallback string) string {
	if strings.TrimSpace(value) == "" {
		return fallback
	}
	return value
}

func (m Model) agentSpinner() string {
	return m.agent.spinner()
}

// agentStatusNeedsYou is the wire status of a failed start waiting for the user's action.
const agentStatusNeedsYou = 6

func agentHasActiveTurn(status byte) bool {
	switch status {
	case 1, 2, 5:
		return true
	default:
		return false
	}
}

func (m Model) renderAgentNotice(label string, text string, width int) string {
	p := m.palette()
	labelStyle := lipgloss.NewStyle().Bold(true).Foreground(p.Warning()).Background(p.SurfaceAlt())
	textStyle := lipgloss.NewStyle().Foreground(p.Text()).Background(p.SurfaceAlt())
	line := labelStyle.Render(label) + textStyle.Render(gap(spaceXL)+text)
	return lipgloss.NewStyle().Background(p.SurfaceAlt()).Width(width).Render(fitStyled(line, width))
}

// renderAgentResidentTranscript renders the visible transcript window from the
// resident store, applying any queued local scroll same-frame (#2654). Pinned
// follows the bottom; unpinned holds a message-slot + row anchor so a streaming append
// does not move the reading position. It mutates the shared *transcript pointer
// (clamp + pin edge), which persists through the value-receiver render chain.
func (m Model) renderAgentResidentTranscript(budget int, width int) []string {
	t := m.transcript
	if t == nil || m.transcriptRenderer == nil {
		return nil
	}
	return m.transcriptRenderer.render(m, t, budget, width)
}

// agentTranscriptAllLines renders every message top-to-bottom with a separator
// between messages. It is the full line layout the unpinned (scrolled-up) window
// slices; the pinned path uses the cheaper bottom-bounded agentTranscriptTail.
func (m Model) agentTranscriptAllLines(messages []protocol.AgentChatMessage, width int) []string {
	lines := make([]string, 0, len(messages)*2)
	var previous *protocol.AgentChatMessage
	for index := range messages {
		msg := messages[index]
		body := width
		if width >= agentTurnEdgeMinWidth {
			body = agentTurnBodyWidth(width)
		}
		block := m.renderAgentMessage(msg, body)
		if live := agentThinkingLive(msg, index == len(messages)-1, m.agentTurnActive()); live {
			block = m.renderAgentThinkingMessage(msg, body, live)
		}
		if len(block) == 0 {
			continue
		}
		if previous != nil {
			for range agentTranscriptGapRows(*previous, msg) {
				lines = append(lines, m.renderAgentTranscriptSeparator(width))
			}
		}
		if body != width {
			block = m.withAgentTurnEdge(msg, block, width)
		}
		lines = append(lines, block...)
		previous = &messages[index]
	}
	return lines
}

func (m Model) renderAgentMessage(msg protocol.AgentChatMessage, width int) []string {
	switch msg.Kind {
	case agentKindUser, agentKindSentNow:
		return m.renderAgentUserMessage(msg, width)
	case agentKindAssistant, agentKindStyled, agentKindAssistantMarkdown:
		return m.renderAgentAssistantMessage(msg, width)
	case agentKindThinking:
		return m.renderAgentThinkingMessage(msg, width, false)
	case agentKindTool, agentKindStyledTool:
		return m.renderAgentToolMessage(msg, width)
	case agentKindApprovalTool:
		return m.renderAgentApprovalMessage(msg, width)
	case agentKindSystem:
		return m.renderAgentSystemMessage(msg, width)
	case agentKindUsage:
		return []string{m.renderAgentUsageMessage(msg, width)}
	default:
		return m.renderAgentAssistantMessage(protocol.AgentChatMessage{Text: msg.Text}, width)
	}
}

func (m Model) renderAgentSystemMessage(msg protocol.AgentChatMessage, width int) []string {
	p := m.palette()
	marker, label, attention := agentSystemLabel(msg)
	markerColor := p.Accent()
	textColor := p.Muted()
	if attention {
		markerColor = p.Diagnostic(0)
		textColor = p.AgentText()
	}
	markerText := lipgloss.NewStyle().Bold(true).Foreground(markerColor).Background(p.AgentPanel()).Render(marker)
	labelText := lipgloss.NewStyle().Bold(true).Foreground(markerColor).Background(p.AgentPanel()).Render(" " + label)
	lead := gap(agentTranscriptInset) + markerText + labelText
	base := lipgloss.NewStyle().Background(p.AgentPanel())
	bodyStyle := base.Foreground(textColor)
	lines, separate := agentSystemBodyLines(msg, width)
	out := make([]string, 0, len(lines)+boolInt(separate))
	indent := strings.Repeat(" ", displayWidth(lead)) + gap(spaceXL)
	if separate {
		out = append(out, fitAgentTranscriptRow(clipWithEllipsis(lead, width), width, base))
		indent = gap(agentTranscriptBodyIndent)
	}
	for index, text := range lines {
		head := indent
		if index == 0 && !separate {
			head = lead + gap(spaceXL)
		}
		out = append(out, fitAgentTranscriptRow(head+bodyStyle.Render(text), width, base))
	}
	return out
}

// agentSystemLabel names a system row: a plain note, or one that needs the user's attention.
func agentSystemLabel(msg protocol.AgentChatMessage) (marker, label string, attention bool) {
	text := strings.ToLower(msg.Text)
	if msg.Status == 1 || strings.Contains(text, "error") || strings.Contains(text, "couldn't authenticate") {
		return "!", "Needs attention", true
	}
	return "i", "System", false
}

// Keep a system message beside its label when there is room. In a compact
// transcript the label gets its own row, rather than clipping narrow continuations.
func agentSystemBodyLines(msg protocol.AgentChatMessage, width int) ([]string, bool) {
	marker, label, _ := agentSystemLabel(msg)
	lead := gap(agentTranscriptInset) + marker + " " + label + gap(spaceXL)
	room := width - displayWidth(lead) - agentTranscriptInset.cols()
	separate := room < 8 || room < width/2
	if separate {
		room = width - agentTranscriptBodyIndent.cols() - agentTranscriptInset.cols()
	}
	text := strings.Join(strings.Fields(msg.Text), " ")
	return agentWrappedText(text, max(room, 1)), separate
}

func (m Model) renderAgentUserMessage(msg protocol.AgentChatMessage, width int) []string {
	rows, lead := agentPlainProseRows(msg, width)
	return m.renderAgentPlainProseRows(msg.Kind, rows, lead, width, 0, len(rows)+1)
}

func (m Model) renderAgentAssistantMessage(msg protocol.AgentChatMessage, width int) []string {
	if agentMessageHasStyledProse(msg) {
		height, layout := measureAgentMessage(msg, width)
		return m.renderAgentRichAssistantRows(msg, layout, width, 0, height)
	}

	rows, lead := agentPlainProseRows(msg, width)
	return m.renderAgentPlainProseRows(msg.Kind, rows, lead, width, 0, len(rows)+1)
}

func (m Model) renderAgentMarkdownBlock(block protocol.AgentMarkdownBlock, width int) []string {
	p := m.palette()
	switch block.Kind {
	case 0x05:
		surface := p.AgentPanel()
		rule := lipgloss.NewStyle().Foreground(p.Muted()).Background(surface).Render(gap(agentTranscriptInset) + strings.Repeat("─", max(width-2*agentTranscriptInset.cols(), 1)))
		return []string{lipgloss.NewStyle().Background(surface).Width(width).Render(fitStyled(rule, width))}
	case 0x06:
		return []string{lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render("")}
	default:
		return nil
	}
}

func (m Model) renderAgentCodeCardLine(line protocol.AgentStyledLine, width int) string {
	if len(line) == 0 {
		return strings.Repeat(" ", width)
	}
	rendered := m.renderAgentStyledLine(line, width)
	return fitStyled(rendered, width)
}

func (m Model) renderAgentStyledLine(line protocol.AgentStyledLine, width int) string {
	p := m.palette()
	if len(line) == 0 {
		return strings.Repeat(" ", width)
	}
	isCode := agentStyledLineIsAllCode(line)
	remaining := width
	truncated := false
	var rendered strings.Builder
	for index, run := range line {
		if remaining <= 0 {
			truncated = true
			break
		}
		text := run.Text
		if displayWidth(text) > remaining {
			truncated = true
			text = fit(text, remaining)
		}
		part := agentStyledRunStyle(run, p.AgentPanel()).Render(text)
		rendered.WriteString(part)
		remaining -= lipgloss.Width(part)
		if remaining <= 0 && index < len(line)-1 {
			truncated = true
			break
		}
	}
	if isCode && truncated {
		marker := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Render("›")
		if width <= 1 {
			return marker
		}
		return fitStyled(rendered.String(), width-1) + marker
	}
	return fitStyled(rendered.String(), width)
}

func agentStyledRunStyle(run protocol.AgentStyledRun, background color.Color) lipgloss.Style {
	style := lipgloss.NewStyle().Background(background).ColorWhitespace(true)
	if run.FG != 0 {
		style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", run.FG&0xFFFFFF)))
	}
	if run.BG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", run.BG&0xFFFFFF)))
	}
	if run.Bold() {
		style = style.Bold(true)
	}
	if run.Italic() {
		style = style.Italic(true)
	}
	if run.Underline() || run.URL != "" {
		style = style.Underline(true)
	}
	return style
}

func agentStyledLineIsAllCode(line protocol.AgentStyledLine) bool {
	hasCodeRun := false
	for _, run := range line {
		if run.Text == "" {
			continue
		}
		hasCodeRun = true
		if !run.Code() {
			return false
		}
	}
	return hasCodeRun
}

// agentThinkingLive reports whether a thought is still being written: it is open, it is the newest message, and a turn is running. The macOS conversation uses the same rule (AgentChatView's thinking row).
func agentThinkingLive(msg protocol.AgentChatMessage, newest bool, turnActive bool) bool {
	return msg.Kind == agentKindThinking && !msg.Collapsed && newest && turnActive
}

// agentTurnActive reports whether the visible conversation is running a turn.
func (m Model) agentTurnActive() bool {
	chat, _ := m.agentChat()
	return agentHasActiveTurn(chat.Status)
}

// renderAgentThinkingMessage draws a live thought as "Thinking…" over its newest lines. When the answer starts the BEAM folds it to one "▸ Thought" row, and a thought the user opens again shows its whole text under "▾ Thought".
func (m Model) renderAgentThinkingMessage(msg protocol.AgentChatMessage, width int, live bool) []string {
	p := m.palette()
	marker, label := "▾", " Thought"
	switch {
	case msg.Collapsed:
		marker = "▸"
	case live:
		marker, label = m.agentSpinner(), " Thinking…"
	}
	// Pulse the rail between two dim shades while thinking is live.
	railColor := p.PopupBorder()
	if live && m.agent.animationFrame/3%2 == 0 {
		railColor = p.Muted()
	}
	rail := lipgloss.NewStyle().Foreground(railColor).Background(p.AgentPanel()).Render(agentProseRail)
	markerStyle := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Bold(true)
	labelStyle := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Italic(true)
	bodyStyle := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel())
	header := rail + markerStyle.Render(marker) + labelStyle.Render(label)
	lines := []string{lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(header, width))}
	for _, bodyLine := range agentThinkingBodyRows(msg, width, live) {
		line := rail + bodyStyle.Render(bodyLine)
		lines = append(lines, lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(line, width)))
	}
	return lines
}

// agentThinkingBodyRows are the text rows under a thought's header: none when folded, the newest lines while live, and the whole text, wrapped, when the user opens a finished thought.
func agentThinkingBodyRows(msg protocol.AgentChatMessage, width int, live bool) []string {
	if msg.Collapsed {
		return nil
	}
	text := msg.Text
	if text == "" {
		text = "working through the request"
	}
	textWidth := agentTranscriptTextWidth(width, agentProseRail)
	if live {
		return lastCompactTextLines(text, textWidth, agentThinkingLiveLines)
	}
	var rows []string
	for _, raw := range strings.Split(strings.TrimSpace(text), "\n") {
		if raw = strings.Join(strings.Fields(raw), " "); raw != "" {
			rows = append(rows, agentWrappedText(raw, textWidth)...)
		}
	}
	return rows
}

// renderAgentToolMessage draws a tool call as one calm line: the state's glyph in
// its colour role and the sentence the BEAM wrote ("Read native.ex"). Folder
// recovery wraps the reason and offers an action even when the tool is collapsed.
func (m Model) renderAgentToolMessage(msg protocol.AgentChatMessage, width int) []string {
	p := m.palette()
	surface := p.AgentPanel()
	glyph, glyphColor := m.agentToolStepMark(msg)
	mark := lipgloss.NewStyle().Foreground(glyphColor).Background(surface).Render(gap(agentTranscriptInset) + glyph)
	lead := mark + gap(spaceXS)
	var lines []string
	if msg.FolderRecovery != nil {
		lines = m.renderAgentFolderRecovery(msg, lead, width)
	} else if msg.SourceLink != nil {
		lines = []string{m.renderAgentSourceStep(msg, lead, width)}
	} else {
		base := lipgloss.NewStyle().Background(surface)
		body := base.Foreground(p.AgentText())
		duration := ""
		if msg.Status != 0 {
			duration = agentToolDurationLabel(msg.DurationMS)
		}
		for index, text := range agentToolStepRows(msg, width) {
			head := lead
			if index != 0 {
				head = strings.Repeat(" ", displayWidth(lead))
			}
			row := head + body.Render(text)
			// A finished call says how long it took at the end of its row, when the row has room.
			if index == 0 && duration != "" {
				room := width - agentTranscriptInset.cols() - displayWidth(head) - displayWidth(text) - displayWidth(duration)
				if room >= 2 {
					row += base.Render(strings.Repeat(" ", room)) + base.Foreground(p.Muted()).Render(duration)
				}
			}
			lines = append(lines, fitAgentTranscriptRow(row, width, base))
		}
	}

	if agentToolOffersRetainedOutput(msg) {
		labelText := "[Read retained output]"
		indentWidth := lipgloss.Width(lead)
		if width-indentWidth < displayWidth(labelText) {
			labelText = "[Read output]"
		}
		if width-indentWidth < displayWidth(labelText) {
			labelText = "[Output]"
		}
		if width-indentWidth < displayWidth(labelText) {
			// Keep an exact hit target even when the normal transcript inset
			// leaves too little room for the compact action.
			indentWidth = 0
		}
		reader := lipgloss.NewStyle().Foreground(p.AgentText()).Background(surface)
		label := reader.Render(labelText)
		used := indentWidth + displayWidth(labelText)
		if width >= used && m.zones != nil {
			zone := fmt.Sprintf("%s%d:%x", zonePrefixAgentRetainedOutput, msg.ID, msg.RetainedOutputOffer)
			label = m.zones.markCachedTranscriptControl(zone, label)
		}
		hint := gap(spaceXL) + "Ctrl+Alt+O reads latest"
		if m.retainedOutputKeyHint() && width-used >= displayWidth(hint) {
			label += reader.Render(hint)
		}
		indent := strings.Repeat(" ", indentWidth)
		lines = append(lines, lipgloss.NewStyle().Background(surface).Width(width).Render(fitStyled(indent+label, width)))
	}
	if !msg.Collapsed {
		if len(msg.PreviewLines) > 0 {
			lines = append(lines, m.renderAgentToolPreviewLines(msg.PreviewKind, msg.PreviewLines, width, glyphColor)...)
		}
		if hasAgentToolResult(msg) {
			lines = append(lines, m.renderAgentToolResultLines(agentToolPresentationFor(msg.Name).ResultLabel, msg, width, glyphColor)...)
		}
	}
	return lines
}

// The offer marks only the filename cells that fit on the tool's step line,
// never the verb or the padding. No terminal hyperlink leaves the application.
func (m Model) renderAgentSourceStep(msg protocol.AgentChatMessage, lead string, width int) string {
	p := m.palette()
	style := lipgloss.NewStyle().Foreground(p.AgentText()).Background(p.AgentPanel())
	available := max(width-lipgloss.Width(lead)-agentTranscriptInset.cols(), 0)
	step := ansi.Truncate(sanitizeTerminalText(msg.Step), available, "")
	row := lead + style.Render(step)
	remaining := available - lipgloss.Width(step) - spaceXS.cols()
	if remaining > 0 {
		label := ansi.Truncate(sanitizeTerminalText(msg.SourceLink.Label), remaining, "")
		if lipgloss.Width(label) > 0 {
			link := style.Underline(true).Render(label)
			if m.zones != nil && msg.ID != 0 && msg.SourceLink.Offer != ([16]byte{}) {
				zone := fmt.Sprintf("%s%d:%x", zonePrefixAgentSourceLink, msg.ID, msg.SourceLink.Offer)
				link = m.zones.markCachedTranscriptControl(zone, link)
			}
			row += gap(spaceXS) + link
		}
	}
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(row, width))
}

type agentFolderRecoveryLayout struct {
	reason, label, hint        string
	reasonIndent, actionIndent int
}

func layoutAgentFolderRecovery(msg protocol.AgentChatMessage, width int) agentFolderRecoveryLayout {
	recovery := msg.FolderRecovery
	reason := strings.Join(strings.Fields(sanitizeTerminalText(agentToolStepText(msg))), " ")
	label := strings.TrimSpace(sanitizeTerminalText(recovery.Label))
	hint := strings.TrimSpace(sanitizeTerminalText(recovery.KeyHint))
	reasonIndent := min(agentProseRailWidth, max(width-1, 0))
	labelWidth := displayWidth(label)
	actionIndent := min(reasonIndent, max(width-labelWidth, 0))
	if hint != "" && actionIndent+labelWidth+spaceXL.cols()+displayWidth(hint) > width {
		hint = ""
	}
	return agentFolderRecoveryLayout{
		reason:       ansi.Wrap(reason, max(width-reasonIndent-agentTranscriptInset.cols(), 1), ""),
		label:        ansi.Wrap(label, max(width-actionIndent, 1), ""),
		hint:         hint,
		reasonIndent: reasonIndent,
		actionIndent: actionIndent,
	}
}

func (l agentFolderRecoveryLayout) rows() int {
	return 2 + strings.Count(l.reason, "\n") + strings.Count(l.label, "\n")
}

func (m Model) renderAgentFolderRecovery(msg protocol.AgentChatMessage, lead string, width int) []string {
	layout := layoutAgentFolderRecovery(msg, width)
	p := m.palette()
	base := lipgloss.NewStyle().Background(p.AgentPanel())
	text := base.Foreground(p.AgentText())
	row := base.Width(width)
	lines := make([]string, 0, layout.rows())
	indent := strings.Repeat(" ", layout.reasonIndent)
	head := indent
	if lipgloss.Width(lead) <= layout.reasonIndent {
		head = fitStyled(lead, layout.reasonIndent)
	}
	for reason := range strings.SplitSeq(layout.reason, "\n") {
		lines = append(lines, row.Render(fitStyled(head+text.Render(reason), width)))
		head = indent
	}
	indent = strings.Repeat(" ", layout.actionIndent)
	action := text.Underline(true)
	keyHint := base.Foreground(p.Muted())
	for index, part := range strings.Split(layout.label, "\n") {
		// The mark surrounds only the drawn label cells, not its indent or hint.
		label := ansi.TruncateWc(part, width-layout.actionIndent, "")
		label = action.Render(label)
		if m.zones != nil && label != "" {
			zone := fmt.Sprintf("%s%d:%d:%x", zonePrefixAgentFolderRecovery, index, msg.ID, msg.FolderRecovery.Offer)
			label = m.zones.markCachedTranscriptControl(zone, label)
		}
		if layout.hint != "" {
			label += keyHint.Render(gap(spaceXL) + layout.hint)
		}
		lines = append(lines, row.Render(fitStyled(indent+label, width)))
	}
	return lines
}

// agentToolStepMark is the glyph and colour of the step's state, from the shared
// state tokens. A running call turns the spinner, as agentMessageAnimated
// expects; a missing state byte draws the working glyph without inventing one.
func (m Model) agentToolStepMark(msg protocol.AgentChatMessage) (string, color.Color) {
	p := m.palette()
	state, ok := generated.SpineStateFromWire(msg.State)
	if !ok {
		state = generated.StateWorking
	}
	token := state.Token()
	glyph := token.Glyph
	if msg.Status == 0 {
		glyph = m.agentSpinner()
	}
	return glyph, p.Role(token.Role)
}

// agentToolStepText is the BEAM's sentence, or the tool's name and arguments for
// a BEAM that sent none.
func agentToolStepText(msg protocol.AgentChatMessage) string {
	if msg.Step != "" {
		return msg.Step
	}
	return nonEmpty(msg.Summary, msg.Name)
}

// A step is one sentence, not necessarily one screen row. Preserve the
// interrupted operation's full name when the conversation split is narrow.
// agentToolDurationLabel is how long a finished call took: "0.1 s", "3.4 s", "12 s" or "2 min 5 s"; empty for no
// measured time. It matches the macOS row.
func agentToolDurationLabel(milliseconds uint32) string {
	if milliseconds == 0 {
		return ""
	}
	seconds := float64(milliseconds) / 1000
	if seconds < 10 {
		if seconds < 0.1 {
			seconds = 0.1
		}
		return fmt.Sprintf("%.1f s", seconds)
	}
	whole := int(seconds + 0.5)
	switch {
	case whole < 60:
		return fmt.Sprintf("%d s", whole)
	case whole%60 == 0:
		return fmt.Sprintf("%d min", whole/60)
	default:
		return fmt.Sprintf("%d min %d s", whole/60, whole%60)
	}
}

func agentToolStepRows(msg protocol.AgentChatMessage, width int) []string {
	label := strings.Join(strings.Fields(agentToolStepText(msg)), " ")
	room := max(width-agentProseRailWidth-agentTranscriptInset.cols(), 1)
	return agentWrappedText(label, room)
}

type agentToolPresentation struct {
	Icon         string
	Title        string
	SummaryLabel string
	ResultLabel  string
}

func agentToolPresentationFor(name string) agentToolPresentation {
	switch strings.TrimSpace(name) {
	case "shell", "bash":
		return agentToolPresentation{Icon: "", Title: "Shell", SummaryLabel: "cmd", ResultLabel: "output"}
	case "read_file":
		return agentToolPresentation{Icon: "󰈙", Title: "Read", SummaryLabel: "path", ResultLabel: "content"}
	case "write_file":
		return agentToolPresentation{Icon: "󰈔", Title: "Write", SummaryLabel: "path", ResultLabel: "content"}
	case "edit_file", "multi_edit_file":
		return agentToolPresentation{Icon: "󰏫", Title: "Edit", SummaryLabel: "path", ResultLabel: "diff"}
	case "apply_diff":
		return agentToolPresentation{Icon: "", Title: "Diff", SummaryLabel: "patch", ResultLabel: "diff"}
	case "todo":
		return agentToolPresentation{Icon: "✓", Title: "Todo", SummaryLabel: "task", ResultLabel: "state"}
	case "subagent":
		return agentToolPresentation{Icon: "◇", Title: "Subagent", SummaryLabel: "task", ResultLabel: "report"}
	case "lsp_diagnostics", "lsp_definition", "lsp_references", "lsp_hover", "lsp_rename", "lsp_code_actions", "lsp_workspace_symbols", "lsp_document_symbols":
		return agentToolPresentation{Icon: "λ", Title: "LSP", SummaryLabel: "query", ResultLabel: "result"}
	case "git", "git_stage", "git_commit":
		return agentToolPresentation{Icon: "", Title: "Git", SummaryLabel: "op", ResultLabel: "result"}
	default:
		return agentToolPresentation{Icon: "●", Title: "Tool", SummaryLabel: "args", ResultLabel: "result"}
	}
}

func agentToolIsError(msg protocol.AgentChatMessage) bool {
	switch msg.Status {
	case 0, 1, 3, 4:
		return false
	case 2, 5:
		return true
	default:
		return msg.IsError
	}
}

func hasAgentToolResult(msg protocol.AgentChatMessage) bool {
	return strings.TrimSpace(msg.Result) != "" || len(msg.StyledLines) > 0
}

func agentToolOffersRetainedOutput(msg protocol.AgentChatMessage) bool {
	return msg.ID != 0 && msg.RetainedOutputOffer != [16]byte{}
}

func (m Model) renderAgentToolPreviewLines(kind byte, lines []string, width int, railColor color.Color) []string {
	label := approvalPreviewKindName(kind)
	return m.renderAgentToolPlainLines(label, lines, width, min(len(lines), 8), railColor)
}

func (m Model) renderAgentToolResultLines(label string, msg protocol.AgentChatMessage, width int, railColor color.Color) []string {
	if len(msg.StyledLines) > 0 {
		return m.renderAgentToolStyledLines(label, msg.StyledLines, width, agentToolExpandedLines, railColor)
	}
	return m.renderAgentToolTextLines(label, msg.Result, width, agentToolExpandedLines, railColor)
}

func (m Model) renderAgentToolTextLines(label string, text string, width int, limit int, railColor color.Color) []string {
	return m.renderAgentToolPlainLines(label, agentToolTextLines(text), width, limit, railColor)
}

func agentToolTextLines(text string) []string {
	text = strings.TrimRight(text, "\n")
	if text == "" {
		return nil
	}
	return strings.Split(text, "\n")
}

func (m Model) renderAgentToolPlainLines(label string, rawLines []string, width int, limit int, railColor color.Color) []string {
	if len(rawLines) == 0 || limit <= 0 {
		return nil
	}
	p := m.palette()
	out := make([]string, 0, min(len(rawLines), limit)+1)
	for index, raw := range rawLines[:min(len(rawLines), limit)] {
		out = append(out, m.renderAgentToolLine(label, raw, index == 0, width, agentToolLineColor(raw, p), railColor))
	}
	if len(rawLines) > limit {
		remaining := "… +" + pluralCount(len(rawLines)-limit, "line")
		out = append(out, m.renderAgentToolLine(label, remaining, false, width, p.Muted(), railColor))
	}
	return out
}

func (m Model) renderAgentToolStyledLines(label string, styledLines []protocol.AgentStyledLine, width int, limit int, railColor color.Color) []string {
	if len(styledLines) == 0 || limit <= 0 {
		return nil
	}
	p := m.palette()
	out := make([]string, 0, min(len(styledLines), limit)+1)
	for index, runs := range styledLines[:min(len(styledLines), limit)] {
		out = append(out, m.renderAgentToolStyledLine(label, runs, index == 0, width, railColor))
	}
	if len(styledLines) > limit {
		remaining := "… +" + pluralCount(len(styledLines)-limit, "line")
		out = append(out, m.renderAgentToolLine(label, remaining, false, width, p.Muted(), railColor))
	}
	return out
}

func (m Model) renderAgentToolStyledLine(label string, runs protocol.AgentStyledLine, showLabel bool, width int, railColor color.Color) string {
	p := m.palette()
	labelText := strings.Repeat(" ", len(label))
	if showLabel {
		labelText = label
	}
	rail := lipgloss.NewStyle().Foreground(railColor).Background(p.AgentPanel()).Render(agentToolRail)
	labelStyle := lipgloss.NewStyle().Bold(true).Foreground(p.Warning()).Background(p.AgentPanel())
	body := renderAgentStyledRuns(runs, p.Muted(), p.AgentPanel())
	line := rail + gap(spaceXL) + labelStyle.Render(labelText+":") + " " + body
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(line, width))
}

func renderAgentStyledRuns(runs protocol.AgentStyledLine, fallback color.Color, background color.Color) string {
	parts := make([]string, 0, len(runs))
	for _, run := range runs {
		style := lipgloss.NewStyle().Foreground(fallback).Background(background)
		if run.FG != 0 {
			style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", run.FG)))
		}
		if run.Flags&0x01 != 0 {
			style = style.Bold(true)
		}
		if run.Flags&0x02 != 0 {
			style = style.Italic(true)
		}
		parts = append(parts, style.Render(run.Text))
	}
	return strings.Join(parts, "")
}

func (m Model) renderAgentToolLine(label string, text string, showLabel bool, width int, textColor color.Color, railColor color.Color) string {
	p := m.palette()
	labelText := strings.Repeat(" ", len(label))
	if showLabel {
		labelText = label
	}
	rail := lipgloss.NewStyle().Foreground(railColor).Background(p.AgentPanel()).Render(agentToolRail)
	labelStyle := lipgloss.NewStyle().Bold(true).Foreground(p.Warning()).Background(p.AgentPanel())
	bodyStyle := lipgloss.NewStyle().Foreground(textColor).Background(p.AgentPanel())
	lead := rail + gap(spaceXL) + labelStyle.Render(labelText+":")
	body := fit(strings.TrimRight(text, "\r"), agentTranscriptTextWidth(width, lead+gap(spaceXS)))
	line := lead + bodyStyle.Render(gap(spaceXS)+body)
	return lipgloss.NewStyle().Background(p.AgentPanel()).Width(width).Render(fitStyled(line, width))
}

func agentToolLineColor(line string, p palette) color.Color {
	if strings.HasPrefix(line, "+") {
		return p.Diagnostic(3)
	}
	if strings.HasPrefix(line, "-") {
		return p.Diagnostic(0)
	}
	return p.Muted()
}

func (m Model) renderAgentApprovalMessage(msg protocol.AgentChatMessage, width int) []string {
	p := m.palette()
	outerBG := p.AgentPanel()
	innerBG := p.SurfaceAlt()
	border := lipgloss.NewStyle().Foreground(p.Warning()).Background(outerBG)
	innerWidth := max(width-2, 1)
	outerStyle := lipgloss.NewStyle().Background(outerBG).Width(width)

	// Top border
	top := border.Render("╭" + strings.Repeat("─", max(width-2, 0)) + "╮")

	// Header: the needs-you glyph and the question the BEAM wrote ("Write notes.txt?").
	// The frontend adds no words of its own and never shows the tool's raw name.
	glyph := lipgloss.NewStyle().Bold(true).Foreground(p.Warning()).Background(innerBG).Render(generated.StateNeedsYou.Token().Glyph)
	headlineBudget := max(innerWidth-lipgloss.Width(glyph)-spaceXS.cols()-2*approvalCardLead.cols(), 8)
	headline := lipgloss.NewStyle().Bold(true).Foreground(p.AgentText()).Background(innerBG).Render(gap(spaceXS) + firstCompactLine(msg.Summary, headlineBudget))
	headerContent := glyph + headline

	lines := []string{
		outerStyle.Render(fitStyled(top, width)),
		m.renderApprovalCardLine(headerContent, innerWidth, border, innerBG),
	}

	// Preview rows
	// A diff's added and removed lines are shaded across the card, the way the review shades them, so the change reads
	// at a glance.
	for _, row := range approvalPreviewRows(msg, approvalPreviewWidth(width)) {
		rowBG, ink := innerBG, p.Muted()
		if slot, ok := approvalDiffSlot(msg.PreviewKind, row); ok {
			rowBG, ink = p.blendSlots(themeEditorBG, slot, .15), p.AgentText()
		}
		preview := lipgloss.NewStyle().Foreground(ink).Background(rowBG).Width(max(innerWidth-2*approvalCardLead.cols(), 1)).Render(gap(spaceXL) + row)
		lines = append(lines, m.renderApprovalCardLine(preview, innerWidth, border, innerBG))
	}

	// What the call needs beyond the sandbox's defaults, and why, as the BEAM wrote it.
	for _, row := range approvalAccessRows(msg, approvalPreviewWidth(width)) {
		access := lipgloss.NewStyle().Foreground(p.AgentText()).Background(innerBG).Render(gap(spaceXL) + row)
		lines = append(lines, m.renderApprovalCardLine(access, innerWidth, border, innerBG))
	}

	// These are backend shortcuts, not local composer bindings. Mouse controls
	// echo the immutable target captured in this message's rendered zone.
	for _, actions := range m.renderAgentApprovalActions(msg, approvalActionWidth(width), innerBG) {
		lines = append(lines, m.renderApprovalCardLine(actions, innerWidth, border, innerBG))
	}

	// Bottom border
	bottom := border.Render("╰" + strings.Repeat("─", max(width-2, 0)) + "╯")
	lines = append(lines, outerStyle.Render(fitStyled(bottom, width)))

	return lines
}

// approvalPreviewKindDiff is the preview kind of a file change.
const approvalPreviewKindDiff byte = 1

// approvalDiffSlot is the theme slot that shades a diff preview row: added lines, removed lines, or neither (context and
// file headers, and every row of a preview that is not a diff).
func approvalDiffSlot(kind byte, row string) (byte, bool) {
	switch {
	case kind != approvalPreviewKindDiff || strings.HasPrefix(row, "+++") || strings.HasPrefix(row, "---"):
		return 0, false
	case strings.HasPrefix(row, "+"):
		return themeGitAddedFG, true
	case strings.HasPrefix(row, "-"):
		return themeGitDeletedFG, true
	default:
		return 0, false
	}
}

// approvalCardLead is the inset inside an approval card's border, before its content and kept clear after it.
const approvalCardLead = spaceXS

// approvalPreviewKindCommand is the preview kind of a shell command.
const approvalPreviewKindCommand byte = 2

// approvalPreviewWidth is the width of a preview row's text inside an approval card of the given outer width.
func approvalPreviewWidth(width int) int {
	innerWidth := max(width-2, 1)
	return max(innerWidth-2*approvalCardLead.cols()-spaceXL.cols(), 8)
}

// approvalPreviewRows are the text rows under an approval card's question.
// A command is the decision itself: every line of it is drawn, wrapped to the card, so nothing you approve is cut off at the card's edge.
// The BEAM bounds the command's length and says so in a row of its own when it leaves part out.
// Every other kind is a sample of the change the question already names, so it shows its first two lines, cut to the card.
func approvalPreviewRows(msg protocol.AgentChatMessage, width int) []string {
	if msg.PreviewKind != approvalPreviewKindCommand {
		rows := make([]string, 0, 2)
		for _, line := range msg.PreviewLines[:min(len(msg.PreviewLines), 2)] {
			rows = append(rows, firstCompactLine(line, width))
		}
		return rows
	}
	var rows []string
	for _, line := range msg.PreviewLines {
		for _, part := range strings.Split(strings.ReplaceAll(line, "\r\n", "\n"), "\n") {
			part = sanitizeTerminalText(part)
			rows = append(rows, wrapText(part, width)...)
		}
	}
	return rows
}

// approvalAccessRows are the card's access lines, each wrapped to the card: they are part of what is approved, so none is cut.
func approvalAccessRows(msg protocol.AgentChatMessage, width int) []string {
	var rows []string
	for _, line := range msg.ApprovalAccessLines {
		rows = append(rows, wrapText(sanitizeTerminalText(line), width)...)
	}
	return rows
}

// approvalActionWidth is the width the action rows of an approval card of the given outer width may fill.
func approvalActionWidth(width int) int {
	return max(width-2, 1) - 1
}

// approvalActionRowCount is how many rows the card's controls take at the given outer width, with the key hint's
// row while the composer holds the keys.
func approvalActionRowCount(msg protocol.AgentChatMessage, width int) int {
	if msg.Status != 0 || !msg.ApprovalTarget.Valid() || len(msg.ApprovalActions) == 0 {
		return 1
	}
	keyed := msg.ApprovalKeyHint.Keys == ""
	return len(approvalActionRows(msg.ApprovalActions, approvalActionWidth(width), keyed)) + boolInt(!keyed)
}

func (m Model) renderApprovalCardLine(content string, innerWidth int, border lipgloss.Style, innerBG color.Color) string {
	body := lipgloss.NewStyle().Background(innerBG).Width(innerWidth).Render(fitStyled(gap(approvalCardLead)+content, innerWidth))
	return border.Render("│") + body + border.Render("│")
}

func approvalPreviewKindName(kind byte) string {
	switch kind {
	case 1:
		return "diff"
	case 2:
		return "command"
	case 3:
		return "target"
	default:
		return "args"
	}
}

func (m Model) renderAgentUsageMessage(msg protocol.AgentChatMessage, width int) string {
	p := m.palette()
	usage := msg.Usage
	text := gap(agentTranscriptInset) + fmt.Sprintf("◌ Usage · in %s · out %s", formatAgentTokens(usage.Input), formatAgentTokens(usage.Output))
	if usage.CostMicros > 0 {
		text += " · " + formatAgentCost(usage.CostMicros)
	}
	return lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Width(width).Render(fitStyled(clipWithEllipsis(text, width), width))
}

func formatAgentCost(micros uint32) string {
	amount := fmt.Sprintf("$%d.%06d", micros/1_000_000, micros%1_000_000)
	end := len(amount)
	for cents := end - 4; end > cents && amount[end-1] == '0'; end-- {
	}
	return amount[:end]
}

func agentPromptModeName(mode byte) string {
	switch mode {
	case 1:
		return "INSERT"
	case 2:
		return "VISUAL"
	case 3:
		return "COMMAND"
	case 4:
		return "OP"
	case 5:
		return "SEARCH"
	case 6:
		return "REPLACE"
	default:
		return "NORMAL"
	}
}

func agentComposerTitle(chat protocol.AgentChat) string {
	if chat.Status == 5 {
		return "Awaiting approval"
	}
	if chat.Pending != "" {
		return "Approval needed"
	}
	switch chat.Status {
	case 1, 2:
		return "Running..."
	case 3:
		return "Error"
	case 7:
		return generated.StateStopped.Token().Word
	default:
		return "Prompt"
	}
}

func (m Model) renderAgentEmptyState(width int) []string {
	p := m.palette()
	style := lipgloss.NewStyle().Foreground(p.Muted()).Background(p.AgentPanel()).Width(width)
	return []string{
		style.Render(fit(gap(spaceXL)+"Start an agent turn from this prompt, or use /help for slash commands.", width)),
		style.Render(fit(gap(spaceXL)+"Tool calls, approvals, thinking, and usage will appear here as structured cards.", width)),
	}
}

func compactTextLines(text string, width int, limit int) []string {
	text = strings.TrimSpace(text)
	if text == "" || limit <= 0 {
		return nil
	}
	rawLines := strings.Split(text, "\n")
	lines := make([]string, 0, min(len(rawLines), limit))
	for _, raw := range rawLines {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			continue
		}
		lines = append(lines, firstCompactLine(raw, width))
		if len(lines) == limit {
			break
		}
	}
	return lines
}

// lastCompactTextLines is compactTextLines from the end: the newest limit non-empty lines, oldest first.
func lastCompactTextLines(text string, width int, limit int) []string {
	all := compactTextLines(text, width, strings.Count(text, "\n")+1)
	return all[max(len(all)-limit, 0):]
}

func firstCompactLine(text string, width int) string {
	text = strings.Join(strings.Fields(strings.TrimSpace(text)), " ")
	return fit(text, width)
}

func formatAgentTokens(value uint32) string {
	if value >= 1_000_000 {
		return fmt.Sprintf("%.1fM", float64(value)/1_000_000)
	}
	if value >= 1_000 {
		return fmt.Sprintf("%.1fK", float64(value)/1_000)
	}
	return fmt.Sprintf("%d", value)
}
