package ui

import (
	"bytes"
	"fmt"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestPickerWheelRoutesToPickerBeforeUnderlyingPane(t *testing.T) {
	for _, size := range []struct{ width, height uint16 }{{120, 40}, {80, 24}} {
		t.Run(fmt.Sprintf("%dx%d", size.width, size.height), func(t *testing.T) {
			out := make(chan []byte, 16)
			window := textMouseWindow(7, 0, "source pane", 91)
			window.Geometry.ContentRect = protocol.Rect{Width: size.width, Height: size.height - 2}
			window.Geometry.TextRect = window.Geometry.ContentRect
			window.Geometry.ViewportRows = size.height - 2
			picker := pickerChrome(30, 0)
			picker.Picker.Title = "Commands"
			picker.Picker.EnterSelects = true
			model := applyTo(t, New(size.width, size.height, out), frame(
				protocol.Command{Kind: protocol.CommandWindowContent, Window: window},
				protocol.Command{Kind: protocol.CommandChrome, Chrome: picker},
				focusOwnerCommand(1, 8),
			)...)
			model.View()
			box := model.zones.picker.box
			x, y := box.X+2, box.Y+3
			col, row := model.layout.grid.Translate(x, y)
			drainOutboundPackets(out)

			updated, _ := model.Update(ctrlKey('j'))
			model = updated.(Model)
			drainOutboundPackets(out)
			if _, ready := model.localPresentation.identityPreview(presentationPicker); !ready {
				t.Fatal("expected a pending local selection before wheel input")
			}

			for _, tc := range []struct {
				button tea.MouseButton
				wire   byte
			}{{tea.MouseWheelDown, 0x41}, {tea.MouseWheelUp, 0x40}} {
				updated, _ = updateFromPublishedView(model, model.View(), tea.MouseWheelMsg{X: x, Y: y, Button: tc.button})
				model = updated.(Model)
				want := protocol.EncodeMouseEvent(int16(row), int16(col), tc.wire, 0, protocol.MousePress, 1)
				if got := drainOutboundPackets(out); len(got) != 1 || !bytes.Equal(got[0], want) {
					t.Fatalf("picker wheel %v sent %x, want only picker mouse event %x", tc.button, got, want)
				}
			}

			updated, _ = model.Update(tea.KeyPressMsg(tea.Key{Code: tea.KeyEnter}))
			packets := drainOutboundPackets(out)
			if len(packets) != 1 {
				t.Fatalf("Return after the wheel sent %x", packets)
			}
			if cp, mods, ok := protocol.KeyPressIdentity(packets[0]); !ok || cp != 13 || mods != 0 {
				t.Fatalf("Return after the wheel must follow BEAM selection, sent %x", packets[0])
			}
		})
	}
}
