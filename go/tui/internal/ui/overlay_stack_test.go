package ui

import (
	"bytes"
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/colorprofile"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

// A footer band sits directly above the status row and command line, so the
// overlay stack must not paint a drop shadow over those rows (#3786).
func TestFooterBandOverlayLeavesRowsBelowItUnpainted(t *testing.T) {
	popup := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiFloatPopup,
		Float:  protocol.FloatPopup{Visible: true, Title: "Inspect", Lines: []string{"pid <0.1.0>"}},
	}}
	placement := protocol.Command{Kind: protocol.CommandChrome, Chrome: protocol.ChromePayload{
		Opcode: generated.OPGuiSurfaceLayout,
		Placements: []generated.SurfacePlacement{{
			SurfaceID: surfaceIDFloatPopup, Rect: generated.Rect{Row: 15, Col: 0, Width: 80, Height: 7}, Z: 270, HitKind: 8,
		}},
	}}

	model := New(80, 24, nil)
	updated, _ := model.Update(port.PacketMsg{Commands: frame(popup, placement)})
	model = updated.(Model)

	overlay := model.overlayLayer()
	if overlay == nil {
		t.Fatal("float popup did not render over the editor")
	}
	layers := model.floatingOverlayLayers()
	if len(layers) != 1 {
		t.Fatalf("footer band painted %d layers; a shadow covers the rows below it", len(layers))
	}
	rect, ok := model.surfaceScreenRect(surfaceIDFloatPopup)
	if !ok {
		t.Fatal("placed float popup has no screen rect")
	}
	if bottom := layers[0].GetY() + layers[0].Height(); bottom > rect.Y+rect.Height {
		t.Fatalf("footer band paints row %d below its placement bottom %d", bottom, rect.Y+rect.Height)
	}
}

func TestPickerShadowUsesAdjacentCellsWithoutTakingPointerTargets(t *testing.T) {
	model := New(80, 24, nil)
	updated, _ := model.Update(tea.ColorProfileMsg{Profile: colorprofile.TrueColor})
	model = updated.(Model)
	model.capabilities.Resolve(generated.TerminalFeatureStyledUnderlines, true)
	model.capabilities.Resolve(generated.TerminalFeatureUnderlineColor, true)
	model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: protocol.Picker{
		Visible: true, Title: "Files", Generation: 43, Items: []protocol.PickerItem{{Label: "main.ex", ActivationID: 5}},
	}}
	popup := model.floatingPickerLayer()
	x, y := popup.GetX(), popup.GetY()
	right, bottom := x+popup.Width(), y+popup.Height()
	rows := make([]string, model.height)
	blank := strings.Repeat(" ", model.width)
	for i := range rows {
		rows[i] = blank
	}
	// Text and visible decorations in the shadow's path must not disappear.
	rows[y+1] = blank[:right] + "▸" + blank[right+1:]
	style := lipgloss.NewStyle().Foreground(model.palette().Text()).Background(model.editorBackground())
	curly := renderCell(model.diagnosticStyle(style, 0), " ")
	strike := style.Strikethrough(true).Render(" ")
	plain := style.Underline(true).Render(" ")
	rows[y+2] = blank[:right] + curly + blank[right+1:]
	rows[bottom] = blank[:x] + "界" + " " + strike + plain + blank[x+5:]
	rows[model.layout.footer.Y] = "MODEL" + blank[len("MODEL"):]
	hit := gutterActHit{x: right, y: y + 1, glyph: "▸"}
	model.gutterHits = []gutterActHit{hit}
	content := strings.Join(rows, "\n")
	backdrop := lipgloss.NewCanvas(model.width, model.height).Compose(lipgloss.NewLayer(content))
	frame, layers, hits := model.composeFrameWithLayers(content, nil)
	screen := lipgloss.NewCanvas(model.width, model.height).Compose(lipgloss.NewLayer(frame))
	if len(layers) != 1 || layers[0].GetZ() != pickerLayerZ {
		t.Fatalf("shadow became an interactive layer: %v", layers)
	}
	if len(hits) != 1 || hits[0] != hit || screen.CellAt(right, y+1).Content != "▸" || screen.CellAt(x, bottom).Content != "界" {
		t.Fatal("shadow erased text or a visible gutter target")
	}
	for _, mark := range []struct {
		x, y      int
		underline uv.Underline
		attrs     uint8
	}{{right, y + 2, uv.UnderlineCurly, 0}, {x + 3, bottom, uv.UnderlineNone, uv.AttrStrikethrough}, {x + 4, bottom, uv.UnderlineSingle, 0}} {
		want := backdrop.CellAt(mark.x, mark.y)
		if want.Style.Underline != mark.underline || want.Style.Attrs&mark.attrs != mark.attrs {
			t.Fatalf("fixture did not draw the whitespace decoration: %+v", want)
		}
		if got := screen.CellAt(mark.x, mark.y); !want.Equal(got) {
			t.Fatalf("shadow changed decorated whitespace at %d,%d: got %+v, want %+v", mark.x, mark.y, got, want)
		}
	}
	for _, edge := range []struct {
		x, y  int
		glyph string
	}{{right, y, "▌"}, {x + 2, bottom, "▀"}} {
		cell := screen.CellAt(edge.x, edge.y)
		bg := rgbOf(model.editorBackground())
		want := mixRGB(bg, rgbOf(model.palette().Text()), 0.25)
		if cell.Content != edge.glyph || rgbOf(cell.Style.Bg) != bg || rgbOf(cell.Style.Fg) != want {
			t.Fatalf("edge %d,%d = %+v, want %q with theme-relative ink %06x over %06x", edge.x, edge.y, cell, edge.glyph, want, bg)
		}
	}
	if screen.CellAt(0, model.layout.footer.Y).Content != "M" {
		t.Fatal("footer was covered")
	}
	click := tea.MouseClickMsg(tea.Mouse{X: right, Y: y, Button: tea.MouseLeft})
	packet, handled := model.pickerPointerPacket(click)
	if !handled || !bytes.Equal(packet, protocol.EncodeGUISemanticItemActivate(byte(presentationPicker), 3, 43, nil)) {
		t.Fatalf("click on decoration must remain an outside click, got %x", packet)
	}
}

func TestPickerShadowClipsToEditorAndFallsBackWithoutTrueColor(t *testing.T) {
	for _, tc := range []struct {
		name          string
		width, height uint16
		switcher      bool
		profile       colorprofile.Profile
		side, below   bool
	}{
		{"floating", 80, 24, false, colorprofile.TrueColor, true, true},
		{"modeline anchored", 80, 24, true, colorprofile.TrueColor, true, false},
		{"full width", 24, 24, false, colorprofile.TrueColor, false, false},
		{"compact", 60, 6, true, colorprofile.TrueColor, true, false},
		{"256 colours", 80, 24, false, colorprofile.ANSI256, false, false},
		{"16 colours", 80, 24, false, colorprofile.ANSI, false, false},
		{"no colours", 80, 24, false, colorprofile.Ascii, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			model := New(tc.width, tc.height, nil)
			updated, _ := model.Update(tea.ColorProfileMsg{Profile: tc.profile})
			model = updated.(Model)
			picker := protocol.Picker{Visible: true, Title: "Files", Items: []protocol.PickerItem{{Label: "main.ex"}}}
			if tc.switcher {
				picker.Presentation = protocol.PickerSwitcher
			}
			model.chrome[generated.OPGuiPicker] = protocol.ChromePayload{Picker: picker}
			popup := model.floatingPickerLayer()
			blank := strings.Repeat(" ", model.width)
			content := strings.TrimSuffix(strings.Repeat(blank+"\n", model.height), "\n")
			frame, _, _ := model.composeFrameWithLayers(content, nil)
			screen := lipgloss.NewCanvas(model.width, model.height).Compose(lipgloss.NewLayer(frame))
			right, bottom := popup.GetX()+popup.Width(), popup.GetY()+popup.Height()
			side, below := false, false
			for row := range model.height {
				for col := range model.width {
					glyph := screen.CellAt(col, row).Content
					if col == right && glyph == "▌" {
						side = true
						if row >= model.layout.footer.Y {
							t.Fatal("side shadow reached the footer")
						}
					}
					if row == bottom && glyph == "▀" {
						below = true
						if row >= model.layout.footer.Y {
							t.Fatal("bottom shadow reached the footer")
						}
					}
				}
			}
			if side != tc.side || below != tc.below {
				t.Fatalf("side/bottom shadow = %t/%t, want %t/%t", side, below, tc.side, tc.below)
			}
		})
	}
}
