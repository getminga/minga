package main

import (
	"testing"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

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
		if repeated, crossed := input.acquireKey(key, owner); repeated || crossed {
			t.Fatalf("fresh physical press rejected for owner %+v", owner)
		}
		if repeated, crossed := input.acquireKey(key, owner); !repeated || crossed {
			t.Fatalf("same-owner repeat not recognized for %+v", owner)
		}
		for _, other := range owners[n+1:] {
			if repeated, crossed := input.acquireKey(key, other); !repeated || !crossed {
				t.Fatalf("held key crossed from %+v to %+v", owner, other)
			}
		}
		delete(input.keys, key)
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
