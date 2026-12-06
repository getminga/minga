package main

import (
	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// The paint and hit target come from the same committed region. Only heads
// of pending ribbons (including deletion anchors) offer an action.
type gutterTwist struct {
	region                protocol.AuthoredGutterRegion
	visible, head, shared bool
	line                  uint32
}

func sourceGutterRow(row protocol.WindowRow) bool {
	return row.Kind == protocol.WindowRowNormal || row.Kind == protocol.WindowRowFoldStart || row.Kind == protocol.WindowRowWrapContinuation
}

func gutterTwistAt(a *protocol.GutterAuthorship, rows []protocol.WindowRow, i int) gutterTwist {
	if a == nil {
		return gutterTwist{}
	}
	row := rows[i]
	if sourceGutterRow(row) {
		r, head, shared, ok := a.RegionAt(row.BufferLine, i == 0, row.Kind == protocol.WindowRowWrapContinuation)
		return gutterTwist{r, ok, head, shared, row.BufferLine}
	}
	// A sticky head can occupy the top visual cell even if virtual rows
	// precede its first visible source row. Never attribute the virtual text.
	if i == 0 {
		for _, next := range rows[1:] {
			if !sourceGutterRow(next) {
				continue
			}
			continuation := next.Kind == protocol.WindowRowWrapContinuation
			r, head, shared, ok := a.RegionAt(next.BufferLine, true, continuation)
			if ok && head && (continuation || r.FirstLine < next.BufferLine) {
				return gutterTwist{r, true, true, shared, next.BufferLine}
			}
			break
		}
	}
	return gutterTwist{}
}

func (t gutterTwist) actionable() bool {
	return t.visible && t.head && t.region.Unit != 0 && (t.region.Role == protocol.AuthoredGutterPending || t.region.Role == protocol.AuthoredGutterDeletion)
}

// Borrow the committed number separator as the code-facing twist cell, as
// the TUI does. With numbers hidden, a one-cell sign leaves room before it;
// a full-width annotation keeps both cells and a fold keeps its own cell.
func twistCell(g protocol.Gutter, fold foldCell, fullSign bool, textX, cw int) foldCell {
	if cw <= 0 || g.SignColWidth == 0 {
		return foldCell{}
	}
	x := 0
	if g.LineNumberWidth > 0 {
		x = (int(g.LineNumberWidth) + int(g.SignColWidth) - 1) * cw
	} else if fullSign {
		if g.SignColWidth < 3 || fold.right != 0 {
			return foldCell{}
		}
		x = (int(g.SignColWidth) - 1) * cw
	} else if g.SignColWidth < 2 {
		return foldCell{}
	}
	if x+cw > textX {
		return foldCell{}
	}
	return foldCell{x, x + cw}
}

// Draw the paths from docs/design/marks/twist-{head,body,last,kept}.svg in
// their 10×26 viewbox, scaled to the actual row and reserved gutter cell.
func (p *pane) drawTwist(cr *cairo.Context, t gutterTwist, cell foldCell, y float64, bg, fg uint32) {
	f := p.frontend
	width := min(10, cell.right-cell.left)
	cr.Save()
	defer cr.Restore()
	cr.Rectangle(float64(cell.left), y, float64(cell.right-cell.left), float64(f.rowHeight))
	cr.Clip()
	cr.Translate(float64(cell.left)+float64(cell.right-cell.left-width)/2, y)
	cr.Scale(float64(width)/10, float64(f.rowHeight)/26)
	role := func(r generated.ColorRole) uint32 { return f.fixtureColor(byte(r), fg) }
	if t.region.Role == protocol.AuthoredGutterKept || t.region.Role == protocol.AuthoredGutterYou {
		color := generated.ColorRoleMingaKept
		if t.region.Role == protocol.AuthoredGutterYou {
			color = generated.ColorRoleYou
		}
		setSource(cr, role(color))
		cr.SetLineWidth(1.5)
		cr.MoveTo(5, 0)
		cr.LineTo(5, 26)
		cr.Stroke()
		return
	}
	shade := generated.ColorRoleMingaShade
	if t.shared {
		shade = generated.ColorRoleYouShade
	}
	setSource(cr, role(shade))
	cr.SetLineWidth(2.6)
	if t.head {
		cr.SetLineCap(cairo.LineCapRound)
		end := 26.0
		if t.line == t.region.LastLine {
			end = 21
		}
		cr.MoveTo(7, 5)
		cr.CurveTo(7, 11, 3, 11, 3, 17)
		cr.LineTo(3, end)
		cr.Stroke()
		for _, stroke := range []struct {
			color uint32
			width float64
		}{{bg, 5}, {role(generated.ColorRoleMinga), 2.6}} {
			setSource(cr, stroke.color)
			cr.SetLineWidth(stroke.width)
			cr.MoveTo(3, 5)
			cr.CurveTo(3, 11, 7, 11, 7, 17)
			cr.LineTo(7, end)
			cr.Stroke()
		}
		return
	}
	end := 26.0
	if t.line == t.region.LastLine {
		end = 19
		cr.SetLineCap(cairo.LineCapRound)
	}
	cr.MoveTo(3, 0)
	cr.LineTo(3, end)
	cr.Stroke()
	setSource(cr, role(generated.ColorRoleMinga))
	cr.MoveTo(7, 0)
	cr.LineTo(7, end)
	cr.Stroke()
}

type paintedTwist struct {
	cell foldCell
	head protocol.AuthoredGutterRegion
}

func (p presentedPane) twistAt(x, y float64) paintedTwist {
	if p.token == 0 || p.rowHeight <= 0 || y < float64(p.textY) || y >= float64(p.textEnd) {
		return paintedTwist{}
	}
	i := int((y - float64(p.textY)) / float64(p.rowHeight))
	if i >= len(p.rows) {
		return paintedTwist{}
	}
	t := p.rows[i].twist
	if x < float64(t.cell.left) || x >= float64(t.cell.right) {
		return paintedTwist{}
	}
	return t
}

func (p presentedPane) twistPacket(button byte, x, y float64) ([]byte, bool) {
	t := p.twistAt(x, y)
	if t.head.Unit != 0 && (button == 0 || button == 2) {
		row := uint16(clamp((p.top+int(y))/p.rowHeight, 0, 65535))
		col := uint16(clamp((p.left+int(x))/p.cellWidth, 0, 65535))
		return protocol.EncodeGUIReviewRibbonAct(p.window.ID, p.authorshipRevision, t.head, row, col), true
	}
	// A secondary press on passive ink must not become a source action.
	return nil, t.cell.right != 0 && button == 2
}
