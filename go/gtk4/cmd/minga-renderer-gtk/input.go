package main

import (
	"context"
	"slices"
	"unicode/utf8"

	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/glib/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const cuaDocumentInputFlag = 0x10

// The focus owner identifies a surface; the pane's accessibility generation
// identifies its document. Neither row updates nor presentation tokens are
// document identities.
type inputTarget struct {
	owner           generated.GuiFocusOwnerFields
	window          uint16
	mounted         bool
	generation      uint64
	offer           uint64
	minibufferInput bool
	desktopInput    bool
}

func (s scene) inputTarget() inputTarget {
	owner := s.chrome[generated.OPGuiFocusOwner].FocusOwner
	target := inputTarget{owner: owner, desktopInput: s.desktopDocumentInput(owner)}
	if owner.Surface == fileTreeEditSurface && owner.Generation != 0 {
		if _, tree, visible := activeFileTree(s); visible {
			if edit := currentTreeEdit(tree); ownsTreeEdit(s, edit) {
				target.offer = uint64(edit.token)
				return target
			}
		}
	}
	switch owner.Surface {
	case fileTreeSurface:
		tree := s.chrome[generated.OPGuiFileTree].Tree
		target.generation = uint64(tree.Generation)
		// Browse generation fences held navigation keys. Inline ownership
		// instead follows its admitted operation token above.
	case actMenuSurface:
		target.offer = s.chrome[generated.OPGuiActMenu].ActMenu.OfferID
	case pickerFocusSurface:
		target.generation = uint64(s.chrome[generated.OPGuiPicker].Picker.Generation)
	case hoverFocusSurface:
		target.offer = s.chrome[generated.OPGuiHoverAction].HoverAction.Offer
	case diagnosticsFocusSurface:
		target.offer = s.chrome[generated.OPGuiDiagnosticsDrawer].DiagnosticsDrawer.Offer
		target.minibufferInput = s.minibufferInput()
	case quickfixFocusSurface:
		target.offer = s.chrome[generated.OPGuiQuickfixDrawer].QuickfixDrawer.Offer
		target.minibufferInput = s.minibufferInput()
	default:
		if s.questionFocused() {
			question := s.chrome[generated.OPGuiAgentChat].AgentChat.Question
			target.offer = question.Offer
			target.generation = uint64(question.Step)*2 + 1
			if question.Editing {
				target.generation++
			}
			return target
		}
		id := uint16(owner.WindowID)
		if owner.Surface == 2 && s.chrome[generated.OPGuiAgentChat].AgentChat.InputFocused {
			id = protocol.AgentPromptWindowID
		}
		window, present := s.Windows[id]
		target.window, target.mounted, target.generation = id, present, window.AccessibilityGeneration
	}
	return target
}

type inputState struct {
	im            *gtk.IMMulticontext
	widget        focusable
	root          gtk.Widgetter
	sequence      uint32
	composing     bool
	preedit       string
	owner         generated.GuiFocusOwnerFields
	preeditSerial uint64
	binding       uint64
	target        inputTarget
	epoch         uint64
	keys          map[uint]uint64
	imKeyActive   bool
	imKeyRepeated bool
}

// Acquire the hardware key before any input-method or surface dispatch. A
// repeat belongs to the target that saw its first press, never a new document.
func (i *inputState) acquireKey(code uint) (repeated, crossedOwner bool) {
	if previous, held := i.keys[code]; held {
		return true, previous != i.epoch
	}
	if i.keys == nil {
		i.keys = make(map[uint]uint64)
	}
	i.keys[code] = i.epoch
	return false, false
}

func (i *inputState) transition(target inputTarget) {
	if i.target != target {
		i.invalidate()
		i.target = target
		i.root = nil
	}
}

// Invalidate pending clipboard callbacks as well as the IM binding. An
// intervening focus change must retire both, even when returning to the
// original document before an asynchronous response arrives.
func (i *inputState) invalidate() {
	i.epoch++
	i.detach()
}

func (f *frontend) modalFocus() (gtk.Widgetter, focusable, bool) {
	if f.scene.chrome[generated.OPGuiActMenu].ActMenu.Visible != 0 {
		if menu := f.chromeView.actMenu; menu != nil {
			return menu.panel, menu.title, true
		}
		return nil, nil, true
	}
	if mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini; mini.Visible && mini.Mode == reviewConfirmationMode {
		if confirmation := f.chromeView.confirmation; confirmation != nil {
			return confirmation.panel, confirmation.question, true
		}
		return nil, nil, true
	}
	if f.owner().Surface == hoverFocusSurface && f.chromeView.hoverFocus != nil {
		return f.chromeView.hover, f.chromeView.hoverFocus, true
	}
	return nil, nil, false
}

func (f *frontend) moveNativeFocus(direction gtk.DirectionType) {
	if root, target, modal := f.modalFocus(); modal {
		if root != nil && !gtk.BaseWidget(root).ChildFocus(direction) {
			target.GrabFocus()
		}
		return
	}
	f.window.ChildFocus(direction)
}

func (i *inputState) detach() {
	im := i.im
	// Invalidate callbacks before Reset or FocusOut. The next binding uses a fresh context.
	i.binding++
	i.im, i.widget = nil, nil
	i.preedit, i.composing = "", false
	if im == nil {
		return
	}
	im.Reset()
	im.FocusOut()
	im.SetClientWidget(nil)
}

func (f *frontend) focusInput(root gtk.Widgetter, target focusable, siblings ...gtk.Widgetter) {
	i := &f.input
	if i.widget != target {
		i.detach()
		i.widget, i.owner = target, f.owner()
		i.im = f.newInputMethod()
		i.im.SetClientWidget(target)
		i.im.FocusIn()
		f.queueFocusedPane()
	}
	sameSurface := i.root == root
	i.root = root
	if focused := f.window.Focus(); sameSurface && focused != nil {
		if focused == root || gtk.BaseWidget(focused).IsAncestor(root) {
			return
		}
		for _, sibling := range siblings {
			if focused == sibling || gtk.BaseWidget(focused).IsAncestor(sibling) {
				return
			}
		}
	}
	target.GrabFocus()
}

func (i *inputState) nextSequence() uint32 {
	i.sequence++
	if i.sequence == 0 {
		i.sequence++
	}
	return i.sequence
}

func (f *frontend) newInputMethod() *gtk.IMMulticontext {
	i := &f.input
	im := gtk.NewIMMulticontext()
	im.SetUsePreedit(true)
	binding := i.binding
	current := func() bool {
		return f.currentInputMethod(binding)
	}
	im.ConnectPreeditStart(func() {
		if current() {
			i.preeditSerial++
			i.composing = true
		}
	})
	im.ConnectPreeditChanged(func() {
		if current() {
			i.preedit, _, _ = im.PreeditString()
			f.queueFocusedPane()
		}
	})
	im.ConnectPreeditEnd(func() {
		if !current() {
			return
		}
		// GTK IM modules may emit commit after preedit-end in the same event.
		i.preedit = ""
		serial := i.preeditSerial
		glib.IdleAdd(func() {
			if current() && i.preeditSerial == serial {
				i.composing = false
				f.applyFocus()
			}
		})
		f.queueFocusedPane()
	})
	im.ConnectCommit(func(text string) { f.commitInputText(binding, text) })
	return im
}

func (f *frontend) currentInputMethod(binding uint64) bool {
	return f.input.binding == binding && f.input.target == f.scene.inputTarget()
}

func (f *frontend) commitInputText(binding uint64, text string) {
	if !f.currentInputMethod(binding) || text == "" {
		return
	}
	i := &f.input
	if r, n := utf8.DecodeRuneInString(text); n == len(text) && !i.composing && i.imKeyActive {
		if f.actMenuKey(r, 0, i.imKeyRepeated) {
			return
		}
		f.send(protocol.EncodeKeyPress(r, 0, i.nextSequence()))
	} else if !f.actMenuText(text) {
		f.send(protocol.EncodePaste(text))
	}
}

func (f *frontend) installInput() {
	i := &f.input
	keys := gtk.NewEventControllerKey()
	keys.SetPropagationPhase(gtk.PhaseCapture)
	keys.ConnectKeyPressed(func(keyval, hardwareCode uint, state gdk.ModifierType) bool {
		if f.failed || f.cols == 0 {
			return false
		}
		repeated, crossedOwner := i.acquireKey(hardwareCode)
		if ui := f.sidebar; ui != nil && ui.editCurrent(f, ui.entry) {
			// GtkEntry/GtkText owns editing, selection, clipboard and IM.
			// A held key cannot cross to a replacement inline operation.
			if crossedOwner {
				return true
			}
			if !f.nativeTreeEntry() {
				f.focusFileTree()
				return true
			}
			return false
		}
		// A destroyed modal can consume its final key release. Keep the
		// decision latch conservative, but never prevent Escape from cancelling.
		if crossedOwner && keyval != gdk.KEY_Escape {
			return true
		}
		mods := wireModifiers(state)
		if !i.composing && mods == protocol.ModCtrl|protocol.ModAlt && keyval == gdk.KEY_Tab {
			f.moveNativeFocus(gtk.DirTabForward)
			return true
		}
		if !i.composing && mods == protocol.ModCtrl|protocol.ModAlt|protocol.ModShift && (keyval == gdk.KEY_ISO_Left_Tab || keyval == gdk.KEY_Tab) {
			f.moveNativeFocus(gtk.DirTabBackward)
			return true
		}
		if !i.composing && !f.scene.minibufferInput() && !f.scene.questionFocused() && mods == 0 && (keyval == gdk.KEY_Return || keyval == gdk.KEY_KP_Enter || keyval == gdk.KEY_space) {
			if button, ok := f.window.Focus().(*gtk.Button); ok {
				if repeated {
					return true
				}
				root, _, modal := f.modalFocus()
				if f.chromeView.actMenu != nil && f.chromeView.actMenu.blocksActivation(button, keyval != gdk.KEY_space) {
					return true
				}
				if (!modal || root != nil && button.IsAncestor(root)) &&
					(f.owner().Surface != completionFocusSurface || f.completionButton(button)) {
					return false
				}
				f.applyFocus()
			}
		}
		plain := mods&(protocol.ModCtrl|protocol.ModAlt|protocol.ModSuper) == 0
		if keyval == gdk.KEY_Escape && i.composing {
			i.detach()
			f.queueFocusedPane()
			f.applyFocus()
			return true
		}
		key := keyval
		if mods&chordModifiers != 0 {
			key = chordKeyval(keyval, f.keymapEntries(hardwareCode))
		}
		switch clipboardChord(key, mods) {
		case clipboardChordCopy:
			f.clipboardCopy()
			return true
		case clipboardChordPaste:
			f.clipboardPaste()
			return true
		}
		unicodeChord := mods == protocol.ModCtrl|protocol.ModShift && (key == gdk.KEY_u || key == gdk.KEY_U)
		// Committed modal keys are not text. A running preedit can still consume Return to finish composition.
		textKey := plain && keyval != gdk.KEY_Escape && keyval != gdk.KEY_Return && keyval != gdk.KEY_KP_Enter
		if i.im != nil && (i.composing || f.acceptsText() && (textKey || unicodeChord)) {
			i.imKeyActive, i.imKeyRepeated = true, repeated
			filtered := filterInputMethod(i.im, keys)
			i.imKeyActive = false
			if filtered {
				return true
			}
		}
		r, mods := keyCode(key, mods)
		if r == 0 {
			return false
		}
		if !i.composing {
			if f.actMenuKey(r, mods, repeated) || f.reviewConfirmationKey(r, mods, repeated) ||
				f.tasksKey(r, mods, repeated) || f.locationDrawerKey(r, mods, repeated) || f.reviewKey(r, mods, repeated) {
				return true
			}
		}
		f.scrollConversationKey(r, mods)
		chat := f.scene.chrome[generated.OPGuiAgentChat].AgentChat
		seq := i.nextSequence()
		if f.owner().Surface == 2 && chat.InputFocused && chat.DraftAttachmentOffer != 0 && (r == 13 || r == 'f' && mods == 0) {
			f.send(protocol.EncodeComposerKeyPress(r, mods, seq, chat.DraftAttachmentOffer))
		} else {
			f.send(protocol.EncodeKeyPress(r, mods, seq))
		}
		return true
	})
	keys.ConnectKeyReleased(func(_, hardwareCode uint, _ gdk.ModifierType) {
		delete(i.keys, hardwareCode)
		if i.composing {
			filterInputMethod(i.im, keys)
		}
	})
	f.window.AddController(keys)
}

func (s scene) desktopDocumentInput(owner generated.GuiFocusOwnerFields) bool {
	return owner.Surface == 0 && s.chrome[generated.OPGuiStatusBar].Status.Flags&cuaDocumentInputFlag != 0
}

func (s scene) minibufferInput() bool {
	mini := s.chrome[generated.OPGuiMinibuffer].Mini
	return mini.Visible && mini.CursorPos != 0xffff
}

func (f *frontend) acceptsText() bool {
	owner := f.owner()
	if owner.Surface == fileTreeSurface || owner.Surface == gitStatusSurface {
		return false
	}
	if owner.Surface == 16 {
		return f.actMenuAcceptsText()
	}
	if owner.Surface == diagnosticsFocusSurface || owner.Surface == quickfixFocusSurface {
		return f.scene.minibufferInput()
	}
	if owner.Surface == 14 || owner.Surface == hoverFocusSurface {
		return false
	}
	if owner.Surface == 2 {
		chat := f.scene.chrome[generated.OPGuiAgentChat].AgentChat
		if f.scene.questionFocused() {
			return chat.Question.Editing
		}
		return chat.InputFocused && (chat.PromptVimMode == 1 || chat.PromptVimMode == 6)
	}
	if owner.Surface == pickerFocusSurface {
		return owner.Responder == pickerQueryResponder
	}
	if owner.Responder != 0 {
		return owner.Responder == pickerQueryResponder || owner.Responder == 2 || owner.Responder == 3
	}
	status := f.scene.chrome[generated.OPGuiStatusBar].Status
	return f.scene.minibufferInput() || status.Mode == 1 || status.Mode == 6 ||
		f.scene.desktopDocumentInput(owner)
}

type clipboardAction uint8

const (
	clipboardChordNone clipboardAction = iota
	clipboardChordCopy
	clipboardChordPaste
)

// ⌃⇧C and ⌃⇧V copy and paste in every profile and mode, as in every Linux
// terminal. They are handled before the keymap, so they are not bindings.
func clipboardChord(key uint, mods byte) clipboardAction {
	if mods != protocol.ModCtrl|protocol.ModShift {
		return clipboardChordNone
	}
	switch key {
	case gdk.KEY_c, gdk.KEY_C:
		return clipboardChordCopy
	case gdk.KEY_v, gdk.KEY_V:
		return clipboardChordPaste
	}
	return clipboardChordNone
}

// The BEAM owns the selection, so copy asks it for the same mode-aware copy
// as the macOS Edit menu; it answers with its own clipboard_write. An act menu
// holds no copyable text, as on macOS.
func (f *frontend) clipboardCopy() {
	if f.owner().Surface == actMenuSurface {
		return
	}
	f.send(protocol.EncodeGUICmdCopy())
}

// Middle-click pastes the primary selection, as in every Linux app. The paste
// event carries no position, so the text lands at the clicked pane's cursor:
// a click on a pane that does not hold input focuses it first.
func (f *frontend) primaryPaste(window uint16, generation uint64) {
	epoch := f.input.epoch
	clipboard := f.window.PrimaryClipboard()
	clipboard.ReadTextAsync(context.Background(), func(result gio.AsyncResulter) {
		text, err := clipboard.ReadTextFinish(result)
		if err == nil {
			f.receivePrimaryText(epoch, window, generation, text)
		}
	})
}

func (f *frontend) receivePrimaryText(epoch uint64, window uint16, generation uint64, text string) {
	if text == "" || f.input.epoch != epoch {
		return
	}
	if target := f.input.target; !target.mounted || target.window != window || target.generation != generation {
		f.send(protocol.EncodeGUIFocusWindow(window, generation))
	}
	f.send(protocol.EncodePaste(text))
}

func (f *frontend) clipboardPaste() {
	epoch := f.input.epoch
	target := f.actMenuTextTarget()
	clipboard := f.window.Clipboard()
	clipboard.ReadTextAsync(context.Background(), func(result gio.AsyncResulter) {
		text, err := clipboard.ReadTextFinish(result)
		if err == nil {
			f.receiveClipboardText(epoch, target, text)
		}
	})
}

func (f *frontend) receiveClipboardText(epoch uint64, target actMenuTarget, text string) {
	if text == "" || f.input.epoch != epoch {
		return
	}
	if target.bound {
		if packet := target.text(text); packet != nil {
			f.send(packet)
		}
	} else {
		f.send(protocol.EncodePaste(text))
	}
}

// Update local preedit presentation without sending text or changing the
// committed query. The owning surface decides where to display it.
func (f *frontend) queueFocusedPane() {
	if f.scene.questionFocused() {
		if conversation := f.chromeView.conversation; conversation != nil && conversation.question != nil {
			conversation.question.updateTyped(f.input.preedit)
			f.showConversation()
		}
		return
	}
	id := uint16(f.owner().WindowID)
	if f.owner().Surface == 2 && f.scene.chrome[generated.OPGuiAgentChat].AgentChat.InputFocused {
		id = protocol.AgentPromptWindowID
	}
	if pane := f.panes[id]; pane != nil {
		pane.view.QueueDraw()
	}
	if f.owner().Surface == actMenuSurface {
		if menu := f.chromeView.actMenu; menu != nil {
			menu.updateFilter(f.input.preedit)
		}
		return
	}
	if f.owner().Responder == pickerQueryResponder {
		f.updatePickerQuery()
		return
	}
	if f.chromeView.preedit != nil {
		f.chromeView.preedit.SetLabel(f.input.preedit)
	}
}

func wireModifiers(state gdk.ModifierType) (mods byte) {
	if state&gdk.ShiftMask != 0 {
		mods |= protocol.ModShift
	}
	if state&gdk.ControlMask != 0 {
		mods |= protocol.ModCtrl
	}
	if state&gdk.AltMask != 0 {
		mods |= protocol.ModAlt
	}
	// Meta is not Super: on X11 it usually shares a modifier with Alt, so
	// folding it in would turn every Alt chord into Alt+Super.
	if state&gdk.SuperMask != 0 {
		mods |= protocol.ModSuper
	}
	return mods
}

const chordModifiers = protocol.ModCtrl | protocol.ModAlt | protocol.ModSuper

// keymapEntry is one keyval a hardware key produces at a layout (group) and
// shift level, as gdk_display_map_keycode reports it.
type keymapEntry struct {
	group, level int
	keyval       uint
}

func (f *frontend) keymapEntries(hardwareCode uint) []keymapEntry {
	return mapKeycode(f.window.Widget.Display(), hardwareCode)
}

// chordKeyval names the key a Ctrl, Alt or Super chord matches. GTK hands us
// the keyval after Shift and the layout chose it, so ⌃⇧. would arrive as ⌃>
// on a US keyboard and ⌃: on a German one, and ⌃C on a Cyrillic layout would
// arrive as ⌃С. Like GTK's own shortcut matching, use the key's unshifted
// (level 0) keyval in the active layout, and when that layout is not Latin,
// the unshifted keyval in the first Latin layout. Shift stays a modifier.
// Keypad keys keep their keyval because Num Lock, not Shift, picks their level.
// AltGr symbols keep their keyval too.
func chordKeyval(keyval uint, entries []keymapEntry) uint {
	if keyval >= gdk.KEY_KP_Space && keyval <= gdk.KEY_KP_Equal {
		return keyval
	}
	// The layout that produced this keyval is the active one.
	active := -1
	for n, entry := range entries {
		if entry.keyval == keyval && (active < 0 || entry.level < entries[active].level) {
			active = n
		}
	}
	// AltGr (level 2 and up) is not a chord modifier GTK reports, so a
	// Ctrl+AltGr symbol keeps the symbol AltGr chose.
	if active >= 0 && entries[active].level >= 2 {
		return keyval
	}
	if active >= 0 {
		if base, ok := levelZero(entries, entries[active].group); ok && latinKeyval(base) {
			return base
		}
	}
	groups := make([]int, 0, len(entries))
	for _, entry := range entries {
		groups = append(groups, entry.group)
	}
	slices.Sort(groups)
	for _, group := range slices.Compact(groups) {
		if base, ok := levelZero(entries, group); ok && latinKeyval(base) {
			return base
		}
	}
	return gdk.KeyvalToLower(keyval)
}

func levelZero(entries []keymapEntry, group int) (uint, bool) {
	for _, entry := range entries {
		if entry.group == group && entry.level == 0 {
			return entry.keyval, true
		}
	}
	return 0, false
}

// Printable ASCII keysyms equal their code points.
func latinKeyval(keyval uint) bool { return keyval >= 0x20 && keyval <= 0x7e }

func keyCode(keyval uint, mods byte) (rune, byte) {
	switch keyval {
	case gdk.KEY_Return, gdk.KEY_KP_Enter:
		return 13, mods
	case gdk.KEY_Escape:
		return 27, mods
	case gdk.KEY_BackSpace:
		return 127, mods
	case gdk.KEY_Tab, gdk.KEY_ISO_Left_Tab:
		return 9, mods
	case gdk.KEY_Delete, gdk.KEY_KP_Delete:
		return 57349, mods
	case gdk.KEY_Left, gdk.KEY_KP_Left:
		return 57350, mods
	case gdk.KEY_Right, gdk.KEY_KP_Right:
		return 57351, mods
	case gdk.KEY_Up, gdk.KEY_KP_Up:
		return 57352, mods
	case gdk.KEY_Down, gdk.KEY_KP_Down:
		return 57353, mods
	case gdk.KEY_Home, gdk.KEY_KP_Home:
		return 57360, mods
	case gdk.KEY_End, gdk.KEY_KP_End:
		return 57361, mods
	case gdk.KEY_Page_Up, gdk.KEY_KP_Page_Up:
		return 57362, mods
	case gdk.KEY_Page_Down, gdk.KEY_KP_Page_Down:
		return 57363, mods
	}
	r := rune(gdk.KeyvalToUnicode(keyval))
	if mods&(protocol.ModCtrl|protocol.ModAlt|protocol.ModSuper) == 0 {
		mods &^= protocol.ModShift
	} else if mods&protocol.ModShift != 0 {
		r = rune(gdk.KeyvalToUnicode(gdk.KeyvalToLower(keyval)))
	}
	return r, mods
}
