package ui

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const longPickerRemedy = "Credentials have expired. Open the offline fixture sign-in tool, renew your login, then reopen /model to check readiness. If the login dialog shows multiple accounts, select the account associated with this route, review the displayed account name, confirm the renewal, return to the conversation, and reopen the exact model picker without submitting your draft."

func TestPickerRemedyAllPagesLeaveSelectionAndActivationIntact(t *testing.T) {
	for _, size := range []struct{ width, height uint16 }{{60, 12}, {80, 12}, {60, 24}, {80, 24}} {
		t.Run(fmt.Sprintf("%dx%d", size.width, size.height), func(t *testing.T) {
			out := make(chan []byte, 32)
			model := New(size.width, size.height, out)
			picker := modelPickerFixture(2)
			picker.Generation, picker.ListRevision, picker.SelectedID = 51, 7, 3
			picker.Items[2].Description = longPickerRemedy
			picker.Items[2].Group = "Offline Route"
			model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
			model.applyMutation(focusOwnerCommand(1, 8))
			markPickerFitReported(&model)
			fit, _ := model.pickerFit()
			var view tea.View
			readPage := func() (string, int, int) {
				t.Helper()
				view = model.View()
				lines := strings.Split(ansi.Strip(view.Content), "\n")
				var detail []string
				selected := false
				page, pages := 1, 1
				for _, line := range lines {
					if strings.Contains(line, "▌") && strings.Contains(line, "Claude Haiku 4") {
						selected = true
						continue
					}
					if !selected || strings.Count(line, "│") < 2 {
						continue
					}
					text := strings.TrimSpace(line[strings.Index(line, "│")+len("│") : strings.LastIndex(line, "│")])
					if i := strings.Index(text, "Details "); i >= 0 {
						if _, err := fmt.Sscanf(text[i:], "Details %d/%d", &page, &pages); err != nil {
							t.Fatal(err)
						}
						break
					}
					if strings.Contains(text, "Enter choose") {
						break
					}
					if text != "" {
						detail = append(detail, text)
					}
				}
				if !selected || !strings.Contains(ansi.Strip(view.Content), "Offline Route") || !strings.Contains(ansi.Strip(view.Content), "Enter choose") {
					t.Fatalf("route, selection, or hints disappeared:\n%s", ansi.Strip(view.Content))
				}
				if got, _ := model.pickerFit(); got != fit || len(drainOutboundPackets(out)) != 0 {
					t.Fatalf("reading changed the fit or sent an editor action: %+v vs %+v", got, fit)
				}
				return strings.Join(detail, " "), page, pages
			}
			click := func(zoneID string) {
				t.Helper()
				zone := model.zones.Get(zoneID)
				if zone == nil {
					t.Fatalf("control %s is not clickable on this page:\n%s", zoneID, ansi.Strip(view.Content))
				}
				msg := tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
				updated, _ := updateFromPublishedView(model, view, msg)
				model = updated.(Model)
			}
			first, page, pages := readPage()
			if page != 1 || (size.height == 12 && pages <= 1) || (size.height == 24 && pages != 1) {
				t.Fatalf("unexpected remedy page %d/%d:\n%s", page, pages, ansi.Strip(view.Content))
			}
			parts := []string{first}
			for n := 2; n <= pages; n++ {
				updated, _ := model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyDown, Mod: tea.ModShift}))
				model = updated.(Model)
				text, got, _ := readPage()
				if got != n {
					t.Fatalf("Shift+Down did not reach page %d: %d", n, got)
				}
				parts = append(parts, text)
			}
			if full := strings.Join(parts, " "); full != longPickerRemedy {
				t.Fatalf("keyboard reading lost text: %q", full)
			}
			for n := pages - 1; n >= 1; n-- {
				click(pickerRemedyPreviousZone)
				text, got, _ := readPage()
				if got != n || text != parts[n-1] {
					t.Fatalf("mouse previous did not recover page %d: %d %q", n, got, text)
				}
			}
			for n := 2; n <= pages; n++ {
				click(pickerRemedyNextZone)
				text, got, _ := readPage()
				if got != n || text != parts[n-1] {
					t.Fatalf("mouse next did not recover page %d: %d %q", n, got, text)
				}
			}
			// The rendered model row still carries the exact original activation.
			for y, line := range strings.Split(ansi.Strip(view.Content), "\n") {
				if x := strings.Index(line, "Claude Haiku 4"); x >= 0 {
					msg := tea.MouseClickMsg(tea.Mouse{X: ansi.StringWidth(line[:x]), Y: y, Button: tea.MouseLeft})
					updated, _ := updateFromPublishedView(model, view, msg)
					model = updated.(Model)
					packets := drainOutboundPackets(out)
					if len(packets) != 1 || !bytes.Equal(packets[0], pickerActivationPacket(51, 3)) {
						t.Fatalf("selected row click changed identity: %x", packets)
					}
					return
				}
			}
			t.Fatal("selected model disappeared")
		})
	}
}

func TestPickerRemedyOldPaintedControlCannotPageReplacementText(t *testing.T) {
	out := make(chan []byte, 32)
	model := New(60, 12, out)
	picker := modelPickerFixture(2)
	picker.Generation, picker.ListRevision, picker.SelectedID = 51, 7, 3
	picker.Items[2].Description = longPickerRemedy
	picker.Items[1].Description = "Second record. " + longPickerRemedy
	picker.Items[1].Status = "Unavailable"
	picker.Items[1].StatusTone = generated.PickerStatusToneError
	picker.Keys = defaultPickerMovementKeys()
	picker.EnterSelects = true
	model = applyTo(t, model, frame(
		protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{Opcode: generated.OPGuiPicker, Picker: picker}},
		focusOwnerCommand(1, 8),
	)...)
	drainOutboundPackets(out)
	old := model.View()
	zone := model.zones.Get(pickerRemedyNextZone)
	if zone == nil {
		t.Fatal("fixture has no visible next control")
	}
	click := tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
	picker.Items[2].Description = "Different explanation. " + longPickerRemedy
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
	updated, _ := updateFromPublishedView(model, old, click)
	model = updated.(Model)
	if text := ansi.Strip(model.View().Content); !strings.Contains(text, "Different explanation.") || !strings.Contains(text, "Details 1/") || len(drainOutboundPackets(out)) != 0 {
		t.Fatalf("stale pager changed replacement text or activated a row:\n%s", text)
	}

	// Wheel navigation reaches the BEAM without a key sequence. Its committed
	// selection must invalidate an old control, but the new one must work.
	old = model.View()
	zone = model.zones.Get(pickerRemedyNextZone)
	if zone == nil {
		t.Fatal("replacement record has no next control")
	}
	click = tea.MouseClickMsg(tea.Mouse{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
	updated, _ = updateFromPublishedView(model, old, tea.MouseWheelMsg{X: click.X, Y: click.Y, Button: tea.MouseWheelUp})
	model = updated.(Model)
	col, row := model.layout.grid.Translate(click.X, click.Y)
	want := protocol.EncodeMouseEvent(int16(row), int16(col), 0x40, 0, protocol.MousePress, 1)
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], want) {
		t.Fatalf("wheel did not reach the picker: %x, want %x", packets, want)
	}
	model = applyTo(t, model, beginFrame(2, 1), protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode:          generated.OPGuiPickerSelection,
		PickerSelection: protocol.PickerSelection{Generation: 51, SelectedID: 2},
	}}, commitFrame(2))
	drainOutboundPackets(out)

	updated, _ = updateFromPublishedView(model, old, click)
	model = updated.(Model)
	shown := model.View()
	if text := ansi.Strip(shown.Content); !strings.Contains(text, "Second record.") || !strings.Contains(text, "Details 1/") || len(drainOutboundPackets(out)) != 0 {
		t.Fatalf("stale pre-wheel control paged the newly selected record:\n%s", text)
	}
	zone = model.zones.Get(pickerRemedyNextZone)
	if zone == nil {
		t.Fatal("newly selected record has no next control")
	}
	updated, _ = updateFromPublishedView(model, shown, tea.MouseClickMsg{X: zone.StartX, Y: zone.StartY, Button: tea.MouseLeft})
	model = updated.(Model)
	if text := ansi.Strip(model.View().Content); !strings.Contains(text, "Details 2/") || len(drainOutboundPackets(out)) != 0 {
		t.Fatalf("newly selected record's pointer control did not page locally:\n%s", text)
	}

	// Reading the committed row must not re-arm speculative keyboard activation.
	updated, _ = model.Update(ctrlKey('j'))
	model = updated.(Model)
	drainOutboundPackets(out)
	model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter}))
	if packets := drainOutboundPackets(out); len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodeKeyPress(13, 0, 2)) {
		t.Fatalf("Return activated a speculative selection after remedy paging: %x", packets)
	}
}
