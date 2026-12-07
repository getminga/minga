package main

import (
	"bytes"
	"strings"
	"testing"

	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestFocusedHover(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.FocusedHoverTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		var sent [][]byte
		f := newFrontend(app, func(packet []byte) bool { sent = append(sent, packet); return true }, app.Quit)
		hover := protocol.HoverPopup{Visible: true, Focused: true, ScrollOffset: 25}
		for range 25 {
			hover.Lines = append(hover.Lines, protocol.RichLine{Segments: []protocol.RichSegment{{Text: "Documentation paragraph"}}})
		}
		hover.Lines = append(hover.Lines, protocol.RichLine{LineType: 6}, protocol.RichLine{Segments: []protocol.RichSegment{{Text: "Local guide", LinkID: 2, Style: 15}}})
		offer := protocol.HoverAction{Offer: 42, Actions: true, CopyDocument: true, CloseDocument: true, DocumentLinks: true}
		f.scene.chrome = map[byte]protocol.ChromePayload{
			generated.OPGuiHoverPopup:  {Hover: hover},
			generated.OPGuiHoverAction: {HoverAction: offer},
			generated.OPGuiFocusOwner:  {FocusOwner: generated.GuiFocusOwnerFields{Surface: hoverFocusSurface}},
		}
		f.window.SetDefaultSize(800, 540)
		f.window.Present()
		modelineAfterFrame(t, app, f, "focused hover", func() bool {
			return f.chromeView.hover != nil && f.chromeView.hover.Mapped() && f.chromeView.hoverScroll.VAdjustment().Value() > 0
		}, func() {
			text, buttons := modelineChildren(f.chromeView.hover)
			if !strings.Contains(strings.Join(text, " "), "Tab/↩ link") {
				t.Errorf("focused link guidance absent: %q", text)
			}
			for label, id := range map[string]uint16{"Copy · y": protocol.HoverActionCopy, "Close · q/Esc": protocol.HoverActionClose, "Actions · g.": 1} {
				button := buttons[label]
				if button == nil || !button.Mapped() {
					t.Errorf("missing persistent footer control %q", label)
					continue
				}
				button.Emit("clicked")
				if len(sent) == 0 || !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIHoverOpenAction(42, id)) {
					t.Errorf("%s did not retain its offer/action", label)
				}
			}
			link := f.chromeView.hoverFocus.LastChild().(*gtk.Button)
			link.Emit("clicked")
			if len(sent) == 0 || !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIHoverOpenAction(42, 2)) {
				t.Error("selected link lost its identity")
			}
			offer.Offer++
			offer.DocumentLinks = false
			f.scene.chrome = map[byte]protocol.ChromePayload{
				generated.OPGuiHoverPopup:  {Hover: protocol.HoverPopup{Visible: true, Focused: true, Lines: hover.Lines[:1]}},
				generated.OPGuiHoverAction: {HoverAction: offer},
				generated.OPGuiFocusOwner:  {FocusOwner: generated.GuiFocusOwnerFields{Surface: hoverFocusSurface}},
			}
			f.publishChrome()
			before := len(sent)
			for _, button := range buttons {
				button.Emit("clicked")
			}
			link.Emit("clicked")
			if len(sent) != before {
				t.Error("retired controls activated a replacement hover")
			}
			text, _ = modelineChildren(f.chromeView.hover)
			if strings.Contains(strings.Join(text, " "), "Tab/↩ link") {
				t.Errorf("link guidance without links: %q", text)
			}
			completed = true
			app.Quit()
		})
	})
	if status := app.Run([]string{"focused-hover-test"}); status != 0 || !completed {
		t.Errorf("focused hover fixture did not complete (status %d)", status)
	}
}
