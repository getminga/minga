package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func configReloadCard(id string, repeat uint16) protocol.Notification {
	return protocol.Notification{
		ID:          id,
		Level:       protocol.NotificationLevelError,
		Title:       "Config reload failed",
		Source:      "Config",
		Body:        "Nothing was applied. config.exs line 12: undefined function sett/2",
		Dismissable: true,
		RepeatCount: repeat,
		Actions: []protocol.NotificationAction{
			{ID: "open_config", Label: "Open config", Key: "SPC f p"},
			{ID: "reload_config", Label: "Reload", Key: "SPC h r"},
			{ID: protocol.NotificationMessagesActionID, Label: "Messages", Key: "SPC b m"},
		},
	}
}

// cardModel places the notifications surface where the BEAM would: right-aligned, 72 columns or the width less one, bottom-anchored above the modeline.
func cardModel(t *testing.T, width, height int, notes protocol.Notifications) (Model, []string) {
	t.Helper()
	model := New(uint16(width), uint16(height), nil)
	model.chrome = map[byte]protocol.ChromePayload{generated.OPGuiNotifications: {Notifications: notes}}
	cardWidth := min(72, width-1)
	model.surfacePlacements = []generated.SurfacePlacement{
		{SurfaceID: surfaceIDNotifications, Rect: generated.Rect{Row: uint16(height - 2 - 6), Col: uint16(width - cardWidth - 1), Width: uint16(cardWidth), Height: 6}, Z: 160, HitKind: 8},
	}
	lines := model.renderNotifications(notes)
	model.viewport.SetContent(model.content())
	_ = model.View()
	return model, lines
}

func TestNotificationCardDrawsTitleCountActionsAndEscHint(t *testing.T) {
	notes := protocol.Notifications{Visible: true, Items: []protocol.Notification{configReloadCard("config:reload", 3)}}
	_, lines := cardModel(t, 100, 30, notes)

	if len(lines) != 5 {
		t.Fatalf("card is %d rows, want 5 (frame, one body row, two action rows):\n%s", len(lines), ansi.Strip(strings.Join(lines, "\n")))
	}
	for index, line := range lines {
		if got := ansi.StringWidth(line); got != 72 {
			t.Fatalf("row %d is %d columns, want the card width 72: %q", index, got, ansi.Strip(line))
		}
	}
	text := ansi.Strip(strings.Join(lines, "\n"))
	for _, want := range []string{"Config reload failed ×3", "Config", "x", "Open config SPC f p", "Reload SPC h r", "Messages SPC b m", "esc dismiss"} {
		if !strings.Contains(text, want) {
			t.Fatalf("card should show %q:\n%s", want, text)
		}
	}
}

func TestNotificationCardShowsOnlyTheNewestAndCountsTheRest(t *testing.T) {
	older := configReloadCard("config:load", 1)
	older.Title = "Config failed to load"
	notes := protocol.Notifications{Visible: true, Items: []protocol.Notification{older, configReloadCard("config:reload", 1)}}
	model, lines := cardModel(t, 100, 30, notes)
	text := ansi.Strip(strings.Join(lines, "\n"))
	if strings.Contains(text, "Config failed to load") || !strings.Contains(text, "Config reload failed") {
		t.Fatalf("the card should show only the newest notification:\n%s", text)
	}
	if !strings.Contains(lines[len(lines)-1], "+1 more") {
		t.Fatalf("the bottom border should count the older card: %q", ansi.Strip(lines[len(lines)-1]))
	}
	more := waitForZone(t, model, zoneNotificationMore)
	cmd, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: more.StartX, Y: more.StartY}))
	if !ok || !bytes.Equal(cmd, protocol.EncodeGUIExecuteCommand("view_messages")) {
		t.Fatalf("a click on +N more should run view_messages, ok=%v packet=%v", ok, cmd)
	}
}

func TestNotificationCardRoutesDismissActionsAndBodyClicks(t *testing.T) {
	notes := protocol.Notifications{Visible: true, Items: []protocol.Notification{configReloadCard("config:reload", 1)}}
	model, _ := cardModel(t, 100, 30, notes)

	dismiss := waitForZone(t, model, zoneIDNotificationDismiss("config:reload"))
	if dismiss.StartX < 100-72-1 {
		t.Fatalf("the dismiss x at column %d should sit inside the right-aligned card", dismiss.StartX)
	}
	cmd, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: dismiss.StartX, Y: dismiss.StartY}))
	if !ok || !bytes.Equal(cmd, protocol.EncodeGUINotificationDismiss("config:reload")) {
		t.Fatalf("the x should route notification_dismiss, ok=%v packet=%v", ok, cmd)
	}

	for _, actionID := range []string{"open_config", "reload_config", protocol.NotificationMessagesActionID} {
		zone := waitForZone(t, model, zoneIDNotificationAction("config:reload", actionID))
		cmd, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: zone.StartX + 1, Y: zone.StartY}))
		if !ok || !bytes.Equal(cmd, protocol.EncodeGUINotificationAction("config:reload", actionID)) {
			t.Fatalf("%s should route notification_action, ok=%v packet=%v", actionID, ok, cmd)
		}
	}

	// A click left of the right-aligned card hits no card zone, so it falls through (ok=false) and the buffer beside the card takes it.
	if packet, ok := model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: 2, Y: dismiss.StartY + 1})); ok {
		t.Fatalf("a click beside the card should not reach a card zone, packet=%v", packet)
	}

	body := waitForZone(t, model, zoneIDNotificationBody("config:reload"))
	cmd, ok = model.semanticMousePacket(tea.MouseClickMsg(tea.Mouse{Button: tea.MouseLeft, X: body.StartX + 2, Y: body.StartY}))
	if !ok || !bytes.Equal(cmd, protocol.EncodeGUINotificationAction("config:reload", protocol.NotificationMessagesActionID)) {
		t.Fatalf("a click on the card's text should open Messages, ok=%v packet=%v", ok, cmd)
	}
}

func TestNotificationCardKeepsActionsWhenTheBandIsShort(t *testing.T) {
	notes := protocol.Notifications{Visible: true, Items: []protocol.Notification{configReloadCard("config:reload", 1)}}
	model := New(40, 30, nil)
	model.chrome = map[byte]protocol.ChromePayload{generated.OPGuiNotifications: {Notifications: notes}}
	model.surfacePlacements = []generated.SurfacePlacement{
		{SurfaceID: surfaceIDNotifications, Rect: generated.Rect{Row: 20, Col: 0, Width: 39, Height: 6}, Z: 160, HitKind: 8},
	}
	lines := model.renderNotifications(notes)
	text := ansi.Strip(strings.Join(lines, "\n"))
	if !strings.Contains(text, "esc dismiss") || !strings.Contains(text, "Messages SPC b m") {
		t.Fatalf("a short band should keep every action row:\n%s", text)
	}
	if !strings.Contains(text, "…") {
		t.Fatalf("a short band should shorten the body with an ellipsis:\n%s", text)
	}
}

// The Elixir side (MingaEditor.Layout.NotificationCard) sizes the rect from the same rules; this pins the shared fixture both sides test.
func TestNotificationCardRowsMatchTheBeamFixture(t *testing.T) {
	note := configReloadCard("config:reload", 1)
	inner := 72 - notificationInsetColumns
	body := notificationBodyLines(note.Body, inner)
	actions := notificationActionRows(notificationTokens(note), inner)
	if len(body) != 1 || len(actions) != 2 {
		t.Fatalf("at 72 columns the fixture is 1 body row and 2 action rows, got %d and %d: %q %v", len(body), len(actions), body, actions)
	}
}
