package ui

import (
	"image/color"
	"net/url"
	"strconv"
	"strings"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// The terminal's notification card (docs/design/anatomy.md, "Error card"): the newest notification as a rounded box right-aligned above the modeline, inside the rectangle the BEAM places (MingaEditor.Layout.NotificationCard, which lays out the same rows from the same rules).
// Its title and dismiss x sit in the top border, the body wraps to at most notificationBodyRows rows, the actions follow as "Label key" separated by " · ", and older cards are counted in the bottom border.
const (
	notificationBodyRows     = 3
	notificationInsetColumns = 4 // a border column and a padding column on each side
	notificationSeparator    = " · "
	notificationEscToken     = "esc dismiss"
)

// zoneNotificationBody tags a card's title and body, which open Messages on its entry like the Messages action; zoneNotificationMore tags the "+N more" count.
const (
	zonePrefixNotificationBody = "notification:body:"
	zoneNotificationMore       = "notification:more"
)

func zoneIDNotificationBody(id string) string {
	return zonePrefixNotificationBody + url.QueryEscape(id)
}

// notificationToken is one action as the card shows it; actionID is empty for the esc hint, which is not clickable.
type notificationToken struct {
	actionID string
	label    string
	key      string
}

func (t notificationToken) text() string {
	if t.key == "" {
		return t.label
	}
	return t.label + " " + t.key
}

// notificationTokens returns the card's actions in order, then the esc hint on an error card, where esc dismisses it.
func notificationTokens(note protocol.Notification) []notificationToken {
	tokens := make([]notificationToken, 0, len(note.Actions)+1)
	for _, action := range note.Actions {
		tokens = append(tokens, notificationToken{actionID: action.ID, label: action.Label, key: action.Key})
	}
	if note.Level == protocol.NotificationLevelError {
		tokens = append(tokens, notificationToken{label: "esc", key: "dismiss"})
	}
	return tokens
}

// notificationActionRows groups tokens greedily into rows of inner columns; a token wider than a row is shortened with an ellipsis.
func notificationActionRows(tokens []notificationToken, inner int) [][]notificationToken {
	gap := ansi.StringWidth(notificationSeparator)
	var rows [][]notificationToken
	var current []notificationToken
	used := 0
	for _, token := range tokens {
		width := min(ansi.StringWidth(token.text()), inner)
		switch {
		case len(current) == 0:
			current, used = []notificationToken{token}, width
		case used+gap+width <= inner:
			current, used = append(current, token), used+gap+width
		default:
			rows = append(rows, current)
			current, used = []notificationToken{token}, width
		}
	}
	if len(current) > 0 {
		rows = append(rows, current)
	}
	return rows
}

// notificationBodyLines wraps body text at word boundaries into rows of inner columns, splitting a word wider than a row.
func notificationBodyLines(body string, inner int) []string {
	var words []string
	for _, word := range strings.Fields(body) {
		for ansi.StringWidth(word) > inner {
			head := ansi.Truncate(word, inner, "")
			if head == "" {
				break
			}
			words = append(words, head)
			word = strings.TrimPrefix(word, head)
		}
		if word != "" {
			words = append(words, word)
		}
	}
	var lines []string
	current, used := "", 0
	for _, word := range words {
		width := ansi.StringWidth(word)
		switch {
		case current == "":
			current, used = word, width
		case used+1+width <= inner:
			current, used = current+" "+word, used+1+width
		default:
			lines = append(lines, current)
			current, used = word, width
		}
	}
	if current != "" {
		lines = append(lines, current)
	}
	return lines
}

// renderNotifications draws the newest notification as one card filling the BEAM-placed rectangle.
// Every action row is kept; when the rectangle is shorter than the card's rows, the body gives up its last rows and the row that stays ends with an ellipsis.
func (m Model) renderNotifications(notes protocol.Notifications) []string {
	if len(notes.Items) == 0 {
		return nil
	}
	rect, ok := m.surfaceScreenRect(surfaceIDNotifications)
	width, height := rect.Width, rect.Height
	if !ok || width <= 0 {
		width, height = max(min(72, m.width-1), 1), m.maxOverlayHeight()
	}
	note := notes.Items[len(notes.Items)-1]
	inner := max(width-notificationInsetColumns, 1)
	actions := notificationActionRows(notificationTokens(note), inner)
	body := notificationBodyLines(note.Body, inner)
	if len(body) > notificationBodyRows {
		body = body[:notificationBodyRows]
	}
	if room := max(height-2-len(actions), 0); len(body) > room {
		body = body[:room]
		if room > 0 {
			body[room-1] = ansi.Truncate(body[room-1]+" …", inner, "…")
		}
	}

	p := m.palette()
	surface := p.PopupSurface()
	border := p.PopupBorder()
	if note.Level == protocol.NotificationLevelError {
		border = p.State(generated.StateFailed)
	}
	opensMessages := false
	for _, action := range note.Actions {
		if action.ID == protocol.NotificationMessagesActionID {
			opensMessages = true
		}
	}

	lines := make([]string, 0, 2+len(body)+len(actions))
	lines = append(lines, m.notificationTopBorder(note, width, border, surface, opensMessages))
	bodyStyle := lipgloss.NewStyle().Foreground(p.PopupText()).Background(surface)
	for _, line := range body {
		text := bodyStyle.Render(line)
		if opensMessages {
			text = m.zones.Mark(zoneIDNotificationBody(note.ID), text)
		}
		lines = append(lines, m.notificationRow(text, ansi.StringWidth(line), width, border, surface))
	}
	for _, row := range actions {
		text, used := m.notificationActionRow(note, row, inner, surface)
		lines = append(lines, m.notificationRow(text, used, width, border, surface))
	}
	lines = append(lines, m.notificationBottomBorder(len(notes.Items)-1, width, border, surface))
	return lines
}

// notificationRow frames one content row: border, padding, the content, fill to the inner width, padding, border.
func (m Model) notificationRow(content string, used, width int, border, surface color.Color) string {
	edge := lipgloss.NewStyle().Foreground(border).Background(surface)
	fill := lipgloss.NewStyle().Background(surface)
	inner := max(width-notificationInsetColumns, 1)
	return edge.Render("│") + fill.Render(" ") + content + fill.Render(strings.Repeat(" ", max(inner-used, 0))) + fill.Render(" ") + edge.Render("│")
}

// notificationTopBorder draws "╭─ ◆ Title ×N ── Source  x ─╮": the Failed mark on an error card, the repeat count after the title, and the dismiss x at the trailing end.
func (m Model) notificationTopBorder(note protocol.Notification, width int, border, surface color.Color, opensMessages bool) string {
	p := m.palette()
	edge := lipgloss.NewStyle().Foreground(border).Background(surface)
	muted := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(surface)
	titleStyle := lipgloss.NewStyle().Bold(true).Foreground(p.PopupText()).Background(surface)

	right, rightWidth := "", 0
	if note.Source != "" {
		right, rightWidth = muted.Render(" "+note.Source+" "), ansi.StringWidth(note.Source)+2
	}
	if note.Dismissable {
		right += m.zones.Mark(zoneIDNotificationDismiss(note.ID), muted.Bold(true).Render("x")) + edge.Render(" ")
		rightWidth += 2
	}

	lead := ""
	leadWidth := 0
	if note.Level == protocol.NotificationLevelError {
		glyph := generated.StateFailed.Token().Glyph
		lead = lipgloss.NewStyle().Foreground(border).Background(surface).Render(glyph + " ")
		leadWidth = ansi.StringWidth(glyph) + 1
	}
	count := ""
	if note.RepeatCount > 1 {
		count = " ×" + strconv.Itoa(int(note.RepeatCount))
	}
	// "╭─ " + lead + title + count + " " ... right + "─╮"
	room := max(width-3-leadWidth-ansi.StringWidth(count)-1-rightWidth-2, 1)
	title := ansi.Truncate(note.Title, room, "…")
	titleText := titleStyle.Render(title) + muted.Render(count)
	if opensMessages {
		titleText = m.zones.Mark(zoneIDNotificationBody(note.ID), titleText)
	}
	used := 3 + leadWidth + ansi.StringWidth(title) + ansi.StringWidth(count) + 1 + rightWidth + 2
	dashes := strings.Repeat("─", max(width-used, 0))
	return edge.Render("╭─ ") + lead + titleText + edge.Render(" "+dashes) + right + edge.Render("─╮")
}

// notificationBottomBorder draws the frame's last row; with older cards waiting it reads "+N more · SPC b m", which opens Messages.
func (m Model) notificationBottomBorder(hidden, width int, border, surface color.Color) string {
	edge := lipgloss.NewStyle().Foreground(border).Background(surface)
	if hidden <= 0 || width < 24 {
		return edge.Render("╰" + strings.Repeat("─", max(width-2, 0)) + "╯")
	}
	p := m.palette()
	muted := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(surface)
	key := lipgloss.NewStyle().Foreground(p.PopupText()).Background(surface)
	label := "+" + strconv.Itoa(hidden) + " more · "
	more := m.zones.Mark(zoneNotificationMore, muted.Render(label)+key.Render("SPC b m"))
	used := 3 + ansi.StringWidth(label) + len("SPC b m") + 1 + 1
	return edge.Render("╰─ ") + more + edge.Render(" "+strings.Repeat("─", max(width-used, 0))+"╯")
}

// notificationActionRow draws one row of actions: each label in bold accent and its key muted, each a click zone that sends notification_action.
func (m Model) notificationActionRow(note protocol.Notification, row []notificationToken, inner int, surface color.Color) (string, int) {
	p := m.palette()
	labelStyle := lipgloss.NewStyle().Bold(true).Foreground(p.Accent()).Background(surface)
	keyStyle := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(surface)
	textStyle := lipgloss.NewStyle().Foreground(p.PopupText()).Background(surface)
	separator := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(surface).Render(notificationSeparator)
	var b strings.Builder
	used := 0
	for index, token := range row {
		if index > 0 {
			b.WriteString(separator)
			used += ansi.StringWidth(notificationSeparator)
		}
		text := token.text()
		if ansi.StringWidth(text) > inner {
			text = ansi.Truncate(text, inner, "…")
		}
		label := token.label
		key := strings.TrimPrefix(text, label)
		if !strings.HasPrefix(text, label) {
			label, key = text, ""
		}
		var rendered string
		if token.actionID != "" {
			rendered = m.zones.Mark(zoneIDNotificationAction(note.ID, token.actionID), labelStyle.Render(label)+keyStyle.Render(key))
		} else {
			rendered = textStyle.Render(label) + keyStyle.Render(key)
		}
		b.WriteString(rendered)
		used += ansi.StringWidth(text)
	}
	return b.String(), used
}
