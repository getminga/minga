package main

import (
	"fmt"
	"html"
	"net/url"
	"reflect"
	"slices"
	"strings"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/transcript"
)

const conversationSurfaceID = 4

// The committed resident store keeps stable ordinals. A candidate overlays only
// changed cells and occurrence indexes; committing it cannot fail. No changes
// reach either the store or its mounted presentation until the frame is admitted.
type transcriptData struct {
	epoch      uint32
	first, end int
	truncated  bool
	messages   map[int]*protocol.AgentChatMessage
	byID       map[uint32][]int
	revision   uint64
	changed    map[int]*protocol.AgentChatMessage
}

type transcriptPlan struct {
	first, end int
	truncated  bool
	cells      map[int]*protocol.AgentChatMessage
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
			messages: make(map[int]*protocol.AgentChatMessage, len(update.Messages)), byID: make(map[uint32][]int)}
		for i, msg := range update.Messages {
			// Full snapshots may repeat unchanged messages. Reuse their bodies when
			// the same epoch and position still identify the exact occurrence.
			entry := &msg
			if s.data != nil && s.data.epoch == update.Epoch {
				if old := s.message(s.first() + i); old != nil && reflect.DeepEqual(*old, msg) {
					entry = old
				}
			}
			d.messages[i] = entry
			if msg.ID != 0 {
				d.byID[msg.ID] = append(d.byID[msg.ID], i)
			}
		}
		return transcriptState{data: d}, nil
	}
	if s.pending == nil {
		s.pending = &transcriptPlan{first: s.data.first, end: s.data.end, truncated: s.data.truncated,
			cells: make(map[int]*protocol.AgentChatMessage), ids: make(map[uint32][]int)}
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
			if !reflect.DeepEqual(*s.message(i), msg) {
				p.cells[i] = &msg
			}
			continue
		}
		p.cells[p.end] = &msg
		if msg.ID != 0 {
			p.ids[msg.ID] = append(s.mutableOccurrences(msg.ID), p.end)
		}
		p.end++
	}
	return s, nil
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
	if s.pending != nil {
		if msg, ok := s.pending.cells[i]; ok {
			return msg
		}
	}
	if s.data == nil {
		return nil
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
	s.pending.cells[i] = nil
}

func (s *transcriptState) commit() {
	p, d := s.pending, s.data
	if p == nil {
		return
	}
	for i, msg := range p.cells {
		if msg == nil {
			delete(d.messages, i)
		} else {
			d.messages[i] = msg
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
	header, footer    *gtk.Box
	title, hints      *gtk.Label
	scroll            *gtk.ScrolledWindow
	list              *gtk.ListBox
	notice, lifecycle *gtk.ListBoxRow
	rows              map[int]*gtk.ListBoxRow
	data              *transcriptData
	revision          uint64
	chat              protocol.AgentChat
	fit               protocol.AgentPromptFit
	promptToken       uint64
	pinned            bool
	bottom            float64
	colors            [5]uint32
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
	return f.chromeView.conversation.scroll
}

// The same committed transcript owner as the TUI can preview scrolling. The
// input dispatcher still sends the original key to the BEAM.
func (f *frontend) scrollConversationKey(r rune, mods byte) {
	ui := f.chromeView.conversation
	owner := f.owner()
	if ui == nil || owner.Surface != 2 || owner.Responder != 0 || ui.chat.InputFocused {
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
		ui.pinned = true
		adjustment.SetValue(ui.bottom)
		return
	default:
		return
	}
	adjustment.SetValue(adjustment.Value() + delta)
}

func (f *frontend) showConversation() {
	chat := f.scene.chrome[generated.OPGuiAgentChat].AgentChat
	body, ok := f.placement(conversationSurfaceID)
	ui := f.chromeView.conversation
	if !ok || !chat.Visible || body.Width == 0 || body.Height == 0 || f.cellWidth == 0 || f.rowHeight == 0 {
		if ui != nil {
			f.overlays.Remove(ui.header)
			f.overlays.Remove(ui.scroll)
			f.overlays.Remove(ui.footer)
			f.chromeView.conversation = nil
		}
		return
	}
	if ui == nil {
		ui = f.newConversationView()
		f.chromeView.conversation = ui
		f.overlays.Put(ui.header, 0, 0)
		f.overlays.Put(ui.scroll, 0, 0)
		f.overlays.Put(ui.footer, 0, 0)
	}
	x, y, w, h := gridBounds(body, f.cellWidth, f.rowHeight)
	bottom := y + h
	headerHeight := min(f.rowHeight, h)
	transcriptBottom, footerTop := bottom, bottom
	prompt, hasPrompt := f.scene.Windows[protocol.AgentPromptWindowID]
	if hasPrompt {
		_, py, _, ph := gridBounds(prompt.Geometry.TotalRect, f.cellWidth, f.rowHeight)
		transcriptBottom = clamp(py, y, bottom)
		footerTop = clamp(py+ph, transcriptBottom, bottom)
	}
	// Split native chrome around (never over) the editor-owned composer.
	f.moveConversationWidget(ui.header, x, y, w, min(headerHeight, transcriptBottom-y))
	scrollTop := y + headerHeight
	f.moveConversationWidget(ui.scroll, x, scrollTop, w, transcriptBottom-scrollTop)
	f.moveConversationWidget(ui.footer, x, footerTop, w, bottom-footerTop)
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
}

func (f *frontend) moveConversationWidget(widget interface {
	sizedWidget
	SetVisible(bool)
}, x, y, w, h int) {
	widget.SetVisible(w > 0 && h > 0)
	if w > 0 && h > 0 {
		widget.SetSizeRequest(w, h)
		f.overlays.Move(widget, float64(x), float64(y))
	}
}

func (f *frontend) reportConversationFit() {
	ui := f.chromeView.conversation
	if ui == nil {
		return
	}
	body, ok := f.placement(conversationSurfaceID)
	window, committed := f.scene.Windows[protocol.AgentPromptWindowID]
	generation := f.scene.presentations[protocol.AgentPromptWindowID]
	if !ok || !committed || generation == 0 || body.Height <= 4 || window.Geometry.TextRect.Width == 0 {
		ui.fit = protocol.AgentPromptFit{}
		return
	}
	// Preserve the committed horizontal margins on resize, even if the
	// previous prompt fit has not yet been replaced by the BEAM.
	margin := int(window.Geometry.TextRect.Col) - int(body.Col)
	columns := int(body.Width) - 2*max(0, margin)
	if columns <= 0 {
		return
	}
	// Keep the header, a transcript row, the prompt gap and the controls
	// row available even when the draft expands.
	fit := protocol.AgentPromptFit{WindowID: protocol.AgentPromptWindowID, Generation: generation,
		Columns: uint16(columns), MaxRows: body.Height - 4}
	if fit != ui.fit && f.send(protocol.EncodeGUIAgentPromptFit(fit)) {
		ui.fit = fit
	}
}

func (f *frontend) newConversationView() *conversationView {
	ui := &conversationView{
		header: gtk.NewBox(gtk.OrientationHorizontal, chromeGap), footer: gtk.NewBox(gtk.OrientationHorizontal, chromeGap),
		title: label(""), hints: label(""), scroll: gtk.NewScrolledWindow(), list: gtk.NewListBox(),
		rows: make(map[int]*gtk.ListBoxRow), pinned: true,
	}
	for _, box := range []*gtk.Box{ui.header, ui.footer} {
		box.AddCSSClass("minga-popover")
		box.SetOverflow(gtk.OverflowHidden)
	}
	ui.header.AddCSSClass("minga-conversation-bar")
	inset(ui.header)
	inset(ui.footer)
	ui.title.AddCSSClass("heading")
	ui.title.SetHExpand(true)
	ui.header.Append(ui.title)
	ui.header.Append(actionButton("Close", "q", func() { f.send(protocol.EncodeGUIExecuteCommand("agent_close")) }))
	ui.hints.SetHExpand(true)
	ui.list.SetSelectionMode(gtk.SelectionNone)
	ui.list.AddCSSClass("minga-output-list")
	ui.scroll.AddCSSClass("minga-popover")
	ui.scroll.SetOverflow(gtk.OverflowHidden)
	ui.scroll.SetPolicy(gtk.PolicyNever, gtk.PolicyAutomatic)
	ui.scroll.SetPropagateNaturalHeight(false)
	ui.scroll.SetPropagateNaturalWidth(false)
	ui.scroll.SetChild(ui.list)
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
	adjustment := ui.scroll.VAdjustment()
	adjustment.ConnectChanged(func() {
		ui.bottom = max(0, adjustment.Upper()-adjustment.PageSize())
		if ui.pinned {
			adjustment.SetValue(ui.bottom)
		}
	})
	adjustment.ConnectValueChanged(func() {
		// Ignore the automatic clamp while a new child allocation is arriving.
		if ui.bottom == max(0, adjustment.Upper()-adjustment.PageSize()) {
			ui.pinned = adjustment.Value() >= ui.bottom-1
		}
	})
	return ui
}

func (ui *conversationView) updateTranscript(f *frontend, data *transcriptData, themeChanged bool) {
	if data == ui.data && !themeChanged && (data == nil || data.revision == ui.revision) {
		return
	}
	reset := data != ui.data || themeChanged || data == nil || data.revision != ui.revision+1
	if reset {
		if data != ui.data && (data == nil || ui.data == nil || data.epoch != ui.data.epoch) {
			ui.pinned = true
		}
		for i, row := range ui.rows {
			ui.list.Remove(row)
			delete(ui.rows, i)
		}
		if data != nil {
			for i := data.first; i < data.end; i++ {
				row := f.conversationRow(*data.messages[i])
				ui.rows[i] = row
				if ui.lifecycle != nil {
					ui.list.Insert(row, ui.lifecycle.Index())
				} else {
					ui.list.Append(row)
				}
			}
		}
	} else {
		// Only affected rows are removed or inserted. Front trimming changes the
		// rank, but does not rebuild surviving native widgets or their offers.
		for i := range data.changed {
			if row := ui.rows[i]; row != nil {
				ui.list.Remove(row)
				delete(ui.rows, i)
			}
		}
		keys := make([]int, 0, len(data.changed))
		for i, msg := range data.changed {
			if msg != nil {
				keys = append(keys, i)
			}
		}
		slices.Sort(keys)
		for _, i := range keys {
			row := f.conversationRow(*data.messages[i])
			ui.rows[i] = row
			index := i - data.first
			if ui.notice != nil {
				index++
			}
			ui.list.Insert(row, index)
		}
	}
	truncated := data != nil && data.truncated
	if ui.notice != nil && !truncated {
		ui.list.Remove(ui.notice)
		ui.notice = nil
	}
	if ui.notice == nil && truncated {
		ui.notice = conversationListRow(conversationText("Earlier messages are outside this transcript window."))
		ui.list.Insert(ui.notice, 0)
	}
	ui.data = data
	if data != nil {
		ui.revision = data.revision
	} else {
		ui.revision = 0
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
		if choices := conversationApprovalActions(msg); len(choices) != 0 {
			for i := 0; i < len(choices); i += 2 {
				line := gtk.NewBox(gtk.OrientationHorizontal, chromeGap)
				for _, choice := range choices[i : i+2] {
					b := f.conversationButton(choice.label, choice.hint, choice.packet)
					b.SetHExpand(true)
					line.Append(b)
				}
				box.Append(line)
			}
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

func conversationApprovalActions(msg protocol.AgentChatMessage) []conversationApprovalAction {
	if msg.Status != 0 || !msg.ApprovalTarget.Valid() {
		return nil
	}
	target := msg.ApprovalTarget
	return []conversationApprovalAction{
		{"Approve", "y", protocol.EncodeGUIAgentToolApproval(target, generated.AgentApprovalDecisionApprove)},
		{"Reject", "n", protocol.EncodeGUIAgentToolApproval(target, generated.AgentApprovalDecisionReject)},
		{"Approve session", "a", protocol.EncodeGUIAgentToolApproval(target, generated.AgentApprovalDecisionApproveSession)},
		{"Approve turn", "t", protocol.EncodeGUIAgentToolApproval(target, generated.AgentApprovalDecisionApproveTurn)},
	}
}

func (f *frontend) conversationButton(text, hint string, packet []byte) *gtk.Button {
	button := actionButton(text, hint, func() {
		if len(packet) != 0 {
			f.send(packet)
		}
	})
	button.SetSensitive(len(packet) != 0)
	return button
}

type conversationAction struct {
	label  string
	packet []byte
}

func conversationTurnActions(chat protocol.AgentChat, promptToken uint64) []conversationAction {
	if chat.Lifecycle != protocol.AgentChatConversation {
		return nil
	}
	active := chat.Status == 1 || chat.Status == 2 || chat.Status == 5
	draft := promptToken != 0 && chat.PromptPresentation == promptToken && chat.Prompt != ""
	var actions []conversationAction
	if active {
		if draft {
			actions = append(actions, conversationAction{"Steer", protocol.EncodeGUIAgentComposerQueue(promptToken, chat.DraftAttachmentOffer, false, chat.QueueTarget)},
				conversationAction{"Queue", protocol.EncodeGUIAgentComposerQueue(promptToken, chat.DraftAttachmentOffer, true, chat.QueueTarget)})
		}
		actions = append(actions, conversationAction{"Stop", protocol.EncodeGUIAgentStopTurn(chat.StopTarget)})
	} else if packet := protocol.EncodeGUIAgentContinueTurn(chat.ContinueTarget); len(packet) != 0 {
		actions = append(actions, conversationAction{"Continue", packet})
	} else if draft {
		actions = append(actions, conversationAction{"Send", protocol.EncodeGUIAgentComposerSubmit(promptToken, chat.DraftAttachmentOffer)})
	}
	if chat.QuestionOffer != 0 {
		actions = append(actions, conversationAction{"Answer", protocol.EncodeGUIAgentOpenQuestion(chat.QuestionOffer)})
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
		title = token.Glyph + " " + title
	}
	ui.title.SetText(controlText(title, chat.ModelName))
	if ui.lifecycle != nil {
		ui.list.Remove(ui.lifecycle)
		ui.lifecycle = nil
	}
	if chat.Lifecycle != protocol.AgentChatConversation {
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
	for child := ui.footer.FirstChild(); child != nil; child = ui.footer.FirstChild() {
		ui.footer.Remove(child)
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
	if chat.QuestionOffer != 0 && chat.QuestionPrompt != "" {
		hints = append(hints, chat.QuestionPrompt)
	}
	ui.hints.SetText(controlText(hints...))
	ui.footer.Append(ui.hints)
	for _, action := range conversationTurnActions(chat, token) {
		ui.footer.Append(f.conversationButton(action.label, "", action.packet))
	}
}
