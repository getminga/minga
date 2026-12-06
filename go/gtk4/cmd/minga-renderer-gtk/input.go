package main

import (
	"context"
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

func (f *frontend) bindInputMethod(target focusable) {
	i := &f.input
	if i.widget == target {
		return
	}
	i.detach()
	i.widget, i.owner = target, f.owner()
	i.im = f.newInputMethod()
	i.im.SetClientWidget(target)
	i.im.FocusIn()
	f.queueFocusedPane()
}

// A native key can arrive before the window's activation/focus callback has
// installed the IM. Acquire it from the committed document before filtering
// text, without moving native accessibility focus or guessing a new owner.
func (f *frontend) textInputMethod() *gtk.IMMulticontext {
	i := &f.input
	if i.im == nil {
		target := f.scene.inputTarget()
		if target == i.target && target.mounted && target.owner.Surface == 0 &&
			target.owner.Responder == 0 && !f.scene.minibufferInput() {
			if pane := f.panes[target.window]; pane != nil {
				f.bindInputMethod(pane.view)
			}
		}
	}
	return i.im
}

func (f *frontend) focusInput(root gtk.Widgetter, target focusable, siblings ...gtk.Widgetter) {
	i := &f.input
	f.bindInputMethod(target)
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
		if !i.composing && !f.scene.minibufferInput() && mods == 0 && (keyval == gdk.KEY_Return || keyval == gdk.KEY_KP_Enter || keyval == gdk.KEY_space) {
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
		if mods == protocol.ModCtrl|protocol.ModShift && (keyval == gdk.KEY_V || keyval == gdk.KEY_v) {
			f.clipboardPaste()
			return true
		}
		unicodeChord := mods == protocol.ModCtrl|protocol.ModShift && (keyval == gdk.KEY_u || keyval == gdk.KEY_U)
		// Committed modal keys are not text. A running preedit can still consume Return to finish composition.
		textKey := plain && keyval != gdk.KEY_Escape && keyval != gdk.KEY_Return && keyval != gdk.KEY_KP_Enter
		if i.composing || f.acceptsText() && (textKey || unicodeChord) {
			if im := f.textInputMethod(); im != nil {
				i.imKeyActive, i.imKeyRepeated = true, repeated
				filtered := filterInputMethod(im, keys)
				i.imKeyActive = false
				if filtered {
					return true
				}
			}
		}
		r, mods := keyCode(keyval, mods)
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
	if owner.Surface == fileTreeSurface {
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
	if state&(gdk.SuperMask|gdk.MetaMask) != 0 {
		mods |= protocol.ModSuper
	}
	return mods
}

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
