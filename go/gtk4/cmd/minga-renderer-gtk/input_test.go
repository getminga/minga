package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestCUASelectionAdmitsIMEWithoutGivingVimVisualItsPendingText(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{chrome: map[byte]protocol.ChromePayload{
			generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: 1}},
			generated.OPGuiStatusBar:  {Status: protocol.StatusBar{Mode: 2, Flags: cuaDocumentInputFlag}},
		}},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	f.input.transition(f.scene.inputTarget())
	binding := f.input.binding
	if !f.acceptsText() {
		t.Fatal("desktop selection refused native IME input")
	}
	f.commitInputText(binding, "日本")
	f.scene.chrome[generated.OPGuiStatusBar] = protocol.ChromePayload{Status: protocol.StatusBar{Mode: 2}}
	f.input.transition(f.scene.inputTarget())
	if f.acceptsText() {
		t.Fatal("Vim Visual mode claimed ordinary modal keys for the IME")
	}
	f.commitInputText(binding, "旧")
	if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodePaste("日本")) {
		t.Fatalf("composition crossed input owners: %x", packets)
	}
}

func TestHeldPhysicalKeyCannotCrossDecisionSurfaces(t *testing.T) {
	var input inputState
	const key = 29
	owners := []generated.GuiFocusOwnerFields{
		{Surface: 0, WindowID: 1},
		{Surface: 14, WindowID: 1},
		{Surface: actMenuSurface, WindowID: 1},
		{Surface: 0, WindowID: 7},
		{Surface: 7, WindowID: 7, Generation: 91},
		{Surface: 7, WindowID: 7, Generation: 92},
	}
	for n, owner := range owners {
		input.transition(inputTarget{owner: owner})
		if repeated, crossed := input.acquireKey(key); repeated || crossed {
			t.Fatalf("fresh physical press rejected for owner %+v", owner)
		}
		if repeated, crossed := input.acquireKey(key); !repeated || crossed {
			t.Fatalf("same-owner repeat not recognized for %+v", owner)
		}
		for _, other := range owners[n+1:] {
			input.transition(inputTarget{owner: other})
			if repeated, crossed := input.acquireKey(key); !repeated || !crossed {
				t.Fatalf("held key crossed from %+v to %+v", owner, other)
			}
		}
		delete(input.keys, key)
	}
}

func TestPendingTextAndHeldKeyBelongToDocumentNotPane(t *testing.T) {
	const windowID = 7
	var packets [][]byte
	f := frontend{
		scene: scene{
			Snapshot: frame.Snapshot{Windows: map[uint16]protocol.WindowContent{
				windowID: {ID: windowID, AccessibilityGeneration: 91, ContentEpoch: 1},
			}},
			chrome: map[byte]protocol.ChromePayload{
				generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{WindowID: windowID}},
			},
		},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	commit := func(generation uint64, contentEpoch uint32) {
		f.scene.Windows[windowID] = protocol.WindowContent{ID: windowID, AccessibilityGeneration: generation, ContentEpoch: contentEpoch}
		f.input.transition(f.scene.inputTarget())
	}
	commit(91, 1)
	epoch := f.input.epoch
	binding := f.input.binding
	const heldKey = 29
	f.input.acquireKey(heldKey)
	commit(91, 2) // A normal document edit is not a new document.
	f.receiveClipboardText(epoch, actMenuTarget{}, "before")
	f.commitInputText(binding, "編")
	if len(packets) != 2 || !bytes.Equal(packets[0], protocol.EncodePaste("before")) || !bytes.Equal(packets[1], protocol.EncodePaste("編")) {
		t.Fatalf("ordinary edit discarded pending clipboard or IM text: %x", packets)
	}
	commit(92, 3) // Same focus owner, different buffer.
	f.receiveClipboardText(epoch, actMenuTarget{}, "late")
	f.commitInputText(binding, "旧")
	if repeated, crossed := f.input.acquireKey(heldKey); !repeated || !crossed {
		t.Fatal("held physical key acquired the replacement document")
	}
	commit(91, 4) // Even a return to the original document retires the old callback.
	f.receiveClipboardText(epoch, actMenuTarget{}, "later")
	f.commitInputText(binding, "旧")
	epoch = f.input.epoch
	binding = f.input.binding
	f.input.invalidate() // Native window deactivation.
	f.receiveClipboardText(epoch, actMenuTarget{}, "inactive")
	f.commitInputText(binding, "旧")
	if len(packets) != 2 {
		t.Fatalf("stale clipboard or IM callback sent text: %x", packets)
	}
	f.receiveClipboardText(f.input.epoch, actMenuTarget{}, "current")
	f.commitInputText(f.input.binding, "新")
	if len(packets) != 4 || !bytes.Equal(packets[2], protocol.EncodePaste("current")) || !bytes.Equal(packets[3], protocol.EncodePaste("新")) {
		t.Fatalf("new clipboard and IM callbacks did not acquire the current document: %x", packets)
	}
}

func TestComposerPasteUsesReservedPromptDocument(t *testing.T) {
	var packets [][]byte
	f := frontend{
		scene: scene{
			Snapshot: frame.Snapshot{Windows: map[uint16]protocol.WindowContent{
				7:                            {AccessibilityGeneration: 10},
				protocol.AgentPromptWindowID: {AccessibilityGeneration: 11},
			}},
			chrome: map[byte]protocol.ChromePayload{
				generated.OPGuiFocusOwner: {FocusOwner: generated.GuiFocusOwnerFields{Surface: 2, WindowID: 7}},
				generated.OPGuiAgentChat:  {AgentChat: protocol.AgentChat{InputFocused: true}},
			},
		},
		send: func(packet []byte) bool { packets = append(packets, packet); return true },
	}
	f.input.transition(f.scene.inputTarget())
	epoch := f.input.epoch
	f.scene.Windows[7] = protocol.WindowContent{AccessibilityGeneration: 12}
	f.input.transition(f.scene.inputTarget())
	f.receiveClipboardText(epoch, actMenuTarget{}, "draft")
	f.scene.Windows[protocol.AgentPromptWindowID] = protocol.WindowContent{AccessibilityGeneration: 13}
	f.input.transition(f.scene.inputTarget())
	f.receiveClipboardText(epoch, actMenuTarget{}, "old draft")
	if len(packets) != 1 || !bytes.Equal(packets[0], protocol.EncodePaste("draft")) {
		t.Fatalf("paste was not scoped to the reserved composer document: %x", packets)
	}
}

func TestModalHasNoBackgroundFocusFallbackBeforeMount(t *testing.T) {
	for _, payload := range []protocol.ChromePayload{
		{Opcode: generated.OPGuiActMenu, ActMenu: generated.GuiActMenuFields{Visible: 1, OfferID: 41}},
		{Opcode: generated.OPGuiMinibuffer, Mini: protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 42}},
	} {
		f := frontend{scene: scene{chrome: map[byte]protocol.ChromePayload{payload.Opcode: payload}}}
		root, target, active := f.modalFocus()
		if !active || root != nil || target != nil {
			t.Fatalf("unmounted modal %d must trap focus until its own view is ready", payload.Opcode)
		}
	}
}
