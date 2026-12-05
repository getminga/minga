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

type inputState struct {
	im            *gtk.IMMulticontext
	widget        focusable
	sequence      uint32
	composing     bool
	preedit       string
	owner         generated.GuiFocusOwnerFields
	preeditSerial uint64
	binding       uint64
	keys          map[uint]generated.GuiFocusOwnerFields
	imKeyActive   bool
	imKeyRepeated bool
}

// Acquire the hardware key before any input-method or surface dispatch. A
// repeat belongs to the owner that saw its first press, never a new pane.
func (i *inputState) acquireKey(code uint, owner generated.GuiFocusOwnerFields) (repeated, crossedOwner bool) {
	if previous, held := i.keys[code]; held {
		return true, previous != owner
	}
	if i.keys == nil {
		i.keys = make(map[uint]generated.GuiFocusOwnerFields)
	}
	i.keys[code] = owner
	return false, false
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
	if im == nil {
		return
	}
	// Invalidate callbacks before Reset or FocusOut. The next binding uses a fresh context.
	i.binding++
	i.im, i.widget = nil, nil
	i.preedit, i.composing = "", false
	im.Reset()
	im.FocusOut()
	im.SetClientWidget(nil)
}

func (f *frontend) focusInput(target focusable) {
	i := &f.input
	if i.widget != target {
		i.detach()
		i.widget, i.owner = target, f.owner()
		i.im = f.newInputMethod()
		i.im.SetClientWidget(target)
		i.im.FocusIn()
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
		return i.binding == binding && i.owner == f.owner()
	}
	im.ConnectPreeditStart(func() {
		if current() {
			i.preeditSerial++
			i.composing = true
		}
	})
	im.ConnectPreeditChanged(func() {
		if current() {
			i.preedit, _, _ = i.im.PreeditString()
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
	im.ConnectCommit(func(text string) {
		if !current() || text == "" {
			return
		}
		if r, n := utf8.DecodeRuneInString(text); n == len(text) && !i.composing && i.imKeyActive {
			if f.actMenuKey(r, 0, i.imKeyRepeated) {
				return
			}
			f.send(protocol.EncodeKeyPress(r, 0, i.nextSequence()))
		} else if !f.actMenuText(text) {
			f.send(protocol.EncodePaste(text))
		}
	})
	return im
}

func (f *frontend) installInput() {
	i := &f.input
	keys := gtk.NewEventControllerKey()
	keys.SetPropagationPhase(gtk.PhaseCapture)
	keys.ConnectKeyPressed(func(keyval, hardwareCode uint, state gdk.ModifierType) bool {
		if f.failed || f.cols == 0 {
			return false
		}
		repeated, crossedOwner := i.acquireKey(hardwareCode, f.owner())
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
		if !i.composing && mods == 0 && (keyval == gdk.KEY_Return || keyval == gdk.KEY_KP_Enter || keyval == gdk.KEY_space) {
			if button, ok := f.window.Focus().(*gtk.Button); ok {
				if repeated {
					return true
				}
				root, _, modal := f.modalFocus()
				if !modal || root != nil && button.IsAncestor(root) {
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
		if i.im != nil && (i.composing || f.acceptsText() && (textKey || unicodeChord)) {
			i.imKeyActive, i.imKeyRepeated = true, repeated
			filtered := filterInputMethod(i.im, keys)
			i.imKeyActive = false
			if filtered {
				return true
			}
		}
		r, mods := keyCode(keyval, mods)
		if r == 0 {
			return false
		}
		if !i.composing {
			if f.actMenuKey(r, mods, repeated) || f.reviewConfirmationKey(r, mods, repeated) ||
				f.tasksKey(r, mods, repeated) || f.reviewKey(r, mods, repeated) {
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

func (f *frontend) acceptsText() bool {
	owner := f.owner()
	if owner.Surface == 16 {
		return f.actMenuAcceptsText()
	}
	if owner.Surface == 14 {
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
	mini := f.scene.chrome[generated.OPGuiMinibuffer].Mini
	mode := f.scene.chrome[generated.OPGuiStatusBar].Status.Mode
	return mini.Visible && mini.CursorPos != 0xffff || mode == 1 || mode == 6
}

func (f *frontend) clipboardPaste() {
	owner := f.owner()
	target := f.actMenuTextTarget()
	clipboard := f.window.Clipboard()
	clipboard.ReadTextAsync(context.Background(), func(result gio.AsyncResulter) {
		text, err := clipboard.ReadTextFinish(result)
		if err == nil && text != "" && f.owner() == owner {
			if target.bound {
				if packet := target.text(text); packet != nil {
					f.send(packet)
				}
			} else {
				f.send(protocol.EncodePaste(text))
			}
		}
	})
}

func (f *frontend) queueFocusedPane() {
	id := uint16(f.owner().WindowID)
	if f.owner().Surface == 2 && f.scene.chrome[generated.OPGuiAgentChat].AgentChat.InputFocused {
		id = protocol.AgentPromptWindowID
	}
	if pane := f.panes[id]; pane != nil {
		pane.view.QueueDraw()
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
