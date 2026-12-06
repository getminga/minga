package ui

import (
	"image"

	"charm.land/lipgloss/v2"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
)

// Which-key and the picker are what the user just asked for, so they paint above every BEAM-placed footer band (whose layer z is its placement z, 150 to 301, plus 2; see overlayLayer).
// The act menu takes over the complete backdrop, including the picker and which-key.
// Shadows are painted on the canvas, never included in these interactive layers.
const (
	pickerLayerZ   = 1010
	whichKeyLayerZ = 1030
	actMenuLayerZ  = 1040
)

// floatingOverlayLayers returns the lipgloss layers for all active floating
// overlays in compositing order (lowest Z first). The BEAM-placed secondary
// overlay sits below the modal floating layers.
func (m Model) floatingOverlayLayers() []*lipgloss.Layer {
	var layers []*lipgloss.Layer
	if overlay := m.overlayLayer(); overlay != nil {
		layers = append(layers, overlay)
	}
	if picker := m.floatingPickerLayer(); picker != nil {
		layers = append(layers, picker)
	}
	// Which-key sits directly on the modeline and casts no shadow.
	if which := m.floatingWhichKeyLayer(); which != nil {
		layers = append(layers, which)
	}
	return layers
}

// castsShadow reports whether the winning secondary overlay paints a drop shadow.
// Help fills its exact authored containment, including its header. Footer bands
// sit directly above the status row and command line, so a shadow one row below
// would paint over them. Hover also stays inside its authored caret-safe rect.
func castsShadow(surfaceID uint16) bool {
	switch surfaceID {
	case surfaceIDHoverPopup, surfaceIDAgentHelp, surfaceIDFloatPopup, surfaceIDExtensionPanel,
		surfaceIDObservatory, surfaceIDNotifications, surfaceIDExtensionOverlay:
		return false
	default:
		return true
	}
}

// paintFloatingOverlays paints in Z order. Only the popup layers are exposed to input routing.
func (m Model) paintFloatingOverlays(canvas *lipgloss.Canvas, layers []*lipgloss.Layer) {
	winner, _ := m.overlayWinner()
	for _, layer := range layers {
		if m.capabilities.Supports(generated.TerminalFeatureTrueColor) &&
			(layer.GetZ() == pickerLayerZ || (layer.GetZ() != whichKeyLayerZ && castsShadow(winner.surfaceID))) {
			m.popupShadow(canvas, layer)
		}
		x, y := layer.GetX(), layer.GetY()
		layer.Draw(canvas, image.Rect(x, y, x+layer.Width(), y+layer.Height()))
	}
}

// popupShadow paints half of the adjacent cells, not an offset copy of the panel.
// Only visually blank editor cells receive the decoration, so text, underlines,
// strike marks, gutter marks, and wide characters retain their ink and hit targets.
func (m Model) popupShadow(canvas *lipgloss.Canvas, popup *lipgloss.Layer) {
	x, y := popup.GetX(), popup.GetY()
	right, bottom := x+popup.Width(), y+popup.Height()
	body := m.layout.body
	bounds := image.Rect(body.X, body.Y, body.X+body.Width, body.Y+body.Height).Intersect(canvas.Bounds())
	if popup.Width() <= 0 || popup.Height() <= 0 || (x <= bounds.Min.X && right >= bounds.Max.X) {
		return
	}
	ink, background := rgbOf(m.palette().Text()), m.editorBackground()
	paint := func(rect image.Rectangle, glyph string) {
		rect = rect.Intersect(bounds)
		for row := rect.Min.Y; row < rect.Max.Y; row++ {
			for col := rect.Min.X; col < rect.Max.X; col++ {
				cell := canvas.CellAt(col, row)
				if cell == nil || cell.Width != 1 || cell.Content != " " || cell.Link.URL != "" ||
					cell.Style.Underline != uv.UnderlineNone || cell.Style.Attrs&(uv.AttrReverse|uv.AttrStrikethrough) != 0 {
					continue
				}
				bg := cell.Style.Bg
				if bg == nil {
					bg = background
				}
				shade := mixRGB(rgbOf(bg), ink, 0.25)
				canvas.SetCell(col, row, &uv.Cell{Content: glyph, Width: 1, Style: uv.Style{
					Fg: ansi.RGBColor{R: uint8(shade >> 16), G: uint8(shade >> 8), B: uint8(shade)},
					Bg: bg,
				}})
			}
		}
	}
	paint(image.Rect(right, y, right+1, bottom), "▌")
	paint(image.Rect(x, bottom, right, bottom+1), "▀")
}
