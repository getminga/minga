package main

import (
	"math"
	"strings"
	"unicode/utf8"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	sharedreview "github.com/getminga/minga/go/internal/review"
)

type reviewTarget = sharedreview.Target
type reviewState = sharedreview.State

// This runs last in prepareScene, after every other surface has been validated.
// The shared sparse store can then commit without rebuilding its resident maps.
func prepareReviews(previous map[uint16]reviewState, candidate *frame.Candidate) (map[uint16]reviewState, error) {
	plan, err := sharedreview.Prepare(previous, candidate)
	if err != nil {
		return nil, err
	}
	return plan.Commit(), nil
}

type reviewBodyRow struct {
	node          generated.TaskReviewNode
	row           protocol.WindowRow
	index, offset int
	columns       columnOffsets
}

func reviewAnchor(window protocol.WindowContent, rows frame.Rows) int {
	index, ok := rows.AnchorRank(window.Scroll)
	if !ok || !rows.Complete() {
		index = rows.LowerBoundBufferLine(window.Geometry.ViewportTop) + int(window.Geometry.VisualRowOffset)
	}
	return rows.Hidden().RankAtOrAfter(index)
}

func reviewBodyRows(r reviewState, window protocol.WindowContent, rows frame.Rows, capacity int) []reviewBodyRow {
	visible, indices := rows.VisibleRows(reviewAnchor(window, rows), capacity)
	body := make([]reviewBodyRow, 0, len(visible))
	for offset, row := range visible {
		if node, ok := r.ByLine[row.BufferLine]; ok && !sharedreview.IsPinned(node) && row.SourceLines > 0 {
			body = append(body, reviewBodyRow{node: node, row: row, index: indices[offset], offset: offset})
		}
	}
	return body
}

func reviewToolbar(r reviewState) (titles, actions []generated.TaskReviewNode) {
	for _, line := range r.PinnedLines() {
		node := r.Pinned[line]
		if node.Kind == generated.TaskReviewNodeKindHeader {
			titles = append(titles, node)
		} else {
			actions = append(actions, node)
		}
	}
	return
}

// Native row pitch, independent of code's line spacing. The physical pane is
// still exactly the split allocated by BEAM; only capacity is reported back.
func reviewRowPitch(editorRowHeight int) int { return max(24, editorRowHeight) }

type reviewFit struct {
	window     uint16
	generation uint64
	cols, rows uint16
}

func measureReview(target reviewTarget, width, height, cellWidth, pitch, headerRows int) reviewFit {
	return reviewFit{target.Window, target.Generation,
		uint16(min(65535, max(0, width-2*cellWidth)/max(cellWidth, 1))),
		uint16(min(65535, max(0, height-headerRows*pitch)/max(pitch, 1)))}
}

// Review is a child of a fixed pane layer; GTK can allocate its whole
// requested size even when the root clips it behind the window or a drawer.
// Only the intersection with the currently visible editor body can witness
// a decision or contribute to fit.
type reviewAperture struct {
	width, height int
}

func visibleReviewAperture(rect protocol.Rect, cellWidth, rowHeight, width, height, rootWidth, bodyHeight int) reviewAperture {
	x, y, w, h := gridBounds(rect, cellWidth, rowHeight)
	return reviewAperture{
		max(0, min(width, w, rootWidth-x)),
		max(0, min(height, h, bodyHeight-y)),
	}
}

func (f *frontend) reviewAperture(id uint16, width, height int) reviewAperture {
	return visibleReviewAperture(f.scene.Windows[id].Geometry.TotalRect, f.cellWidth, f.rowHeight,
		width, height, f.width, max(0, f.height-f.nativeFooterHeight()))
}

// Modal chrome owns the interaction until dismissed. Its native widgets may
// extend well beyond the editor-grid rectangle (for example a minibuffer
// candidate list), so no Review offer is admissible while it is visible.
func reviewModalVisible(chrome map[byte]protocol.ChromePayload) bool {
	return chrome[generated.OPGuiPicker].Picker.Visible ||
		chrome[generated.OPGuiWhichKey].Which.Visible ||
		chrome[generated.OPGuiActMenu].ActMenu.Visible != 0 ||
		chrome[generated.OPGuiMinibuffer].Mini.Visible ||
		chrome[generated.OPGuiEmptyState].EmptyState.Visible
}

type reviewHit struct {
	x, y, width, height int
	line                uint32
	field               uint16
	action              byte
	bulk                bool
}

type reviewPaint struct {
	target          reviewTarget
	selected        uint32
	focusGeneration uint64
	aperture        reviewAperture
	single, bulk    bool
	hits            []reviewHit
}

func (p reviewPaint) current(target reviewTarget, aperture reviewAperture, modal bool) bool {
	return !modal && target.Generation != 0 && p.target == target && aperture == p.aperture &&
		aperture.width > 0 && aperture.height > 0
}

func (p reviewPaint) contains(x, y float64) bool {
	return x >= 0 && y >= 0 && x < float64(p.aperture.width) && y < float64(p.aperture.height)
}

// A selection hit may be on an abbreviated field, but a decision needs a
// complete, meaningful location or description from the selected change.
func (p *reviewPaint) recordField(node generated.TaskReviewNode, index int, text string, x, y, width, height, room, pitch, cellWidth int, bulk bool) {
	field := node.Fields[index]
	if field.Action == 0 || width <= 0 || room <= 0 || strings.TrimSpace(text) == "" {
		return
	}
	if width <= room || room >= 2*cellWidth {
		p.hits = append(p.hits, reviewHit{x, y, min(width, room), pitch, node.Line, uint16(index), field.Action, bulk})
	}
	if node.Kind == generated.TaskReviewNodeKindChange && node.Line == p.selected && p.target.Offer != 0 &&
		field.Action == protocol.TaskReviewSelect && width <= room && height <= pitch &&
		(field.Role == generated.TaskReviewFieldRolePosition || field.Role == generated.TaskReviewFieldRoleCurrent) {
		p.single = true
	}
}

func (p reviewPaint) fieldPacket(hit reviewHit) []byte {
	if p.target.Generation == 0 || hit.action == 0 || hit.action == protocol.TaskReviewSelectedCommand && (!p.single || p.target.Offer == 0) || hit.bulk && p.target.Offer == 0 {
		return nil
	}
	offer := p.target.Offer
	if !p.single && !hit.bulk {
		offer = 0
	}
	return protocol.EncodeTaskReviewField(p.target.Window, p.target.Generation, offer, hit.line, hit.field)
}

func (p reviewPaint) decision(kind byte) []byte {
	if p.target.Offer == 0 || kind == protocol.TaskReviewKeepAll && !p.bulk || kind != protocol.TaskReviewKeepAll && !p.single {
		return nil
	}
	return protocol.EncodeTaskReviewDecision(p.target.Window, p.target.Generation, p.target.Offer, kind)
}

func reviewDecisionKind(r rune) byte {
	switch r {
	case 'y':
		return protocol.TaskReviewKeep
	case 'n':
		return protocol.TaskReviewReject
	case 'Y':
		return protocol.TaskReviewKeepAll
	default:
		return 0
	}
}

// Called before the editor's raw key dispatch. Even a not-yet-drawn Review
// consumes decision keys; it cannot approve a freshly replaced offer unseen.
func (f *frontend) reviewKey(r rune, mods byte, repeated bool) bool {
	kind := reviewDecisionKind(r)
	if kind == 0 || mods != 0 {
		return false
	}
	owner := f.owner()
	status := f.scene.chrome[generated.OPGuiStatusBar].Status
	if owner.Surface != 0 || owner.Responder != 0 || status.Mode != 0 || status.PendingKeys != "" ||
		reviewModalVisible(f.scene.chrome) {
		return false
	}
	review, ok := f.scene.reviews[uint16(owner.WindowID)]
	if !ok || owner.WindowID != uint32(review.Target.Window) || review.EmptyActions > 0 {
		return false
	}
	if repeated {
		return true
	}
	if v := f.reviewViews[review.Target.Window]; v != nil && f.window.IsActive() && v.view.HasFocus() {
		if packet := v.currentPaint().decision(kind); packet != nil {
			f.send(packet)
		}
	}
	return true
}

type reviewView struct {
	frontend *frontend
	view     *gtk.DrawingArea
	id       uint16
	paint    reviewPaint
	wheel    float64
}

// A frame or root allocation change invalidates every old draw witness,
// even if the replacement frame's Review offer will stay the same.
func (f *frontend) invalidateReviewPaint() {
	for _, v := range f.reviewViews {
		v.paint = reviewPaint{}
		v.view.QueueDraw()
	}
}

func (v *reviewView) currentPaint() reviewPaint {
	f := v.frontend
	state, mounted := f.scene.reviews[v.id]
	if mounted && v.paint.current(state.Target, f.reviewAperture(v.id, v.view.Width(), v.view.Height()), reviewModalVisible(f.scene.chrome)) {
		return v.paint
	}
	return reviewPaint{}
}

func (f *frontend) publishReviews() {
	for id, view := range f.reviewViews {
		if _, exists := f.scene.reviews[id]; !exists {
			if f.input.widget == view.view {
				f.input.detach()
			}
			f.fixed.Remove(view.view)
			delete(f.reviewViews, id)
		}
	}
	if len(f.scene.reviews) == 0 {
		f.reviewFit = reviewFit{}
		return
	}
	if f.reviewViews == nil {
		f.reviewViews = make(map[uint16]*reviewView)
	}
	for id := range f.scene.reviews {
		v := f.reviewViews[id]
		if v == nil {
			v = f.newReviewView(id)
			f.reviewViews[id] = v
			f.fixed.Put(v.view, 0, 0)
		}
		x, y, w, h := gridBounds(f.scene.Windows[id].Geometry.TotalRect, f.cellWidth, f.rowHeight)
		v.view.SetSizeRequest(max(1, w), max(1, h))
		f.fixed.Move(v.view, float64(x), float64(y))
		// The next draw is the receipt for its geometry and decision offer.
		v.paint = reviewPaint{}
		v.view.QueueDraw()
		if f.owner().WindowID == uint32(id) {
			f.window.SetTitle(reviewTitle(f.scene, f.scene.reviews[id]))
		}
	}
}

func reviewTitle(scene scene, state reviewState) string {
	// The source pane owns the title facts only while its exact source
	// selection is mounted. A stale previous source title must disappear.
	if state.Selected != protocol.TaskReviewNoSelection {
		for _, window := range scene.Windows {
			if window.ReviewSource.Ordinal == 0 || window.FileIdentity.Basename == "" {
				continue
			}
			title := window.FileIdentity.Basename + " review"
			if window.FileIdentity.Directory != "" {
				title += " · " + window.FileIdentity.Directory
			}
			return title
		}
	}
	return "Review"
}

func (f *frontend) newReviewView(id uint16) *reviewView {
	v := &reviewView{frontend: f, id: id, view: newAccessibleEditor()}
	v.view.SetFocusable(true)
	v.view.SetOverflow(gtk.OverflowHidden)
	v.view.SetDrawFunc(v.draw)
	click := gtk.NewGestureClick()
	click.SetButton(1)
	click.ConnectPressed(func(_ int, x, y float64) {
		paint := v.currentPaint()
		if paint.target.Generation == 0 || !paint.contains(x, y) {
			return
		}
		for _, hit := range paint.hits {
			if x >= float64(hit.x) && x < float64(hit.x+hit.width) && y >= float64(hit.y) && y < float64(hit.y+hit.height) {
				if packet := paint.fieldPacket(hit); packet != nil {
					f.send(packet)
				}
				return
			}
		}
		if paint.focusGeneration != 0 {
			f.send(protocol.EncodeGUIFocusWindow(id, paint.focusGeneration))
		}
	})
	v.view.AddController(click)
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical)
	wheel.ConnectScroll(func(_, dy float64) bool {
		if v.currentPaint().target.Generation == 0 {
			return true
		}
		if wheel.Unit() == gdk.ScrollUnitSurface {
			dy /= float64(reviewRowPitch(f.rowHeight))
		} else {
			dy *= 3
		}
		v.wheel += dy
		delta := clamp(int(math.Trunc(v.wheel)), -32767, 32767)
		v.wheel -= float64(delta)
		if delta != 0 {
			direction := byte(0)
			if delta < 0 {
				direction, delta = 1, -delta
			}
			f.send(protocol.EncodeScrollBatch(id, int16(delta), direction))
		}
		return true
	})
	v.view.AddController(wheel)
	return v
}

func (v *reviewView) role(role generated.ColorRole, fallback uint32) uint32 {
	return v.frontend.fixtureColor(byte(role), fallback)
}

func (v *reviewView) ink(field generated.TaskReviewField) uint32 {
	f := v.frontend
	fg := f.fixtureColor(themeEditorFG, 0xe5e5e5)
	switch field.Role {
	case generated.TaskReviewFieldRoleMeta, generated.TaskReviewFieldRoleConnector, generated.TaskReviewFieldRolePosition, generated.TaskReviewFieldRoleSection, generated.TaskReviewFieldRoleAction:
		return v.role(generated.ColorRoleTextMuted, f.fixtureColor(themeGutterFG, fg))
	case generated.TaskReviewFieldRoleDone, generated.TaskReviewFieldRoleAdded, generated.TaskReviewFieldRoleAddition, generated.TaskReviewFieldRoleKeepKey:
		return v.role(generated.ColorRoleDone, f.fixtureColor(themeGitAdded, fg))
	case generated.TaskReviewFieldRoleRemoved, generated.TaskReviewFieldRoleRemoval, generated.TaskReviewFieldRoleRejectKey:
		return v.role(generated.ColorRoleFailure, f.fixtureColor(themeGitDeleted, fg))
	case generated.TaskReviewFieldRoleBlocked:
		return v.role(generated.ColorRoleWarning, fg)
	case generated.TaskReviewFieldRoleCurrent, generated.TaskReviewFieldRoleKey, generated.TaskReviewFieldRolePrimaryKey, generated.TaskReviewFieldRolePrimaryAction:
		return v.role(generated.ColorRoleMinga, fg)
	case generated.TaskReviewFieldRoleState:
		if state, ok := generated.SpineStateFromWire(field.State); ok {
			return v.role(state.Token().Role, fg)
		}
	}
	return v.role(generated.ColorRoleText, fg)
}

func reviewKeyRole(role generated.TaskReviewFieldRole) bool {
	return role == generated.TaskReviewFieldRoleKey || role == generated.TaskReviewFieldRolePrimaryKey || role == generated.TaskReviewFieldRoleKeepKey || role == generated.TaskReviewFieldRoleRejectKey
}

func reviewMonoField(kind generated.TaskReviewNodeKind, role generated.TaskReviewFieldRole) bool {
	if kind == generated.TaskReviewNodeKindHeader || reviewKeyRole(role) {
		return true
	}
	switch role {
	case generated.TaskReviewFieldRolePlain, generated.TaskReviewFieldRoleFile, generated.TaskReviewFieldRolePosition,
		generated.TaskReviewFieldRoleHunk, generated.TaskReviewFieldRoleAdded, generated.TaskReviewFieldRoleRemoved,
		generated.TaskReviewFieldRoleDiffCode, generated.TaskReviewFieldRoleConnector:
		return true
	default:
		return false
	}
}

func (v *reviewView) layout(kind generated.TaskReviewNodeKind, field generated.TaskReviewField, text string, row *reviewBodyRow) *pango.Layout {
	l := v.view.CreatePangoLayout(text)
	// Inherit GTK's interface font for prose and labels; source, tree
	// indentation, paths and keys use the editor's monospaced font.
	if reviewMonoField(kind, field.Role) {
		l.SetFontDescription(v.frontend.font)
	}
	l.SetSingleParagraphMode(true)
	attrs := pango.NewAttrList()
	if field.Role == generated.TaskReviewFieldRoleTitle || field.Role == generated.TaskReviewFieldRoleSection || reviewKeyRole(field.Role) {
		attrs.Insert(pango.NewAttrWeight(pango.WeightBold))
	}
	if row != nil && len(row.columns) > 0 && text == field.Text && field.LastByte <= uint32(len(row.row.Text)) &&
		row.row.Text[field.FirstByte:field.LastByte] == field.Text {
		// Translate committed search spans through the original row's byte
		// range before native layout changes the field geometry.
		columns := row.columns
		bg := v.frontend.fixtureColor(themeEditorBG, v.frontend.scene.background)
		shade := v.role(generated.ColorRoleMingaShade, bg)
		for _, span := range row.row.Spans {
			if span.BG == 0 || span.BG == bg || span.BG == shade {
				continue
			}
			start := max(int(field.FirstByte), columns.byteAt(int(span.StartCol))) - int(field.FirstByte)
			end := min(int(field.LastByte), columns.byteAt(int(span.EndCol))) - int(field.FirstByte)
			if start >= end {
				continue
			}
			attr := pango.NewAttrBackground(rgb(span.BG))
			attr.SetStartIndex(uint(start))
			attr.SetEndIndex(uint(end))
			attrs.Insert(attr)
		}
	}
	l.SetAttributes(attrs)
	return l
}

func (v *reviewView) drawField(cr *cairo.Context, p *reviewPaint, node generated.TaskReviewNode, index int, text string, layout *pango.Layout, x, y, room, pitch int, disabled, bulk bool) int {
	if room <= 0 || text == "" {
		return 0
	}
	field := node.Fields[index]
	width, h := layout.PixelSize()
	w := width
	if w > room {
		layout.SetWidth(room * pangoScale)
		if field.Role == generated.TaskReviewFieldRoleFile {
			layout.SetEllipsize(pango.EllipsizeMiddle)
		} else {
			layout.SetEllipsize(pango.EllipsizeEnd)
		}
		w = room
	}
	color := v.ink(field)
	if disabled {
		color = v.role(generated.ColorRoleTextMuted, color)
	}
	cr.Save()
	cr.Rectangle(float64(x), float64(y), float64(w), float64(pitch))
	cr.Clip()
	setSource(cr, color)
	cr.MoveTo(float64(x), float64(y+max(0, (pitch-h)/2)))
	showLayout(cr, layout)
	cr.Restore()
	p.recordField(node, index, text, x, y, width, h, room, pitch, v.frontend.cellWidth, bulk)
	return w
}

func (v *reviewView) drawNode(cr *cairo.Context, p *reviewPaint, state reviewState, node generated.TaskReviewNode, row *reviewBodyRow, x, y, end, pitch int) {
	selected := node.Line == state.Selected
	trailing := len(node.Fields)
	trailingWidth := 0
	var trailingLayouts []*pango.Layout
	if node.Kind == generated.TaskReviewNodeKindFile {
		path := false
		for i, field := range node.Fields {
			if path && (field.Role == generated.TaskReviewFieldRoleMeta || field.Role == generated.TaskReviewFieldRoleAddition || field.Role == generated.TaskReviewFieldRoleRemoval) {
				trailing = min(trailing, i)
			}
			if i >= trailing {
				layout := v.layout(node.Kind, field, field.Text, row)
				trailingLayouts = append(trailingLayouts, layout)
				w, _ := layout.PixelSize()
				trailingWidth += w
			}
			path = path || field.Role == generated.TaskReviewFieldRoleFile
		}
	}
	trailingWidth = min(trailingWidth, max(0, (end-x)/2))
	mainEnd := end - trailingWidth
	if trailingWidth > 0 {
		mainEnd -= v.frontend.cellWidth
	}
	if selected && node.Kind == generated.TaskReviewNodeKindChange && end-x >= 24*v.frontend.cellWidth {
		current := generated.TaskReviewField{Role: generated.TaskReviewFieldRoleCurrent, Text: "current"}
		l := v.layout(node.Kind, current, current.Text, nil)
		w, h := l.PixelSize()
		setSource(cr, v.ink(current))
		cr.MoveTo(float64(end-w), float64(y+max(0, (pitch-h)/2)))
		showLayout(cr, l)
		mainEnd -= w + v.frontend.cellWidth
	}
	for i, field := range node.Fields {
		limit := mainEnd
		if i >= trailing {
			limit = end
			if i == trailing {
				x = max(x, end-trailingWidth)
			}
		}
		text := field.Text
		if field.Role == generated.TaskReviewFieldRoleConnector {
			if field.Action == protocol.TaskReviewDisclose {
				text = "▾ "
				if state.Closed[node.Line] {
					text = "▸ "
				}
			} else if selected && node.Kind == generated.TaskReviewNodeKindChange {
				text = "  › "
			}
		}
		if limit <= x || text == "" {
			continue
		}
		var layout *pango.Layout
		if i >= trailing {
			layout = trailingLayouts[i-trailing]
		} else {
			layout = v.layout(node.Kind, field, text, row)
		}
		x += v.drawField(cr, p, node, i, text, layout, x, y, limit-x, pitch, false, false)
	}
}

// A toolbar action is admitted only if its key and label fit as a complete
// pair. Reserve Close first and then decisions, but paint admitted pairs in
// the document's original order.
type reviewActionPair struct {
	node                   generated.TaskReviewNode
	key, label, width      int
	keyLayout, labelLayout *pango.Layout
}

func reviewActionPriority(key string) int {
	switch key {
	case "q":
		return 0
	case "y", "n", "=":
		return 1
	case "Y":
		return 2
	default:
		return 3
	}
}

func visibleReviewActions(pairs []reviewActionPair, room, gap int) []reviewActionPair {
	show := make([]bool, len(pairs))
	used := 0
	for priority := 0; priority <= 3; priority++ {
		for i, pair := range pairs {
			if reviewActionPriority(pair.node.Fields[pair.key].Text) == priority && used+pair.width <= room {
				show[i] = true
				used += pair.width + gap
			}
		}
	}
	visible := pairs[:0]
	for i, pair := range pairs {
		if show[i] {
			visible = append(visible, pair)
		}
	}
	return visible
}

func (v *reviewView) drawActions(cr *cairo.Context, p *reviewPaint, nodes []generated.TaskReviewNode, x, y, end, pitch int) {
	var pairs []reviewActionPair
	for _, node := range nodes {
		for i, field := range node.Fields {
			if !reviewKeyRole(field.Role) || field.Action == 0 {
				continue
			}
			label := -1
			for j := i + 1; j < len(node.Fields) && !reviewKeyRole(node.Fields[j].Role); j++ {
				if node.Fields[j].Role == generated.TaskReviewFieldRoleAction || node.Fields[j].Role == generated.TaskReviewFieldRolePrimaryAction {
					label = j
					break
				}
			}
			keyLayout := v.layout(node.Kind, field, field.Text, nil)
			w, h := keyLayout.PixelSize()
			if h > pitch {
				continue
			}
			var labelLayout *pango.Layout
			if label >= 0 {
				f := node.Fields[label]
				labelLayout = v.layout(node.Kind, f, f.Text, nil)
				full, h := labelLayout.PixelSize()
				if h > pitch {
					continue
				}
				w += full
			}
			pairs = append(pairs, reviewActionPair{
				node: node, key: i, label: label, width: w, keyLayout: keyLayout, labelLayout: labelLayout,
			})
		}
	}
	gap := v.frontend.cellWidth
	for _, pair := range visibleReviewActions(pairs, end-x, gap) {
		field := pair.node.Fields[pair.key]
		bulk := field.Action == protocol.TaskReviewCommand && field.Role == generated.TaskReviewFieldRoleKey && field.Text == "Y"
		disabled := field.Action == protocol.TaskReviewSelectedCommand && !p.single || bulk && p.target.Offer == 0
		before := len(p.hits)
		x += v.drawField(cr, p, pair.node, pair.key, field.Text, pair.keyLayout, x, y, end-x, pitch, disabled, bulk)
		if pair.label >= 0 {
			x += v.drawField(cr, p, pair.node, pair.label, pair.node.Fields[pair.label].Text, pair.labelLayout, x, y, end-x, pitch, disabled, bulk)
		}
		if bulk && len(p.hits) > before {
			p.bulk = true
		}
		x += gap
	}
}

func (v *reviewView) draw(view *gtk.DrawingArea, cr *cairo.Context, width, height int) {
	f := v.frontend
	state, mounted := f.scene.reviews[v.id]
	if !mounted {
		v.paint = reviewPaint{}
		return
	}
	window := f.scene.Windows[v.id]
	aperture := f.reviewAperture(v.id, width, height)
	width, height = aperture.width, aperture.height
	if width == 0 || height == 0 {
		v.paint = reviewPaint{}
		return
	}
	pitch, inset := reviewRowPitch(f.rowHeight), f.cellWidth
	titles, actions := reviewToolbar(state)
	inline := state.EmptyActions > 0 && len(titles) > 0
	headerRows := len(titles)
	if !inline && len(actions) > 0 {
		headerRows++
	}
	fit := measureReview(state.Target, width, height, f.cellWidth, pitch, headerRows)
	rows := f.scene.Rows[v.id]
	body := reviewBodyRows(state, window, rows, int(fit.rows))
	paint := reviewPaint{target: state.Target, selected: state.Selected, focusGeneration: window.AccessibilityGeneration, aperture: aperture}
	bg := v.role(generated.ColorRoleSurface, f.scene.background)
	fill(cr, bg, 0, 0, float64(width), float64(height))
	selectedFile := state.SelectedFile()
	cursorOffset := -1
	if cursor := f.scene.Semantics[v.id]; cursor != nil {
		if c := cursor.Cursor; c.Eligible {
			for _, row := range body {
				if row.index == int(c.Row) {
					cursorOffset = row.offset
					break
				}
			}
		}
	} else if window.CursorVisible {
		cursorOffset = int(window.CursorRow)
	}
	if selectedFile == "" {
		for _, row := range body {
			if row.offset == cursorOffset && row.node.Kind == generated.TaskReviewNodeKindFile {
				selectedFile = row.node.ID
				break
			}
		}
	}
	var accessibility strings.Builder
	caret := 0
	for _, title := range titles {
		for _, field := range title.Fields {
			accessibility.WriteString(field.Text)
		}
		accessibility.WriteByte('\n')
	}
	for _, action := range actions {
		for _, field := range action.Fields {
			accessibility.WriteString(field.Text)
		}
		accessibility.WriteByte('\n')
	}
	for _, row := range body {
		node := row.node
		if len(row.row.Spans) > 0 {
			row.columns = textColumns(row.row.Text)
		}
		y := (headerRows + row.offset) * pitch
		if node.Kind == generated.TaskReviewNodeKindFile && node.ID == selectedFile || node.Kind == generated.TaskReviewNodeKindEmptyAction && cursorOffset == row.offset {
			fill(cr, v.role(generated.ColorRoleMingaShade, f.fixtureColor(themeSelectionBG, bg)), float64(inset/2), float64(y), float64(max(0, width-inset)), float64(pitch))
		} else if node.Kind == generated.TaskReviewNodeKindDiff {
			for _, field := range node.Fields {
				if field.Role == generated.TaskReviewFieldRoleAdded || field.Role == generated.TaskReviewFieldRoleRemoved {
					color := v.ink(field)
					cr.SetSourceRGBA(float64(color>>16&255)/255, float64(color>>8&255)/255, float64(color&255)/255, .12)
					cr.Rectangle(0, float64(y), float64(width), float64(pitch))
					cr.Fill()
					break
				}
			}
		}
		v.drawNode(cr, &paint, state, node, &row, inset, y, width-inset, pitch)
		if row.offset == cursorOffset {
			caret = utf8.RuneCountInString(accessibility.String())
		}
		for _, field := range node.Fields {
			accessibility.WriteString(field.Text)
		}
		accessibility.WriteByte('\n')
	}
	if headerRows > 0 {
		fill(cr, v.role(generated.ColorRoleSurfaceRaised, bg), 0, 0, float64(width), float64(min(height, headerRows*pitch)))
		for i, node := range titles {
			if (i+1)*pitch > height {
				break
			}
			end := width - inset
			if inline && i == len(titles)-1 {
				end = width / 2
			}
			v.drawNode(cr, &paint, state, node, nil, inset, i*pitch, end, pitch)
		}
		if len(actions) > 0 {
			x, y := inset, len(titles)*pitch
			if inline {
				x, y = width/2, (len(titles)-1)*pitch
			}
			// A clipped partial header must not witness a decision.
			if y+pitch <= height {
				v.drawActions(cr, &paint, actions, x, y, width-inset, pitch)
			}
		}
		fill(cr, v.role(generated.ColorRoleBorder, bg), 0, float64(min(height, headerRows*pitch)-1), float64(width), 1)
	}
	if f.owner().Surface == 0 && f.owner().WindowID == uint32(v.id) {
		fill(cr, v.role(generated.ColorRoleFocus, 0x6cb8f5), 0, 0, float64(width), 1)
	}
	if reviewModalVisible(f.scene.chrome) {
		v.paint = reviewPaint{}
	} else {
		v.paint = paint
	}
	updateAccessibleEditor(view, "Review", accessibility.String(), caret, -1, -1)
	if fit.cols > 0 && fit.rows > 0 && f.reviewFit != fit && f.send(protocol.EncodeTaskReviewFit(fit.window, fit.generation, fit.cols, fit.rows)) {
		f.reviewFit = fit
	}
}
