package main

import (
	"bytes"
	"fmt"
	"html"
	"net/url"
	"reflect"
	"slices"
	"strings"

	coreglib "github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/transcript"
)

const conversationSurfaceID = 4

// An occurrence survives an in-place revision and same-epoch replacement,
// even when its ID is zero or another occurrence has the same ID.
type transcriptOccurrence struct{ _ byte }

type transcriptEntry struct {
	slot    *transcriptOccurrence
	message *protocol.AgentChatMessage
}

func newTranscriptEntry(message protocol.AgentChatMessage) transcriptEntry {
	return transcriptEntry{new(transcriptOccurrence), &message}
}

// The committed resident store keeps stable ordinals. A candidate overlays only
// changed cells and occurrence indexes; committing it cannot fail. No changes
// reach either the store or its mounted presentation until the frame is admitted.
type transcriptData struct {
	epoch      uint32
	first, end int
	truncated  bool
	messages   map[int]transcriptEntry
	byID       map[uint32][]int
	revision   uint64
	changed    map[int]transcriptEntry
}

type transcriptPlan struct {
	first, end int
	truncated  bool
	cells      map[int]transcriptEntry
	ids        map[uint32][]int
}

type transcriptState struct {
	data    *transcriptData
	pending *transcriptPlan
}

func (s transcriptState) prepare(update protocol.AgentTranscript) (transcriptState, error) {
	var epoch uint32
	if s.data != nil {
		epoch = s.data.epoch
	}
	if reason := transcript.Validate(update, s.data != nil, epoch, uint64(s.end()-s.first())); reason != transcript.Admitted {
		return transcriptState{}, fmt.Errorf("resident conversation transcript: %s", reason)
	}
	if update.FullReplace() {
		d := &transcriptData{epoch: update.Epoch, end: len(update.Messages), truncated: update.Truncated,
			messages: make(map[int]transcriptEntry, len(update.Messages)), byID: make(map[uint32][]int)}
		if s.data != nil && s.data.epoch == update.Epoch {
			s.matchReplacement(d, update.Messages)
		}
		for i, msg := range update.Messages {
			if d.messages[i].slot == nil {
				d.messages[i] = newTranscriptEntry(msg)
			}
			if msg.ID != 0 {
				d.byID[msg.ID] = append(d.byID[msg.ID], i)
			}
		}
		return transcriptState{data: d}, nil
	}
	if s.pending == nil {
		s.pending = &transcriptPlan{first: s.data.first, end: s.data.end, truncated: s.data.truncated,
			cells: make(map[int]transcriptEntry), ids: make(map[uint32][]int)}
	}
	p := s.pending
	first := p.first + int(update.TrimFront)
	end := first + int(update.BaseCount)
	for i := p.first; i < first; i++ {
		s.remove(i)
	}
	for i := end; i < p.end; i++ {
		s.remove(i)
	}
	p.first, p.end, p.truncated = first, end, update.Truncated
	for _, msg := range update.Messages {
		if i, exists := transcript.AppendTarget(msg.ID, func(id uint32) (int, bool) {
			ids := s.occurrences(id)
			if len(ids) == 0 {
				return 0, false
			}
			return ids[0], true
		}); exists {
			entry := s.entry(i)
			if !reflect.DeepEqual(*entry.message, msg) {
				entry.message = &msg
				p.cells[i] = entry
			}
			continue
		}
		p.cells[p.end] = newTranscriptEntry(msg)
		if msg.ID != 0 {
			p.ids[msg.ID] = append(s.mutableOccurrences(msg.ID), p.end)
		}
		p.end++
	}
	return s, nil
}

// Same-position exact matches reserve first, then remaining exact
// occurrences, then nonzero-ID revisions, as in the TUI resident store.
// Only a full replacement visits the entire resident history.
func (s transcriptState) matchReplacement(d *transcriptData, messages []protocol.AgentChatMessage) {
	used := make(map[int]bool, len(messages))
	for i, msg := range messages {
		old := s.first() + i
		if old < s.end() && reflect.DeepEqual(*s.message(old), msg) {
			d.messages[i] = s.entry(old)
			used[old] = true
		}
	}
	// The common text fields are comparable without copying their payload.
	type matchKey struct {
		id                          uint32
		kind                        byte
		text, name, summary, result string
	}
	key := func(m protocol.AgentChatMessage) matchKey {
		return matchKey{m.ID, m.Kind, m.Text, m.Name, m.Summary, m.Result}
	}
	exact := make(map[matchKey][]int)
	for i := s.first(); i < s.end(); i++ {
		if !used[i] {
			k := key(*s.message(i))
			exact[k] = append(exact[k], i)
		}
	}
	for i, msg := range messages {
		if d.messages[i].slot != nil {
			continue
		}
		k := key(msg)
		for j, old := range exact[k] {
			if reflect.DeepEqual(*s.message(old), msg) {
				d.messages[i] = s.entry(old)
				used[old] = true
				if j == 0 {
					exact[k] = exact[k][1:]
				} else {
					exact[k] = slices.Delete(exact[k], j, j+1)
				}
				break
			}
		}
	}
	byID := make(map[uint32][]int)
	for i := s.first(); i < s.end(); i++ {
		if id := s.message(i).ID; id != 0 && !used[i] {
			byID[id] = append(byID[id], i)
		}
	}
	for i, msg := range messages {
		if candidates := byID[msg.ID]; d.messages[i].slot == nil && len(candidates) > 0 {
			entry := s.entry(candidates[0])
			entry.message = &msg
			d.messages[i] = entry
			byID[msg.ID] = candidates[1:]
		}
	}
}

func (s transcriptState) first() int {
	if s.pending != nil {
		return s.pending.first
	}
	if s.data == nil {
		return 0
	}
	return s.data.first
}

func (s transcriptState) end() int {
	if s.pending != nil {
		return s.pending.end
	}
	if s.data == nil {
		return 0
	}
	return s.data.end
}

func (s transcriptState) message(i int) *protocol.AgentChatMessage {
	return s.entry(i).message
}

func (s transcriptState) entry(i int) transcriptEntry {
	if s.pending != nil {
		if entry, ok := s.pending.cells[i]; ok {
			return entry
		}
	}
	if s.data == nil {
		return transcriptEntry{}
	}
	return s.data.messages[i]
}

func (s transcriptState) occurrences(id uint32) []int {
	if s.pending != nil {
		if ids, ok := s.pending.ids[id]; ok {
			return ids
		}
	}
	return s.data.byID[id]
}

func (s transcriptState) mutableOccurrences(id uint32) []int {
	if ids, ok := s.pending.ids[id]; ok {
		return ids
	}
	ids := slices.Clone(s.data.byID[id])
	s.pending.ids[id] = ids
	return ids
}

func (s transcriptState) remove(i int) {
	msg := s.message(i)
	if msg.ID != 0 {
		ids := s.mutableOccurrences(msg.ID)
		at, _ := slices.BinarySearch(ids, i)
		s.pending.ids[msg.ID] = slices.Delete(ids, at, at+1)
	}
	s.pending.cells[i] = transcriptEntry{}
}

func (s *transcriptState) commit() {
	p, d := s.pending, s.data
	if p == nil {
		return
	}
	for i, entry := range p.cells {
		if entry.slot == nil {
			delete(d.messages, i)
		} else {
			d.messages[i] = entry
		}
	}
	for id, occurrences := range p.ids {
		if len(occurrences) == 0 {
			delete(d.byID, id)
		} else {
			d.byID[id] = occurrences
		}
	}
	d.first, d.end, d.truncated = p.first, p.end, p.truncated
	d.revision++
	d.changed = p.cells
	s.pending = nil
}

// GTK owns the transcript's native scrolling and presentation. The composer is
// deliberately not a GtkEntry/TextView: its existing editor pane draws and hit
// tests the committed reserved prompt window at its BEAM-provided geometry.
type conversationView struct {
	header, footer         *gtk.Box
	headerClip, footerClip *gtk.ScrolledWindow
	title, model, hints    *gtk.Label
	scroll                 *gtk.ScrolledWindow
	list                   *gtk.ListBox
	question               *questionView
	notice, lifecycle      *gtk.ListBoxRow
	rows                   map[int]mountedConversationRow
	bySlot                 map[*transcriptOccurrence]mountedConversationRow
	first, end             int
	anchor                 conversationReadingAnchor
	pendingVisible         []conversationReadingAnchor
	restoring              bool
	clock                  *gdk.FrameClock
	paint                  coreglib.SignalHandle
	actions                []mountedConversationAction
	data                   *transcriptData
	revision               uint64
	chat                   protocol.AgentChat
	fit                    protocol.AgentPromptFit
	promptToken            uint64
	pinned                 bool
	bottom                 float64
	colors                 [5]uint32
}

type mountedConversationRow struct {
	transcriptEntry
	row *gtk.ListBoxRow
}

type conversationReadingAnchor struct {
	slot   *transcriptOccurrence
	offset float64
	rank   int
}

// Choose the first visible surviving occurrence, not its old absolute rank.
// If none survive, fall back to the closest surviving rank.
func reconcileConversationAnchor(candidates []conversationReadingAnchor, count int, survives func(*transcriptOccurrence) bool, at func(int) *transcriptOccurrence) conversationReadingAnchor {
	for _, candidate := range candidates {
		if survives(candidate.slot) {
			return candidate
		}
	}
	if count == 0 {
		return conversationReadingAnchor{}
	}
	rank := 0
	if len(candidates) != 0 {
		rank = clamp(candidates[0].rank, 0, count-1)
	}
	return conversationReadingAnchor{slot: at(rank), rank: rank}
}

func (f *frontend) conversationFocus() focusable {
	owner := f.owner()
	if owner.Responder != 0 || owner.Surface != 2 || f.chromeView.conversation == nil {
		return nil
	}
	if f.scene.chrome[generated.OPGuiAgentChat].AgentChat.InputFocused {
		if p := f.panes[protocol.AgentPromptWindowID]; p != nil {
			return p.view
		}
		return nil
	}
	if ui := f.chromeView.conversation; ui.question != nil && ui.question.model.Focused && ui.question.clip.Visible() {
		return ui.question.clip
	}
	return f.chromeView.conversation.scroll
}

// The same committed transcript owner as the TUI can preview scrolling. The
// input dispatcher still sends the original key to the BEAM.
func (f *frontend) scrollConversationKey(r rune, mods byte) {
	ui := f.chromeView.conversation
	owner := f.owner()
	if ui == nil || owner.Surface != 2 || owner.Responder != 0 || ui.chat.InputFocused || f.scene.questionFocused() {
		return
	}
	adjustment := ui.scroll.VAdjustment()
	var delta float64
	switch {
	case r == 'j' && mods == 0:
		delta = float64(f.rowHeight)
	case r == 'k' && mods == 0:
		delta = -float64(f.rowHeight)
	case r == 'd' && mods == protocol.ModCtrl:
		delta = adjustment.PageSize() / 2
	case r == 'u' && mods == protocol.ModCtrl:
		delta = -adjustment.PageSize() / 2
	case r == 57362 && mods == 0:
		delta = -adjustment.PageSize()
	case r == 57363 && mods == 0:
		delta = adjustment.PageSize()
	case (r == 'G' && (mods == 0 || mods == protocol.ModShift)) || (r == 'g' && mods == protocol.ModShift):
		ui.restoring = false
		ui.pinned = true
		adjustment.SetValue(ui.bottom)
		return
	default:
		return
	}
	ui.restoring = false
	adjustment.SetValue(adjustment.Value() + delta)
}

func (f *frontend) showConversation() {
	chat := f.scene.chrome[generated.OPGuiAgentChat].AgentChat
	body, ok := f.placement(conversationSurfaceID)
	ui := f.chromeView.conversation
	if !ok || !chat.Visible || body.Width == 0 || body.Height == 0 || f.cellWidth == 0 || f.rowHeight == 0 {
		if ui != nil {
			f.overlays.Remove(ui.headerClip)
			f.overlays.Remove(ui.scroll)
			if ui.question != nil {
				f.overlays.Remove(ui.question.clip)
				f.overlays.Remove(ui.question.queueClip)
			}
			f.overlays.Remove(ui.footerClip)
			f.chromeView.conversation = nil
		}
		return
	}
	if ui == nil {
		ui = f.newConversationView()
		f.chromeView.conversation = ui
		f.overlays.Put(ui.headerClip, 0, 0)
		f.overlays.Put(ui.scroll, 0, 0)
		f.overlays.Put(ui.footerClip, 0, 0)
	}
	x, y, w, h := gridBounds(body, f.cellWidth, f.rowHeight)
	prompt, hasPrompt := f.scene.Windows[protocol.AgentPromptWindowID]
	geometry := conversationBounds(y, h, f.rowHeight, prompt.Geometry.TotalRect, hasPrompt)
	// The two grid rows preceding the prompt belong to the composer.
	f.moveConversationWidget(ui.headerClip, x, y, w, geometry.header)
	f.moveConversationWidget(ui.footerClip, x, geometry.footerTop, w, geometry.footer)
	colors := [5]uint32{
		f.fixtureColor(byte(generated.ColorRoleYou), 0x6cb8f5),
		f.fixtureColor(byte(generated.ColorRoleMinga), 0xb98cf0),
		f.fixtureColor(byte(generated.ColorRoleTextMuted), 0xa5a39e),
		f.fixtureColor(byte(generated.ColorRoleNeedsYou), 0xf2b544),
		f.fixtureColor(byte(generated.ColorRoleText), 0xecebe8),
	}
	themeChanged := colors != ui.colors
	ui.colors = colors
	ui.updateTranscript(f, f.scene.transcript.data, themeChanged)
	promptToken := f.scene.presentations[protocol.AgentPromptWindowID]
	if !reflect.DeepEqual(ui.chat, chat) || ui.promptToken != promptToken || themeChanged {
		ui.updateChrome(f, chat, promptToken)
		ui.chat, ui.promptToken = chat, promptToken
	}
	ui.updateQuestion(f, chat.Question)
	transcriptHeight := geometry.transcript
	if question := ui.question; question != nil {
		cardHeight := question.height(w, transcriptHeight)
		transcriptHeight -= cardHeight
		f.moveConversationWidget(question.clip, x, y+geometry.header+transcriptHeight, w, cardHeight)
		queueTop := y + geometry.header + geometry.transcript
		queueHeight := 0
		if hasPrompt && chat.Question.QueueNote != "" {
			queueHeight = clamp(int(prompt.Geometry.TotalRect.Row)*f.rowHeight-queueTop, 0, conversationPromptGap*f.rowHeight)
		}
		f.moveConversationWidget(question.queueClip, x, queueTop, w, queueHeight)
	}
	f.moveConversationWidget(ui.scroll, x, y+geometry.header, w, transcriptHeight)
}

const conversationPromptGap = 2
const conversationReservedRows = 1 + 1 + conversationPromptGap + 1 // header, transcript, gap, footer

type conversationGeometry struct {
	header, transcript, footerTop, footer int
}

func conversationBounds(y, height, rowHeight int, prompt protocol.Rect, hasPrompt bool) conversationGeometry {
	bottom := y + height
	transcriptBottom, footerTop := bottom, bottom
	if hasPrompt {
		py := int(prompt.Row) * rowHeight
		transcriptBottom = clamp(py-conversationPromptGap*rowHeight, y, bottom)
		footerTop = clamp(py+int(prompt.Height)*rowHeight, transcriptBottom, bottom)
	}
	header := min(rowHeight, transcriptBottom-y)
	return conversationGeometry{header, transcriptBottom - y - header, footerTop, bottom - footerTop}
}

func conversationPromptFit(body, text protocol.Rect, generation uint64) protocol.AgentPromptFit {
	if generation == 0 || body.Height <= conversationReservedRows || text.Width == 0 {
		return protocol.AgentPromptFit{}
	}
	margin := int(text.Col) - int(body.Col)
	columns := int(body.Width) - 2*max(0, margin)
	if columns <= 0 {
		return protocol.AgentPromptFit{}
	}
	return protocol.AgentPromptFit{WindowID: protocol.AgentPromptWindowID, Generation: generation,
		Columns: uint16(columns), MaxRows: body.Height - conversationReservedRows}
}

func (f *frontend) moveConversationWidget(widget *gtk.ScrolledWindow, x, y, w, h int) {
	if w <= 0 || h <= 0 {
		widget.SetVisible(false)
		return
	}
	if oldW, oldH := widget.SizeRequest(); oldW != w || oldH != h || !widget.Visible() {
		widget.SetVisible(true)
		widget.SetSizeRequest(-1, -1)
		minW, _, _, _ := widget.Measure(gtk.OrientationHorizontal, -1)
		minH, _, _, _ := widget.Measure(gtk.OrientationVertical, w)
		widget.SetSizeRequest(w, h)
		// Even the scroll aperture has a native minimum (e.g. scrollbars).
		// Never map it outside the committed surface at an extreme split.
		if minW > w || minH > h {
			widget.SetVisible(false)
			return
		}
	}
	f.overlays.Move(widget, float64(x), float64(y))
}

func (f *frontend) reportConversationFit() {
	ui := f.chromeView.conversation
	if ui == nil {
		return
	}
	body, ok := f.placement(conversationSurfaceID)
	window, committed := f.scene.Windows[protocol.AgentPromptWindowID]
	generation := f.scene.presentations[protocol.AgentPromptWindowID]
	if !ok || !committed {
		ui.fit = protocol.AgentPromptFit{}
		return
	}
	fit := conversationPromptFit(body, window.Geometry.TextRect, generation)
	if fit == (protocol.AgentPromptFit{}) {
		ui.fit = fit
		return
	}
	if ui.question != nil {
		// Report a fit that leaves room for the pinned question chrome and a
		// scrollable row, rather than letting a growing composer cover the card.
		width := int(body.Width) * f.cellWidth
		minimum, _, _, _ := ui.question.panel.Measure(gtk.OrientationVertical, width)
		minimum += f.rowHeight // a row of the scrollable body
		extraRows := max(0, (minimum+f.rowHeight-1)/f.rowHeight-1)
		fit.MaxRows = max(1, fit.MaxRows-uint16(min(extraRows, int(fit.MaxRows)-1)))
	}
	if fit != ui.fit && f.send(protocol.EncodeGUIAgentPromptFit(fit)) {
		ui.fit = fit
	}
}

func (f *frontend) newConversationView() *conversationView {
	ui := &conversationView{
		header: gtk.NewBox(gtk.OrientationHorizontal, chromeGap), footer: gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		title: label(""), model: label(""), hints: label(""), scroll: gtk.NewScrolledWindow(), list: gtk.NewListBox(),
		rows: make(map[int]mountedConversationRow), bySlot: make(map[*transcriptOccurrence]mountedConversationRow), pinned: true,
	}
	for _, box := range []*gtk.Box{ui.header, ui.footer} {
		box.AddCSSClass("minga-popover")
		box.SetOverflow(gtk.OverflowHidden)
	}
	// GtkFixed respects children’s minimum sizes, so the native scroll
	// aperture (rather than a bare box with overflow hidden) owns allocation.
	// Horizontal overflow remains navigable via native scrolling/focus.
	ui.headerClip = conversationBarClip(ui.header)
	ui.footerClip = conversationBarClip(ui.footer)
	ui.header.AddCSSClass("minga-conversation-bar")
	inset(ui.header)
	inset(ui.footer)
	ui.title.AddCSSClass("heading")
	ui.footer.Append(ui.hints)
	ui.title.SetHExpand(true)
	ui.header.Append(ui.title)
	ui.model.AddCSSClass("muted")
	ui.model.SetMaxWidthChars(24)
	ui.header.Append(ui.model)
	ui.header.Append(f.conversationButton("Close", "q", protocol.EncodeGUIExecuteCommand("agent_close")))
	ui.hints.SetHExpand(true)
	ui.list.SetSelectionMode(gtk.SelectionNone)
	ui.list.AddCSSClass("minga-output-list")
	ui.scroll.AddCSSClass("minga-popover")
	ui.scroll.SetOverflow(gtk.OverflowHidden)
	ui.scroll.SetPolicy(gtk.PolicyAutomatic, gtk.PolicyAutomatic)
	ui.scroll.SetPropagateNaturalHeight(false)
	ui.scroll.SetPropagateNaturalWidth(false)
	viewport := gtk.NewViewport(nil, nil)
	viewport.SetScrollToFocus(true)
	viewport.SetChild(ui.list)
	ui.scroll.SetChild(viewport)
	// A transcript click changes BEAM focus, not native editor state. The
	// bubble-phase gesture leaves buttons and source links to their exact offers.
	click := gtk.NewGestureClick()
	click.SetButton(1)
	click.ConnectPressed(func(count int, x, y float64) {
		if f.chromeView.conversation != ui {
			return
		}
		body, ok := f.placement(conversationSurfaceID)
		if !ok {
			return
		}
		width, height := ui.scroll.SizeRequest()
		if x < 0 || y < 0 || x >= float64(width) || y >= float64(height) {
			return
		}
		// Ignore clicks on native controls, including links handled by GTK.
		for widget := ui.scroll.Pick(x, y, gtk.PickDefault); widget != nil; widget = gtk.BaseWidget(widget).Parent() {
			switch widget.(type) {
			case *gtk.Button, *gtk.Scrollbar:
				return
			}
			if widget == ui.scroll {
				break
			}
		}
		row := int(body.Row) + 1 + int(y)/f.rowHeight
		col := int(body.Col) + int(x)/f.cellWidth
		f.send(protocol.EncodeMouseEvent(int16(clamp(row, 0, 32767)), int16(clamp(col, 0, 32767)), 0, wireModifiers(click.CurrentEventState()), protocol.MousePress, byte(min(count, 255))))
	})
	ui.scroll.AddController(click)
	ui.scroll.SetFocusable(true)
	ui.scroll.ConnectMap(func() {
		if clock, ok := ui.scroll.FrameClock().(*gdk.FrameClock); ok {
			ui.clock = clock
			ui.paint = clock.ConnectAfterPaint(ui.restoreReadingAnchor)
		}
	})
	ui.scroll.ConnectUnmap(func() {
		if ui.clock != nil {
			ui.clock.HandlerDisconnect(ui.paint)
			ui.clock = nil
		}
	})
	// A user scroll supersedes any queued allocation correction.
	wheel := gtk.NewEventControllerScroll(gtk.EventControllerScrollVertical)
	wheel.SetPropagationPhase(gtk.PhaseCapture)
	wheel.ConnectScroll(func(_, _ float64) bool {
		ui.restoring = false
		return false
	})
	ui.scroll.AddController(wheel)
	adjustment := ui.scroll.VAdjustment()
	adjustment.ConnectChanged(func() {
		ui.bottom = max(0, adjustment.Upper()-adjustment.PageSize())
		if ui.pinned {
			adjustment.SetValue(ui.bottom)
		}
	})
	adjustment.ConnectValueChanged(func() {
		// Ignore the automatic clamp while a new child allocation is arriving.
		if !ui.restoring && ui.bottom == max(0, adjustment.Upper()-adjustment.PageSize()) {
			ui.pinned = adjustment.Value() >= ui.bottom-1
		}
	})
	return ui
}

func conversationBarClip(box *gtk.Box) *gtk.ScrolledWindow {
	clip := gtk.NewScrolledWindow()
	clip.AddCSSClass("minga-popover")
	clip.SetOverflow(gtk.OverflowHidden)
	clip.SetPolicy(gtk.PolicyAutomatic, gtk.PolicyExternal)
	clip.SetOverlayScrolling(true)
	clip.SetPropagateNaturalHeight(false)
	clip.SetPropagateNaturalWidth(false)
	viewport := gtk.NewViewport(nil, nil)
	viewport.SetScrollToFocus(true)
	viewport.SetChild(box)
	clip.SetChild(viewport)
	return clip
}

func (ui *conversationView) readingCandidates() []conversationReadingAnchor {
	if ui.restoring {
		return ui.pendingVisible
	}
	adjustment := ui.scroll.VAdjustment()
	top, bottom := adjustment.Value(), adjustment.Value()+adjustment.PageSize()
	row := ui.list.RowAtY(int(top))
	if row == nil {
		return nil
	}
	rank := row.Index()
	if ui.notice != nil {
		rank--
	}
	var candidates []conversationReadingAnchor
	for i := ui.first + max(rank, 0); i < ui.end; i++ {
		entry := ui.rows[i]
		y := float64(entry.row.Allocation().Y())
		if y >= bottom {
			break
		}
		candidates = append(candidates, conversationReadingAnchor{entry.slot, max(0, top-y), i - ui.first})
	}
	return candidates
}

func (ui *conversationView) restoreReadingAnchor() {
	if !ui.restoring {
		return
	}
	adjustment := ui.scroll.VAdjustment()
	if entry := ui.bySlot[ui.anchor.slot]; entry.row != nil {
		offset := min(ui.anchor.offset, float64(max(0, entry.row.Height()-1)))
		adjustment.SetValue(float64(entry.row.Allocation().Y()) + offset)
	}
	ui.restoring = false
	ui.pinned = adjustment.Value() >= ui.bottom-1
	ui.pendingVisible = nil
}

func (ui *conversationView) updateTranscript(f *frontend, data *transcriptData, themeChanged bool) {
	if data == ui.data && !themeChanged && (data == nil || data.revision == ui.revision) {
		return
	}
	if data == nil || ui.data == nil || data.epoch != ui.data.epoch {
		ui.pinned, ui.restoring = true, false
	}
	var candidates []conversationReadingAnchor
	if !ui.pinned {
		candidates = ui.readingCandidates()
		ui.restoring = true
	}
	reset := data != ui.data || themeChanged || data == nil || data.revision != ui.revision+1
	truncated := data != nil && data.truncated
	if ui.notice != nil && !truncated {
		ui.list.Remove(ui.notice)
		ui.notice = nil
	}
	if ui.notice == nil && truncated {
		ui.notice = conversationListRow(conversationText("Earlier messages are outside this transcript window."))
		ui.list.Insert(ui.notice, 0)
	}
	noticeRows := 0
	if ui.notice != nil {
		noticeRows = 1
	}
	if reset {
		// Same-epoch snapshots match occurrences before admission. Remove
		// only departed, revised or restyled widgets; preserve native controls
		// in all the unchanged rows, even when their rank shifts.
		survivors := make(map[*transcriptOccurrence]mountedConversationRow)
		if data != nil && !themeChanged {
			for _, entry := range data.messages {
				if old := ui.bySlot[entry.slot]; old.row != nil && old.message == entry.message {
					survivors[entry.slot] = old
				}
			}
		}
		for slot, old := range ui.bySlot {
			if survivors[slot].row == nil {
				ui.list.Remove(old.row)
			}
		}
		clear(ui.rows)
		ui.bySlot = survivors
		if data != nil {
			for i := data.first; i < data.end; i++ {
				entry := data.messages[i]
				mounted := survivors[entry.slot]
				index := i - data.first + noticeRows
				if mounted.row == nil {
					mounted = mountedConversationRow{entry, f.conversationRow(*entry.message)}
					ui.list.Insert(mounted.row, index)
				} else if mounted.row.Index() != index {
					ui.list.Remove(mounted.row)
					ui.list.Insert(mounted.row, index)
				}
				ui.rows[i], ui.bySlot[entry.slot] = mounted, mounted
			}
		}
	} else {
		// Ordinary deltas visit only changed rows and the viewport anchor.
		for i := range data.changed {
			if old := ui.rows[i]; old.row != nil {
				ui.list.Remove(old.row)
				delete(ui.bySlot, old.slot)
				delete(ui.rows, i)
			}
		}
		keys := make([]int, 0, len(data.changed))
		for i, entry := range data.changed {
			if entry.slot != nil {
				keys = append(keys, i)
			}
		}
		slices.Sort(keys)
		for _, i := range keys {
			entry := data.messages[i]
			mounted := mountedConversationRow{entry, f.conversationRow(*entry.message)}
			ui.rows[i], ui.bySlot[entry.slot] = mounted, mounted
			ui.list.Insert(mounted.row, i-data.first+noticeRows)
		}
	}
	ui.data = data
	ui.first, ui.end, ui.revision = 0, 0, 0
	if data != nil {
		ui.first, ui.end, ui.revision = data.first, data.end, data.revision
	}
	if ui.restoring {
		ui.anchor = reconcileConversationAnchor(candidates, ui.end-ui.first,
			func(slot *transcriptOccurrence) bool { return ui.bySlot[slot].row != nil },
			func(rank int) *transcriptOccurrence { return ui.rows[ui.first+rank].slot })
		if ui.anchor.slot == nil {
			ui.restoring, ui.pinned = false, true
		}
		// More frames may arrive before GTK allocates. Carry all surviving
		// visible candidates through them without consulting stale bounds.
		ui.pendingVisible = candidates[:0]
		for _, candidate := range candidates {
			if mounted := ui.bySlot[candidate.slot]; mounted.row != nil {
				candidate.rank = mounted.row.Index() - noticeRows
				ui.pendingVisible = append(ui.pendingVisible, candidate)
			}
		}
		if len(ui.pendingVisible) == 0 && ui.anchor.slot != nil {
			ui.pendingVisible = append(ui.pendingVisible, ui.anchor)
		}
	}
}

func conversationText(text string) *gtk.Label {
	l := gtk.NewLabel(text)
	l.SetXAlign(0)
	l.SetWrap(true)
	l.SetWrapMode(pango.WrapWordChar)
	l.SetHExpand(true)
	return l
}

func conversationListRow(child gtk.Widgetter) *gtk.ListBoxRow {
	row := gtk.NewListBoxRow()
	row.SetSelectable(false)
	row.SetActivatable(false)
	row.SetChild(child)
	return row
}

func conversationColored(text string, color uint32, bold bool) string {
	weight := "normal"
	if bold {
		weight = "bold"
	}
	return fmt.Sprintf(`<span foreground="#%06x" weight="%s">%s</span>`, color, weight, html.EscapeString(text))
}

func conversationStyledMarkup(lines []protocol.AgentStyledLine) string {
	var b strings.Builder
	for i, line := range lines {
		if i != 0 {
			b.WriteByte('\n')
		}
		for _, run := range line {
			text := html.EscapeString(run.Text)
			b.WriteString("<span")
			if run.FG != 0 {
				fmt.Fprintf(&b, ` foreground="#%06x"`, run.FG)
			}
			if run.BG != 0 {
				fmt.Fprintf(&b, ` background="#%06x"`, run.BG)
			}
			if run.Bold() {
				b.WriteString(` weight="bold"`)
			}
			if run.Italic() {
				b.WriteString(` style="italic"`)
			}
			if run.Underline() {
				b.WriteString(` underline="single"`)
			}
			if run.Code() {
				b.WriteString(` font_family="monospace"`)
			}
			b.WriteByte('>')
			if target, err := url.Parse(run.URL); err == nil && (target.Scheme == "https" || target.Scheme == "http" || target.Scheme == "mailto") {
				fmt.Fprintf(&b, `<a href="%s">%s</a>`, html.EscapeString(run.URL), text)
			} else {
				b.WriteString(text)
			}
			b.WriteString("</span>")
		}
	}
	return b.String()
}

func conversationStyled(lines []protocol.AgentStyledLine) *gtk.Label {
	l := conversationText("")
	l.SetMarkup(conversationStyledMarkup(lines))
	return l
}

func (f *frontend) appendConversationBlock(parent *gtk.Box, block protocol.AgentMarkdownBlock) {
	switch block.Kind {
	case 5: // thematic rule
		parent.Append(gtk.NewSeparator(gtk.OrientationHorizontal))
	case 6: // explicit spacer
		space := gtk.NewBox(gtk.OrientationVertical, 0)
		space.SetSizeRequest(-1, int(block.Height)*f.rowHeight)
		parent.Append(space)
	default:
		content := conversationStyled(block.Lines)
		switch block.Kind {
		case 2: // heading
			content.AddCSSClass("heading")
		case 3: // list item: ordinal and indentation are authored by BEAM
			row := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
			row.SetMarginStart(int(block.Indent) * chromeInset)
			bullet := "•"
			if block.Ordered {
				bullet = fmt.Sprintf("%d.", block.Ordinal)
			}
			row.Append(label(bullet))
			row.Append(content)
			parent.Append(row)
			return
		case 4: // quote
			content.SetMarginStart(2 * chromeInset)
		case 7: // code block
			if title := controlText(block.Label, block.Language); title != "" {
				parent.Append(label(title))
			}
			content.SetSelectable(true)
		}
		parent.Append(content)
	}
}

func (f *frontend) conversationRow(msg protocol.AgentChatMessage) *gtk.ListBoxRow {
	box := gtk.NewBox(gtk.OrientationVertical, 3)
	inset(box)
	box.SetMarginTop(5)
	box.SetMarginBottom(5)
	ui := f.chromeView.conversation
	// Speaker labels and step state colours are roles from the shared design tokens.
	speaker := func(name string, color uint32) {
		l := conversationText("")
		l.SetMarkup(conversationColored(name, color, true))
		box.Append(l)
	}
	appendText := func(text string) {
		if text != "" {
			box.Append(conversationText(text))
		}
	}
	switch msg.Kind {
	case 1:
		speaker("You", ui.colors[0])
		appendText(msg.Text)
	case 2, 7, 10:
		speaker("Minga", ui.colors[1])
		if len(msg.MarkdownBlocks) != 0 {
			for _, block := range msg.MarkdownBlocks {
				f.appendConversationBlock(box, block)
			}
		} else if len(msg.StyledLines) != 0 {
			box.Append(conversationStyled(msg.StyledLines))
		} else {
			appendText(msg.Text)
		}
	case 3:
		thinking := f.conversationButton("Thinking", "Show or hide thinking", protocol.EncodeGUIAgentToolToggle(msg.ID))
		thinking.SetHAlign(gtk.AlignStart)
		box.Append(thinking)
		if !msg.Collapsed {
			appendText(msg.Text)
		}
	case 4, 8:
		state, ok := generated.SpineStateFromWire(msg.State)
		if !ok {
			state = generated.StateWorking
		}
		token := state.Token()
		step := msg.Step
		if step == "" {
			step = msg.Summary
		}
		if step == "" {
			step = msg.Name
		}
		mark := conversationText("")
		stepMarkup, sourcePacket := conversationSourceMarkup(msg, step)
		if len(sourcePacket) != 0 {
			mark.ConnectActivateLink(func(string) bool { f.send(sourcePacket); return true })
		}
		mark.SetMarkup(conversationColored(token.Glyph, f.fixtureColor(byte(token.Role), ui.colors[2]), false) + " " + stepMarkup)
		box.Append(mark)
		controls := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
		controls.SetHAlign(gtk.AlignStart)
		if msg.RetainedOutputOffer != [16]byte{} {
			controls.Append(f.conversationButton("Output", "Show retained output", protocol.EncodeGUIAgentReadRetainedOutput(msg.ID, msg.RetainedOutputOffer)))
		}
		if recovery := msg.FolderRecovery; recovery != nil {
			controls.Append(f.conversationButton(recovery.Label, recovery.KeyHint, protocol.EncodeGUIAgentFolderRecovery(msg.ID, recovery.Offer)))
		}
		if msg.Result != "" || len(msg.StyledLines) != 0 || len(msg.PreviewLines) != 0 {
			text := "Show details"
			if !msg.Collapsed {
				text = "Hide details"
			}
			controls.Append(f.conversationButton(text, "", protocol.EncodeGUIAgentToolToggle(msg.ID)))
			box.Append(controls)
			if !msg.Collapsed {
				appendText(strings.Join(msg.PreviewLines, "\n"))
				if len(msg.StyledLines) != 0 {
					box.Append(conversationStyled(msg.StyledLines))
				} else {
					appendText(msg.Result)
				}
			}
		}
		if controls.Parent() == nil && controls.FirstChild() != nil {
			box.Append(controls)
		}
	case 9:
		// The summary is the question as authored by the BEAM. The
		// raw tool name is not user-facing copy.
		speaker(msg.Summary, ui.colors[3])
		appendText(strings.Join(msg.PreviewLines, "\n"))
		// What the call needs beyond the sandbox's defaults, and why, exactly as the BEAM wrote it.
		if len(msg.ApprovalAccessLines) != 0 {
			appendText(strings.Join(msg.ApprovalAccessLines, "\n"))
		}
		if choices := conversationApprovalActions(msg); len(choices) != 0 {
			// GTK wraps choices to one or two columns based on the allocated
			// width, rather than forcing two long labels into a narrow split.
			flow := gtk.NewFlowBox()
			flow.SetSelectionMode(gtk.SelectionNone)
			flow.SetMinChildrenPerLine(1)
			flow.SetMaxChildrenPerLine(2)
			flow.SetHomogeneous(true)
			flow.SetColumnSpacing(chromeGap)
			flow.SetRowSpacing(3)
			for _, choice := range choices {
				flow.Append(f.conversationButton(choice.label, choice.hint, choice.packet))
			}
			box.Append(flow)
		} else {
			appendText("Approval unavailable")
		}
	case 5:
		appendText(msg.Text)
	case 6:
		appendText(fmt.Sprintf("%d input · %d output tokens", msg.Usage.Input, msg.Usage.Output))
	}
	return conversationListRow(box)
}

func conversationSourceMarkup(msg protocol.AgentChatMessage, step string) (string, []byte) {
	text := html.EscapeString(step)
	source := msg.SourceLink
	if source == nil || source.Label == "" {
		return text, nil
	}
	packet := protocol.EncodeGUIAgentOpenTranscriptSource(msg.ID, source.Offer)
	if len(packet) == 0 {
		return text, nil
	}
	return text + ` · <a href="minga://source">` + html.EscapeString(source.Label) + `</a>`, packet
}

type conversationApprovalAction struct {
	label, hint string
	packet      []byte
}

// conversationApprovalActions are the card's BEAM-authored controls in their order.
// Each sends its own decision byte with the displayed target; the key is the hint.
func conversationApprovalActions(msg protocol.AgentChatMessage) []conversationApprovalAction {
	if msg.Status != 0 || !msg.ApprovalTarget.Valid() {
		return nil
	}
	actions := make([]conversationApprovalAction, 0, len(msg.ApprovalActions))
	for _, action := range msg.ApprovalActions {
		packet := protocol.EncodeGUIAgentToolApproval(msg.ApprovalTarget, action.Decision)
		if len(packet) == 0 {
			continue
		}
		actions = append(actions, conversationApprovalAction{action.Label, action.Key, packet})
	}
	return actions
}

func (f *frontend) conversationButton(text, hint string, packet []byte) *gtk.Button {
	button := gtk.NewButtonWithLabel(text)
	button.SetFocusOnClick(false)
	if hint != "" {
		button.SetTooltipText(hint)
	}
	button.ConnectClicked(func() {
		if ui := f.chromeView.conversation; len(packet) != 0 && ui != nil && ui.actionVisible(button) {
			f.send(packet)
		}
	})
	button.SetSensitive(len(packet) != 0)
	return button
}

// Clipped buttons remain navigable by scrolling them into the aperture;
// keyboard/accessibility activation cannot exercise an invisible offer.
func (ui *conversationView) actionVisible(button *gtk.Button) bool {
	if !button.Mapped() {
		return false
	}
	for _, clip := range []*gtk.ScrolledWindow{ui.headerClip, ui.scroll, ui.footerClip} {
		if button.IsAncestor(clip) {
			viewport := gtk.BaseWidget(clip.Child())
			content, inside := button.ComputeBounds(viewport)
			bounds, allocated := button.ComputeBounds(clip)
			width, height := clip.SizeRequest()
			return inside && allocated &&
				conversationRectFits(content.X(), content.Y(), content.Width(), content.Height(), float32(viewport.Width()), float32(viewport.Height())) &&
				conversationRectFits(bounds.X(), bounds.Y(), bounds.Width(), bounds.Height(), float32(width), float32(height))
		}
	}
	return false
}

func conversationRectFits(x, y, width, height, apertureW, apertureH float32) bool {
	return width > 0 && height > 0 && x >= 0 && y >= 0 &&
		x+width <= apertureW && y+height <= apertureH
}

type conversationAction struct {
	label  string
	packet []byte
}

type mountedConversationAction struct {
	conversationAction
	button *gtk.Button
}

func sameConversationAction(a, b conversationAction) bool {
	return a.label == b.label && bytes.Equal(a.packet, b.packet)
}

func (ui *conversationView) updateActions(f *frontend, actions []conversationAction) {
	if slices.EqualFunc(ui.actions, actions, func(old mountedConversationAction, next conversationAction) bool {
		return sameConversationAction(old.conversationAction, next)
	}) {
		return
	}
	next := make([]mountedConversationAction, 0, len(actions))
	for _, action := range actions {
		mounted := mountedConversationAction{conversationAction: action}
		for _, old := range ui.actions {
			if sameConversationAction(old.conversationAction, action) {
				mounted = old
				break
			}
		}
		if mounted.button == nil {
			mounted.button = f.conversationButton(action.label, "", action.packet)
			ui.footer.Append(mounted.button)
		}
		next = append(next, mounted)
	}
	for _, old := range ui.actions {
		if !slices.ContainsFunc(next, func(action mountedConversationAction) bool { return action.button == old.button }) {
			ui.footer.Remove(old.button)
		}
	}
	var previous gtk.Widgetter
	for _, action := range next {
		if action.button.PrevSibling() != previous {
			ui.footer.ReorderChildAfter(action.button, previous)
		}
		previous = action.button
	}
	ui.footer.ReorderChildAfter(ui.hints, previous)
	ui.actions = next
}

func conversationHasActiveTurn(chat protocol.AgentChat) bool {
	return chat.Status != 7 && (chat.Status == 1 || chat.Status == 2 || chat.Status == 5 || chat.StopTarget.SessionID != "")
}

func conversationCanContinueTurn(chat protocol.AgentChat) bool {
	return !conversationHasActiveTurn(chat) && chat.ContinueTarget.SessionID != "" && chat.Lifecycle == protocol.AgentChatConversation
}

func conversationPromptPlaceholder(chat protocol.AgentChat) string {
	if conversationCanContinueTurn(chat) {
		return "Continue, or tell Minga what to do instead"
	}
	return "Ask Minga"
}

func conversationTurnActions(chat protocol.AgentChat, promptToken uint64) []conversationAction {
	if chat.Lifecycle != protocol.AgentChatConversation {
		return nil
	}
	active := conversationHasActiveTurn(chat)
	draft := promptToken != 0 && chat.PromptPresentation == promptToken && chat.Prompt != ""
	var actions []conversationAction
	if active {
		if packet := protocol.EncodeGUIAgentStopTurn(chat.StopTarget); len(packet) != 0 {
			actions = append(actions, conversationAction{"Stop", packet})
		}
		if draft && chat.QueueTarget.Sequence != 0 {
			if chat.Question != nil {
				actions = append(actions, conversationAction{"Send", protocol.EncodeGUIAgentComposerQueue(promptToken, chat.DraftAttachmentOffer, false, chat.QueueTarget)})
			}
			actions = append(actions, conversationAction{"Steer", protocol.EncodeGUIAgentComposerQueue(promptToken, chat.DraftAttachmentOffer, false, chat.QueueTarget)},
				conversationAction{"Queue", protocol.EncodeGUIAgentComposerQueue(promptToken, chat.DraftAttachmentOffer, true, chat.QueueTarget)})
		}
	} else if conversationCanContinueTurn(chat) {
		if packet := protocol.EncodeGUIAgentContinueTurn(chat.ContinueTarget); len(packet) != 0 {
			actions = append(actions, conversationAction{"Continue", packet})
		}
	} else if draft {
		actions = append(actions, conversationAction{"Send", protocol.EncodeGUIAgentComposerSubmit(promptToken, chat.DraftAttachmentOffer)})
	}
	return actions
}

func (ui *conversationView) updateChrome(f *frontend, chat protocol.AgentChat, token uint64) {
	title := chat.Title
	if title == "" {
		title = "Conversation"
	}
	if s, ok := generated.SpineStateForAgentStatus(chat.Status); ok {
		token := s.Token()
		title = token.Glyph + " " + token.Word + " · " + title
	}
	ui.title.SetText(title)
	ui.model.SetText(chat.ModelName)
	ui.model.SetVisible(chat.ModelName != "")
	lifecycleChanged := chat.Lifecycle != ui.chat.Lifecycle || chat.LifecycleReason != ui.chat.LifecycleReason ||
		chat.LifecycleRemedy != ui.chat.LifecycleRemedy || chat.LifecycleNotice != ui.chat.LifecycleNotice
	if ui.lifecycle != nil && lifecycleChanged {
		ui.list.Remove(ui.lifecycle)
		ui.lifecycle = nil
	}
	if ui.lifecycle == nil && chat.Lifecycle != protocol.AgentChatConversation {
		notice := gtk.NewBox(gtk.OrientationVertical, chromeGap)
		inset(notice)
		headline := conversationText(chat.LifecycleNotice.Headline)
		headline.AddCSSClass("heading")
		notice.Append(headline)
		if chat.LifecycleReason != "" {
			notice.Append(conversationText(chat.LifecycleReason))
		}
		remedy := chat.LifecycleRemedy
		if chat.Lifecycle == protocol.AgentChatFailed && remedy.Kind != protocol.AgentStartRemedyNone {
			notice.Append(f.conversationButton(remedy.Label, remedy.KeyHint, protocol.EncodeGUIAgentStartRemedy(remedy.Kind)))
		}
		if chat.LifecycleNotice.Note != "" {
			notice.Append(conversationText(chat.LifecycleNotice.Note))
		}
		ui.lifecycle = conversationListRow(notice)
		ui.list.Append(ui.lifecycle)
	}
	var hints []string
	if chat.InputFocused {
		for _, hint := range chat.ComposerHints {
			hints = append(hints, hint.Keys+" "+hint.Action)
		}
	}
	if chat.DraftAttachmentCount != 0 {
		hints = append(hints, fmt.Sprintf("%d attachments", chat.DraftAttachmentCount))
	}
	ui.hints.SetText(controlText(hints...))
	ui.updateActions(f, conversationTurnActions(chat, token))
}
