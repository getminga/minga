package ui

import (
	"fmt"
	"net/url"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/protocol"
)

func zoneIDPromptChoice(generation uint32, itemID string) string {
	return fmt.Sprintf("minibuffer:choice:%d:%s", generation, url.QueryEscape(itemID))
}

const reviewConfirmationMode = 11

type presentedReviewChoice struct {
	generation uint32
	choice     string
}

type reviewConfirmationKeys struct {
	generation uint32
	question   string
	yes, no    bool
}

func (keys reviewConfirmationKeys) capture(key tea.KeyPressMsg) tea.Msg {
	cp, mods, ordinary := keyIdentity(key.Key())
	if !ordinary || mods & ^protocol.ModShift != 0 {
		return key
	}
	switch cp {
	case 'y', 'Y':
		if keys.yes && !key.Key().IsRepeat {
			return presentedReviewChoice{keys.generation, "Yes"}
		}
		return nil
	case 'n', 'N':
		if keys.no && !key.Key().IsRepeat {
			return presentedReviewChoice{keys.generation, "No"}
		}
		return nil
	default:
		return key
	}
}

type reviewConfirmationPresentation struct {
	keys    reviewConfirmationKeys
	binding *tea.InputBinding
}

func (m Model) reviewConfirmationInput() *tea.InputBinding {
	mini, _ := m.minibuffer()
	component, _ := m.focusedComponent()
	if m.protocolError != "" || component != "prompt" || !mini.Visible || mini.Mode != reviewConfirmationMode || mini.Generation == 0 {
		m.reviewConfirm.binding = nil
		return nil
	}
	yes, no := m.reviewConfirmationChoices(mini)
	keys := reviewConfirmationKeys{mini.Generation, mini.Prompt + mini.Input, yes != nil, no != nil}
	cache := m.reviewConfirm
	if cache.binding == nil || cache.keys != keys {
		cache.keys = keys
		cache.binding = tea.NewInputBinding(keys.capture, nil)
	}
	return cache.binding
}

func (m Model) reviewConfirmationChoices(mini protocol.Minibuffer) (yes, no *zoneInfo) {
	if m.framedReviewConfirmation(mini) && m.completeReviewQuestion(mini) {
		yes = m.zones.Get(zoneIDPromptChoice(mini.Generation, "Yes"))
	}
	return yes, m.zones.Get(zoneIDPromptChoice(mini.Generation, "No"))
}

func (m Model) completeReviewQuestion(mini protocol.Minibuffer) bool {
	_, complete := m.reviewQuestionLines(mini)
	return complete
}

// The footer reserves two question lines. Longer questions can cover the
// editor above it, but affirmative consent still requires the entire question.
func (m Model) reviewQuestionLines(mini protocol.Minibuffer) ([]string, bool) {
	room := max(0, m.width-2-spaceSM.cols())
	question := sanitizeTerminalText(mini.Prompt + mini.Input)
	if displayWidth(question) <= room {
		return []string{question}, true
	}
	if room > 0 {
		// Prefer a break between question and consequence if both fit.
		if first, rest, ok := strings.Cut(question, "? "); ok && displayWidth(first+"?") <= room && displayWidth(rest) <= room {
			return []string{first + "?", rest}, true
		}
		wrapped := strings.Split(ansi.WrapWc(question, room, ""), "\n")
		if len(wrapped) <= m.height-2 {
			for _, line := range wrapped {
				if displayWidth(line) > room {
					return []string{ansi.TruncateWc(question, room, "…")}, false
				}
			}
			return wrapped, true
		}
	}
	return []string{ansi.TruncateWc(question, room, "…")}, false
}

// On very short grids keep the single-row confirmation rather than hiding the editor.
func (m Model) framedReviewConfirmation(mini protocol.Minibuffer) bool {
	return mini.Mode == reviewConfirmationMode && m.height >= 5
}

func (m Model) renderReviewQuestion(mini protocol.Minibuffer) ([]string, bool) {
	border := lipgloss.RoundedBorder()
	palette := m.palette()
	surface := lipgloss.NewStyle().Background(palette.PopupSurface())
	edge := surface.Foreground(palette.Accent())
	text := surface.Foreground(palette.PopupText())
	room := max(0, m.width-2)
	inset := gap(spaceSM)
	question, complete := m.reviewQuestionLines(mini)
	top := edge.Render(border.TopLeft + strings.Repeat(border.Top, room) + border.TopRight)
	if len(question) > 1 {
		title := inset + question[0]
		top = edge.Render(border.TopLeft) + text.Render(title) +
			edge.Render(strings.Repeat(border.Top, room-displayWidth(title))+border.TopRight)
		question = question[1:]
	}
	lines := []string{top}
	for _, line := range question {
		lines = append(lines, edge.Render(border.Left)+text.Render(fitStyled(inset+line, room))+edge.Render(border.Right))
	}
	return lines, complete
}

func (m Model) renderReviewConfirmation(mini protocol.Minibuffer) []string {
	border := lipgloss.RoundedBorder()
	palette := m.palette()
	surface := lipgloss.NewStyle().Background(palette.PopupSurface())
	edge := surface.Foreground(palette.Accent())
	text := surface.Foreground(palette.PopupText())
	room := max(0, m.width-2)
	inset := gap(spaceSM)
	lines, complete := m.renderReviewQuestion(mini)
	// Overflow is painted over the editor by the modal's question layer.
	lines = lines[max(0, len(lines)-2):]
	choices := make([]string, 0, len(mini.Items))
	used := 0
	for _, item := range mini.Items {
		if item.ID == "Yes" && !complete {
			continue
		}
		label := sanitizeTerminalText(item.Annotation + " " + item.Label)
		if used+displayWidth(label)+len(inset) > room {
			break
		}
		used += displayWidth(label) + len(inset)
		choices = append(choices, m.zones.Mark(zoneIDPromptChoice(mini.Generation, item.ID), text.Bold(true).Render(label)))
	}
	fill := strings.Repeat(border.Bottom, room-used)
	lines = append(lines, edge.Render(border.BottomLeft+fill)+
		strings.Join(choices, edge.Render(inset))+edge.Render(strings.Repeat(border.Bottom, min(len(inset), used))+border.BottomRight))
	return lines
}

func (m Model) reviewQuestionOverflowLayer() *lipgloss.Layer {
	mini, _ := m.minibuffer()
	if !mini.Visible || !m.framedReviewConfirmation(mini) {
		return nil
	}
	lines, _ := m.renderReviewQuestion(mini)
	extra := len(lines) - 2
	if extra <= 0 {
		return nil
	}
	return lipgloss.NewLayer(strings.Join(lines[:extra], "\n")).Y(m.layout.footer.Y - extra).Z(10)
}

// The narrowest confirmable review reserves eight cells for the value.
const minPromptReviewValueWidth = 8

// Bubble Tea exposes its last flushed View only to concrete mouse messages.
// This out-of-bounds, buttonless press carries Return through that callback.
// It never moves the pointer or enters normal click routing.
func promptReviewReturn() tea.MouseClickMsg {
	return tea.MouseClickMsg{X: -1, Y: -1, Button: tea.MouseNone}
}

func isPromptReviewReturn(msg tea.MouseMsg) bool {
	click, ok := msg.(tea.MouseClickMsg)
	return ok && click.X == -1 && click.Y == -1 && click.Button == tea.MouseNone
}

// Generic prompt choices share the BEAM-authored single minibuffer row. Keep
// both choices reachable at narrow widths by shrinking the input first, then
// sharing the available cells between choices. Input comes from the committed minibuffer.
func (m Model) renderPromptChoices(mini protocol.Minibuffer) string {
	width := max(m.width, 1)
	if mini.Mode == reviewConfirmationMode && len(mini.Items) > 0 && mini.Items[0].ID == "Yes" {
		mini.Items = mini.Items[1:] // The compressed row retains cancellation, not affirmative consent.
	}
	isReview := promptReviewGeneration(mini) != 0
	if isReview && width < len("[Confirm] [Cancel]")+1+minPromptReviewValueWidth {
		mini.Items = mini.Items[1:] // Keep Cancel; the value cannot yet be reviewed.
	}
	wanted := len(mini.Items) - 1
	shortcutWidth := 0
	for _, item := range mini.Items {
		wanted += displayWidth(item.Label) + 2
		if item.Annotation != "" {
			shortcutWidth += displayWidth(item.Annotation) + 1
		}
	}
	// The prompt explains what the actions do. Show the authored shortcuts
	// together when they fit without taking cells from the question or input.
	showShortcuts := wanted+shortcutWidth+1+displayWidth(mini.Prompt)+displayWidth(mini.Input) <= width
	if showShortcuts {
		wanted += shortcutWidth
	}
	budget := min(wanted, width)
	inputWidth := max(width-budget-1, 0)
	if isReview && inputWidth-displayWidth(mini.Prompt) < minPromptReviewValueWidth {
		mini.Prompt = "" // Keep the path and cursor rather than the heading.
	}
	parts := make([]string, 0, len(mini.Items)+1)
	palette := m.palette()
	textStyle := lipgloss.NewStyle().Foreground(palette.PopupText()).Background(palette.PopupSurface())
	actionStyle := textStyle.Bold(true)
	if inputWidth > 0 {
		if mini.CursorPos == 0xFFFF {
			parts = append(parts, textStyle.Render(fit(mini.Prompt, inputWidth)))
		} else {
			inputModel := m
			inputModel.width = inputWidth
			parts = append(parts, inputModel.charmInput(mini.Prompt, mini.Input, mini.CursorPos, palette.PopupText()))
		}
	}
	for index, item := range mini.Items {
		remaining := len(mini.Items) - index
		gap := 0
		if budget >= remaining*2-1 {
			gap = remaining - 1
		}
		label := item.Label
		if showShortcuts && item.Annotation != "" {
			label += " " + item.Annotation
		}
		cells := displayWidth(label) + 2
		if wanted > width {
			cells = min(cells, max((budget-gap)/remaining, 0))
		}
		if cells == 0 {
			continue
		}
		caption := fit("["+label+"]", cells)
		parts = append(parts, m.zones.Mark(zoneIDPromptChoice(mini.Generation, item.ID), actionStyle.Render(caption)))

		budget -= cells
		if gap > 0 {
			budget--
		}
	}
	separator := " "
	if width < len(mini.Items)*2-1 {
		separator = ""
	}
	return strings.Join(parts, separator)
}

func promptReviewGeneration(mini protocol.Minibuffer) uint32 {
	if mini.Visible && mini.Mode == 10 && len(mini.Items) > 0 && mini.Items[0].ID == "Confirm" {
		return mini.Generation
	}
	return 0
}

func newTaskPrompt(mini protocol.Minibuffer) bool {
	return mini.Visible && mini.Mode == 10 && len(mini.Items) > 0 && mini.Items[0].ID == "Start"
}

// framedNewTask matches the BEAM's footer reservation: a very short grid keeps the one-row prompt.
func (m Model) framedNewTask(mini protocol.Minibuffer) bool {
	return newTaskPrompt(mini) && m.height >= 6
}

// New task is a bordered goal field: its name in the top border, the goal
// and its attached context inside, and the keys in the bottom border, in the
// order the board teaches them. The goal owns the only caret.
func (m Model) renderNewTaskPrompt(mini protocol.Minibuffer) []string {
	border := lipgloss.RoundedBorder()
	palette := m.palette()
	surface := lipgloss.NewStyle().Background(palette.PopupSurface())
	edge := surface.Foreground(palette.Accent())
	text := surface.Foreground(palette.PopupText())
	room := max(0, m.width-2)
	inset := gap(spaceSM)
	title := strings.TrimSpace(strings.TrimSuffix(strings.TrimSpace(mini.Prompt), "›"))
	// The title keeps a rule cell and a space on each side inside the corners.
	title = ansi.TruncateWc(sanitizeTerminalText(title), max(0, room-2*(displayWidth(border.Top)+spaceMD.cols())), "…")
	top := edge.Render(border.TopLeft+border.Top) + text.Bold(true).Render(gap(spaceMD)+title+gap(spaceMD)) +
		edge.Render(strings.Repeat(border.Top, max(0, room-displayWidth(border.Top)-displayWidth(title)-2*spaceMD.cols()))+border.TopRight)
	goalModel := m
	goalModel.width = max(1, room-len(inset))
	goal := goalModel.charmInput("› ", mini.Input, mini.CursorPos, palette.Accent())
	chips := surface.Foreground(palette.Accent()).Render(fit(sanitizeTerminalText(mini.Context), max(0, room-len(inset))))
	row := func(content string) string {
		return edge.Render(border.Left) + text.Render(inset) + fitStyledWithPad(content, room-len(inset), text) + edge.Render(border.Right)
	}
	return []string{top, row(goal), row(chips), m.renderNewTaskKeys(mini, border, edge, text, room)}
}

// newTaskKeyOrder is the board's reading order for the New task controls.
var newTaskKeyOrder = []string{"Context", "Start", "Cancel"}

// renderNewTaskKeys keeps every control reachable: key and label when they
// fit, then labels alone, then each control shares the remaining cells.
func (m Model) renderNewTaskKeys(mini protocol.Minibuffer, border lipgloss.Border, edge, text lipgloss.Style, room int) string {
	items := make([]protocol.MinibufferCandidate, 0, len(mini.Items))
	for _, id := range newTaskKeyOrder {
		for _, item := range mini.Items {
			if item.ID == id {
				items = append(items, item)
			}
		}
	}
	captions := func(withKeys bool) ([]string, int) {
		out := make([]string, len(items))
		used := 0
		for i, item := range items {
			label := sanitizeTerminalText(item.Label)
			if withKeys && item.Annotation != "" {
				label = sanitizeTerminalText(item.Annotation) + " " + label
			}
			out[i] = label
			used += displayWidth(label)
		}
		return out, used
	}
	separator := gap(spaceXL)
	// Inside the corners: one leading rule cell, then a space either side of the keys.
	available := max(0, room-3)
	labels, used := captions(true)
	if used+len(separator)*max(0, len(labels)-1) > available {
		labels, used = captions(false)
	}
	if used+len(separator)*max(0, len(labels)-1) > available && len(labels) > 0 {
		share := max(0, (available-len(separator)*(len(labels)-1))/len(labels))
		for i := range labels {
			labels[i] = fit(labels[i], share)
		}
	}
	parts := make([]string, 0, len(labels))
	width := 0
	for i, label := range labels {
		if label == "" {
			continue
		}
		parts = append(parts, m.zones.Mark(zoneIDPromptChoice(mini.Generation, items[i].ID), text.Bold(true).Render(label)))
		width += displayWidth(label)
	}
	width += len(separator) * max(0, len(parts)-1)
	keys := strings.Join(parts, edge.Render(separator))
	if len(parts) > 0 {
		keys = edge.Render(" ") + keys + edge.Render(" ")
		width += 2
	}
	return edge.Render(border.BottomLeft+border.Bottom) + keys +
		edge.Render(strings.Repeat(border.Bottom, max(0, room-1-width))+border.BottomRight)
}

// newTaskOwnsCaret reports whether the New task goal has the keyboard.
func (m Model) newTaskOwnsCaret() bool {
	mini, _ := m.minibuffer()
	component, _ := m.focusedComponent()
	return newTaskPrompt(mini) && component == "prompt"
}

func exactPromptReturn(mini protocol.Minibuffer) bool {
	return promptReviewGeneration(mini) != 0 || newTaskPrompt(mini)
}

func (m Model) presentedPromptReviewHandler() (func(tea.MouseMsg) ([]byte, bool), uint64) {
	mini, _ := m.minibuffer()
	if mini.Visible && mini.Mode == reviewConfirmationMode && mini.Generation != 0 {
		component, _ := m.focusedComponent()
		if component != "prompt" {
			return nil, 0
		}
		yes, no := m.reviewConfirmationChoices(mini)
		if yes == nil && no == nil {
			return nil, 0
		}
		generation := mini.Generation
		return func(msg tea.MouseMsg) ([]byte, bool) {
			click, ok := msg.(tea.MouseClickMsg)
			if !ok || click.Button != tea.MouseLeft {
				return nil, false
			}
			switch {
			case yes != nil && yes.InBounds(click):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Yes")), true
			case no != nil && no.InBounds(click):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("No")), true
			default:
				return nil, false
			}
		}, uint64(generation)
	}
	if newTaskPrompt(mini) {
		component, _ := m.focusedComponent()
		generation := mini.Generation
		if component != "prompt" || generation == 0 {
			return nil, 0
		}
		start := m.zones.Get(zoneIDPromptChoice(generation, "Start"))
		cancel := m.zones.Get(zoneIDPromptChoice(generation, "Cancel"))
		context := m.zones.Get(zoneIDPromptChoice(generation, "Context"))
		return func(msg tea.MouseMsg) ([]byte, bool) {
			click, ok := msg.(tea.MouseClickMsg)
			if !ok {
				return nil, false
			}
			switch {
			case start != nil && (isPromptReviewReturn(msg) || (click.Button == tea.MouseLeft && start.InBounds(msg))):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Start")), true
			case click.Button == tea.MouseLeft && cancel != nil && cancel.InBounds(msg):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Cancel")), true
			case click.Button == tea.MouseLeft && context != nil && context.InBounds(msg):
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Context")), true
			}
			return nil, false
		}, uint64(generation)
	}
	generation := promptReviewGeneration(mini)
	if generation == 0 {
		return nil, 0
	}
	zone := m.zones.Get(zoneIDPromptChoice(generation, "Confirm"))
	if zone == nil {
		return nil, 0
	}
	return func(msg tea.MouseMsg) ([]byte, bool) {
		switch msg := msg.(type) {
		case tea.MouseClickMsg:
			if isPromptReviewReturn(msg) || (msg.Button == tea.MouseLeft && zone.InBounds(msg)) {
				return protocol.EncodeGUISemanticItemActivate(4, 1, generation, []byte("Confirm")), true
			}
		}
		return nil, false
	}, uint64(generation)
}

func (m Model) promptChoiceMousePacket(msg tea.MouseMsg) ([]byte, bool) {
	mini, ok := m.minibuffer()
	if !ok || !mini.Visible || mini.Mode != 10 || mini.Generation == 0 {
		return nil, false
	}
	if newTaskPrompt(mini) {
		return nil, false // New Task actions belong to the flushed presentation.
	}
	for _, item := range mini.Items {
		if item.ID == "Confirm" {
			continue // Only the flushed View can accept a review.
		}
		zone := m.zones.Get(zoneIDPromptChoice(mini.Generation, item.ID))
		if zone != nil && zone.InBounds(msg) {
			return protocol.EncodeGUISemanticItemActivate(4, 1, mini.Generation, []byte(item.ID)), true
		}
	}
	return nil, false
}
