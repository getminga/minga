package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestModelineRankAndEssentialOverflow(t *testing.T) {
	makeItems := func() []modelineItem {
		return []modelineItem{
			{segment: protocol.StatusSegment{Name: "mode"}, full: modelineVariant{width: 40}},
			{segment: protocol.StatusSegment{Name: "filename", HasCompact: true}, full: modelineVariant{width: 100}, short: modelineVariant{width: 60}},
			{segment: protocol.StatusSegment{Name: "git", Drop: 4}, full: modelineVariant{width: 20}},
			{segment: protocol.StatusSegment{Name: "minga", Drop: 5, HasCompact: true}, full: modelineVariant{width: 50}, short: modelineVariant{width: 15}},
			{segment: protocol.StatusSegment{Name: "warnings", Drop: 6}, full: modelineVariant{width: 20}},
			{segment: protocol.StatusSegment{Name: "filetype", Drop: 2}, full: modelineVariant{width: 25}},
			{segment: protocol.StatusSegment{Name: "position", Drop: 3}, full: modelineVariant{width: 20}},
		}
	}
	for _, tc := range []struct {
		budget, essential int
		gone              []string
		compact           []string
	}{
		{400, 400, nil, nil},
		{285, 285, []string{"filetype"}, nil},
		{260, 260, []string{"filetype", "position"}, nil},
		{230, 230, []string{"git", "filetype", "position"}, nil},
		{200, 200, []string{"git", "filetype", "position"}, []string{"minga"}},
		{150, 300, []string{"git", "warnings", "filetype", "position"}, []string{"minga"}},
		{130, 130, []string{"git", "warnings", "filetype", "position"}, []string{"filename", "minga"}},
	} {
		items := makeItems()
		fitNativeModeline(items, tc.budget, tc.essential)
		for _, item := range items {
			if item.dropped != slices.Contains(tc.gone, item.segment.Name) || item.compact != slices.Contains(tc.compact, item.segment.Name) {
				t.Errorf("%d/%d: %s dropped=%t compact=%t", tc.budget, tc.essential, item.segment.Name, item.dropped, item.compact)
			}
		}
	}
	items := makeItems()
	fitNativeModeline(items, 70, 70)
	modelinePrefix(items, 70)
	if items[0].dropped || !items[1].dropped || !items[3].dropped || modelineWidth(items) > 70 {
		t.Fatalf("overflow did not retain whole ordered prefix: %+v", items)
	}
}

func TestModelineNoticePressureProtectsModeAndAttention(t *testing.T) {
	for _, tc := range []struct {
		budget   int
		combined bool
	}{
		{220, false},
		{180, true},
	} {
		items := []modelineItem{
			{segment: protocol.StatusSegment{Name: "mode"}, full: modelineVariant{width: 40}},
			{segment: protocol.StatusSegment{Name: "needs_you"}, full: modelineVariant{width: 60}},
			{segment: protocol.StatusSegment{Name: "filename", HasCompact: true}, full: modelineVariant{width: 100}, short: modelineVariant{width: 60}},
		}
		available, overflow, combined := fitModelineRow(items, tc.budget, 100, 60, 40, false)
		if !overflow || combined != tc.combined || items[0].dropped || items[1].dropped || !items[2].dropped {
			t.Errorf("%d: overflow=%t combined=%t items=%+v", tc.budget, overflow, combined, items)
		}
		if combined && available != 0 || !combined && available < 60 {
			t.Errorf("%d: notice room = %d", tc.budget, available)
		}
	}
}

func TestReviewSourceActionOverflowPreservesDurableModelineFacts(t *testing.T) {
	for _, tc := range []struct {
		budget int
		more   bool
	}{
		{220, true},
		{160, false},
	} {
		items := []modelineItem{
			{segment: protocol.StatusSegment{Name: "mode"}, full: modelineVariant{width: 40}},
			{segment: protocol.StatusSegment{Name: "filename"}, full: modelineVariant{width: 50}},
			{segment: protocol.StatusSegment{Name: "problem"}, full: modelineVariant{width: 45}},
			{segment: protocol.StatusSegment{Name: "review_keep", Drop: 7}, full: modelineVariant{width: 80}},
			{segment: protocol.StatusSegment{Name: "review_reject", Drop: 7}, full: modelineVariant{width: 80}},
		}
		_, more, _ := fitModelineRow(items, tc.budget, 0, 0, 50, false)
		if more != tc.more || items[0].dropped || items[1].dropped || items[2].dropped || !items[3].dropped || !items[4].dropped {
			t.Errorf("%d: source action inspection displaced a durable fact or lost its route: %+v, More=%v", tc.budget, items, more)
		}
	}
}

func TestModelineMarksAndInspectionLinks(t *testing.T) {
	for _, tc := range []struct {
		segment protocol.StatusSegment
		compact bool
		want    string
	}{
		{protocol.StatusSegment{Name: "minga", State: 1, Text: "Minga here 2/3", Compact: "2/3"}, true, "◐ 2/3"},
		{protocol.StatusSegment{Name: "needs_you", State: 2, Text: "Needs you 3"}, false, "◉ Needs you 3"},
		{protocol.StatusSegment{Name: "errors", Text: "2"}, false, "⊗ 2"},
		{protocol.StatusSegment{Name: "warnings", Text: "1"}, false, "⚠ 1"},
	} {
		if got := modelineText(tc.segment, tc.compact); got != tc.want {
			t.Errorf("got %q, want %q", got, tc.want)
		}
	}
	line := protocol.RichLine{Segments: []protocol.RichSegment{{Text: "File <a> & b", LinkID: 19, Style: 15}}}
	if got := hoverMarkup(line, 42); got != `<a href="19" title="File &lt;a&gt; &amp; b"><b>File &lt;a&gt; &amp; b</b></a>` {
		t.Errorf("hover: %s", got)
	}
	if got := hoverMarkup(line, 0); got != `<b>File &lt;a&gt; &amp; b</b>` {
		t.Errorf("unoffered hover: %s", got)
	}
}

func modelineFixture() protocol.StatusBar {
	return protocol.StatusBar{
		PendingKeys:           "SPC a",
		ModelineInspectionKey: "SPC h m",
		Left: []protocol.StatusSegment{
			{Name: "mode", Text: "NORMAL", Label: "Normal mode · Commands", Key: "SPC", Command: "which_key_open"},
			{Name: "needs_you", Text: "Needs you 2", Label: "2 tasks need you", State: 2, Key: "SPC a a", Command: "agent_tasks", HasCompact: true, Compact: "2"},
			{Name: "filename", Text: "project/lib/retry.ex ●", Label: "project/lib/retry.ex, unsaved", Key: "SPC ,", Command: "buffer_list", HasCompact: true, Compact: "lib/retry.ex ●"},
			{Name: "change", Text: "change 1/2", Label: "Minga's change 1 of 2", Key: "]h", Command: "targeted-change:123"},
			{Name: "git", Text: "main +11", Drop: 4},
			{Name: "minga", Text: "Minga here 2/3", Label: "Minga is working, step 2 of 3", Command: "toggle_agent_conversation:first", State: 1, Drop: 5, HasCompact: true, Compact: "2/3"},
			{Name: "errors", Text: "2", Label: "2 errors", Key: "SPC c x", Command: "diagnostics_list"},
			{Name: "warnings", Text: "1", Label: "1 warning", Drop: 6},
			{Name: "config", Text: "config: defaults", Label: "Config failed, using defaults", Command: "open_config"},
		},
		Right: []protocol.StatusSegment{{Name: "filetype", Text: "Elixir", Drop: 2}, {Name: "position", Text: "261:43", Drop: 3}},
	}
}

func modelineChildren(bar *gtk.Box) ([]string, map[string]*gtk.Button) {
	var texts []string
	buttons := map[string]*gtk.Button{}
	var visit func(gtk.Widgetter)
	visit = func(child gtk.Widgetter) {
		switch w := child.(type) {
		case *gtk.Button:
			text := w.Label()
			if l, ok := w.Child().(*gtk.Label); ok {
				text = l.Text()
			}
			texts = append(texts, text)
			buttons[text] = w
		case *gtk.Label:
			texts = append(texts, w.Text())
		case *gtk.Box:
			for c := w.FirstChild(); c != nil; c = gtk.BaseWidget(c).NextSibling() {
				visit(c)
			}
		}
	}
	visit(bar)
	return texts, buttons
}

// Resize and hover allocation are asynchronous on Wayland. Advance only
// after a real frame satisfies the stage's presentation condition.
func modelineAfterFrame(t *testing.T, app *gtk.Application, f *frontend, stage string, ready func() bool, next func()) {
	t.Helper()
	clock, ok := f.window.FrameClock().(*gdk.FrameClock)
	if !ok {
		t.Error("presented window has no frame clock")
		app.Quit()
		return
	}
	queued := false
	var signal glib.SignalHandle
	deadline := glib.TimeoutSecondsAdd(10, func() {
		t.Errorf("timed out waiting for %s presentation (modeline %d px, editor %d px, root %d px)", stage, f.modelineWidth, f.width, f.root.Width())
		app.Quit()
	})
	signal = clock.ConnectAfterPaint(func() {
		if queued {
			return
		}
		queued = true
		glib.IdleAdd(func() {
			queued = false
			if !ready() {
				f.window.QueueDraw()
				return
			}
			clock.HandlerDisconnect(signal)
			glib.SourceRemove(deadline)
			next()
		})
	})
	f.window.QueueDraw()
}

// Wayland compositors own the size of a mapped toplevel. Map the same fixture
// at each requested default size instead of assuming an in-place resize.
func modelinePresentAt(f *frontend, width int) {
	f.window.SetVisible(false)
	f.window.SetDefaultSize(width, 720)
	f.window.Present()
}

// This is a controlled semantic fixture, not a BEAM session. It uses the real
// GTK widget measurement, allocation and activation paths under Xvfb.
func TestNativeModelineWidgets(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.ModelineTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		var sent [][]byte
		f := newFrontend(app, func(packet []byte) bool { sent = append(sent, packet); return true }, app.Quit)
		f.window.SetTitle("Modeline controlled fixture")
		status := modelineFixture()
		f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: status}}
		f.window.Present()
		afterFrame := func(stage string, ready func() bool, next func()) {
			modelineAfterFrame(t, app, f, stage, ready, next)
		}
		presentAt := func(width int) { modelinePresentAt(f, width) }
		afterFrame("normal modeline", func() bool {
			return f.modelineWidth >= 1000 && f.chromeView.modeline != nil && f.chromeView.modeline.Mapped()
		}, func() {
			text, buttons := modelineChildren(f.chromeView.modeline)
			t.Logf("normal %d px: %q", f.modelineWidth, text)
			if f.width != f.modelineWidth {
				t.Errorf("without a sidebar, editor width %d must match full modeline width %d", f.width, f.modelineWidth)
			}
			for _, want := range []string{"NORMAL", "◉ Needs you 2", "project/lib/retry.ex ●", "change 1/2", "main +11", "◐ Minga here 2/3", "⊗ 2", "⚠ 1", "config: defaults", "SPC a", "Elixir", "261:43"} {
				if !slices.Contains(text, want) {
					t.Errorf("normal missing %q", want)
				}
			}
			stale := buttons["change 1/2"]
			if stale == nil {
				app.Quit()
				return
			}
			stale.Emit("clicked")
			if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("targeted-change:123")) {
				t.Error("wrong presented change command")
			}
			task := buttons["◐ Minga here 2/3"]
			if task == nil {
				t.Error("task chip missing")
				app.Quit()
				return
			}
			task.Emit("clicked")
			if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("toggle_agent_conversation:first")) {
				t.Error("task chip lost the presented conversation")
			}
			mode := buttons["NORMAL"]
			if mode == nil {
				t.Error("mode chip missing")
				app.Quit()
				return
			}
			mode.Emit("clicked")
			if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("which_key_open")) {
				t.Error("mode chip did not open Commands")
			}
			status.Left = slices.Clone(status.Left)
			status.Left[5].Command = "toggle_agent_conversation:second"
			status.Left[0].Key = ""
			f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: status}}
			f.publishChrome()
			before := len(sent)
			task.Emit("clicked")
			mode.Emit("clicked")
			if len(sent) != before {
				t.Error("retired task or mode chip acquired a replacement")
			}
			_, replacement := modelineChildren(f.chromeView.modeline)
			if replacement["◐ Minga here 2/3"] == nil || replacement["NORMAL"] == nil {
				t.Error("replacement chips missing")
				app.Quit()
				return
			}
			replacement["◐ Minga here 2/3"].Emit("clicked")
			if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("toggle_agent_conversation:second")) {
				t.Error("replacement lost its exact task target")
			}
			if hint := replacement["NORMAL"].TooltipText(); hint != "Normal mode · Commands" {
				t.Errorf("mode chip advertised an unavailable shortcut: %q", hint)
			}
			presentAt(490)
			afterFrame("compact modeline", func() bool { return f.modelineWidth <= 490 }, func() {
				text, buttons = modelineChildren(f.chromeView.modeline)
				t.Logf("compact %d px: %q", f.modelineWidth, text)
				if f.modelineWidth >= 600 || slices.Contains(text, "main +11") || slices.Contains(text, "Elixir") || !slices.Contains(text, "More ›") {
					t.Error("compact fit did not drop optional chips and expose More")
				}
				before := len(sent)
				stale.Emit("clicked")
				if len(sent) != before {
					t.Error("retired widget activated a command")
				}
				if f.chromeView.modeline.Width() > f.modelineWidth {
					t.Errorf("compact bar allocated %d > %d", f.chromeView.modeline.Width(), f.modelineWidth)
				}
				if more := buttons["More ›"]; more != nil {
					if more.TooltipText() != "Inspect modeline · SPC h m" {
						t.Errorf("More did not teach authored inspection key: %q", more.TooltipText())
					}
					more.Emit("clicked")
					if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("inspect_modeline")) {
						t.Error("More did not send the inspection command")
					}
				}
				// Deliver a controlled rich hover to exercise native offer presentation.
				hover := protocol.HoverPopup{Visible: true, Focused: true, ScrollOffset: 20}
				for range 30 {
					hover.Lines = append(hover.Lines, protocol.RichLine{Segments: []protocol.RichSegment{{Text: "File: very long distinct directory / notes.md · SPC ,", LinkID: 19, Style: 14}}})
				}
				offer := protocol.HoverAction{Offer: 42}
				f.scene.chrome = map[byte]protocol.ChromePayload{
					generated.OPGuiStatusBar:   {Status: status},
					generated.OPGuiHoverPopup:  {Hover: hover},
					generated.OPGuiHoverAction: {HoverAction: offer},
					generated.OPGuiFocusOwner:  {FocusOwner: generated.GuiFocusOwnerFields{Surface: hoverFocusSurface}},
				}
				f.publishChrome()
				afterFrame("scrolled inspection", func() bool {
					if f.chromeView.hover == nil || !f.chromeView.hover.Mapped() {
						return false
					}
					adjustment := f.chromeView.hoverScroll.VAdjustment()
					return adjustment.PageSize() > 0 && adjustment.Value() > 0
				}, func() {
					adjustment := f.chromeView.hoverScroll.VAdjustment()
					if adjustment.Upper() <= adjustment.PageSize() {
						t.Error("inspection document cannot scroll")
					}
					if adjustment.Value() <= 0 {
						t.Error("authored inspection row was not scrolled into view after allocation")
					}
					link := f.chromeView.hoverFocus.FirstChild().(*gtk.Button)
					link.Emit("clicked")
					if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIHoverOpenAction(42, 19)) {
						t.Error("inspection activation lost offer/action identity")
					}
					f.scene.chrome = map[byte]protocol.ChromePayload{
						generated.OPGuiStatusBar:   {Status: status},
						generated.OPGuiHoverPopup:  {Hover: hover},
						generated.OPGuiHoverAction: {HoverAction: protocol.HoverAction{Offer: 43}},
						generated.OPGuiFocusOwner:  {FocusOwner: generated.GuiFocusOwnerFields{Surface: hoverFocusSurface}},
					}
					f.publishChrome()
					before := len(sent)
					link.Emit("clicked")
					if len(sent) != before {
						t.Error("retired hover link activated a replacement offer")
					}
					notice := status
					notice.Message = "No matches for “a very long project query” in this buffer"
					notice.MessageActions = []generated.EmptyListAction{{ID: "notice_action:17:0", Key: "SPC s p", Label: "search the project"}}
					f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: notice}}
					f.publishChrome()
					_, controls := modelineChildren(f.chromeView.modeline)
					step := controls["SPC s p"]
					if step == nil {
						t.Error("compact notice lost its offered key")
					} else {
						step.Emit("clicked")
						if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("notice_action:17:0")) {
							t.Error("compact key lost exact offer")
						}
					}
					notice.MessageActions = append(notice.MessageActions, generated.EmptyListAction{ID: "notice_action:17:1", Key: "SPC a ?", Label: "ask Minga"})
					f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: notice}}
					f.publishChrome()
					_, controls = modelineChildren(f.chromeView.modeline)
					details := controls["Actions…"]
					if details == nil {
						t.Errorf("compact multi-action notice has no details route: %v", controls)
					} else {
						details.Emit("clicked")
						if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("notice_details:notice_action:17:0")) {
							t.Error("notice did not retain its exact offer")
						}
					}
					notice.PendingKeys = ""
					f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: notice}}
					f.publishChrome()
					presentAt(220)
					// The native header can impose a minimum a few pixels wider than the default size.
					afterFrame("extreme modeline", func() bool { return f.modelineWidth <= 230 }, func() {
						texts, controls := modelineChildren(f.chromeView.modeline)
						t.Logf("extreme notice %d px: %q", f.modelineWidth, texts)
						if !slices.Contains(texts, "NORMAL") || !slices.Contains(texts, "◉ 2") {
							t.Errorf("combined More displaced mode or attention: %q", texts)
						}
						more := controls["More ›"]
						if more == nil || more.TooltipText() != "Inspect modeline and notice" {
							t.Error("combined More absent")
						} else {
							more.Emit("clicked")
							if !bytes.Equal(sent[len(sent)-1], protocol.EncodeGUIExecuteCommand("inspect_modeline_notice:notice_action:17:0")) {
								t.Error("combined More lost notice identity")
							}
						}
						notice.MessageActions = []generated.EmptyListAction{{ID: "notice_action:18:0", Label: "start fresh"}}
						f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: notice}}
						f.publishChrome()
						before := len(sent)
						if more != nil {
							more.Emit("clicked")
						}
						if details != nil {
							details.Emit("clicked")
						}
						if len(sent) != before {
							t.Error("stale notice activated replacement")
						}
						completed = true
						app.Quit()
					})
				})
			})
		})
	})
	if status := app.Run([]string{"modeline-test"}); status != 0 {
		t.Errorf("GTK application exited with status %d", status)
	}
	if !completed {
		t.Error("native modeline fixture did not complete")
	}
}

// A private receipt driver can check computed AT-SPI names, which GTK's Go
// bindings do not expose. Run it outside the GTK thread so AT-SPI requests
// are serviced while the stage's allocated widgets are still mapped.
func modelineAccessibilityReceipt(t *testing.T, stage string, names []string, next func()) {
	t.Helper()
	checker := os.Getenv("MINGA_MODELINE_ATSPI_CHECK")
	if checker == "" {
		next()
		return
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		output, err := exec.CommandContext(ctx, checker, append([]string{stage}, names...)...).CombinedOutput()
		glib.IdleAdd(func() {
			if err != nil || len(bytes.TrimSpace(output)) == 0 {
				t.Errorf("%s AT-SPI receipt: %v\n%s", stage, err, output)
			} else {
				t.Logf("%s AT-SPI receipt:\n%s", stage, output)
			}
			next()
		})
	}()
}

func TestModelineNoticeEchoGeometry(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	plain := modelineFixture()
	plain.Left = plain.Left[:3]
	plain.Message = "No references to parse"
	plain.MessageActions = []generated.EmptyListAction{
		{ID: "notice_action:71:0", Key: "SPC c d", Label: "go to definition"},
		{ID: "notice_action:71:1", Key: "SPC a ?", Label: "ask Minga"},
	}
	long := plain
	long.Message = "No matches for “a very long project query that cannot be shown in full” in this buffer"
	long.MessageActions = []generated.EmptyListAction{
		{ID: "notice_action:72:0", Key: "SPC s p", Label: "search the entire project for the selected text"},
		{ID: "notice_action:72:1", Key: "SPC a ?", Label: "ask Minga to explain the missing result"},
	}
	dense := modelineFixture()
	dense.Message = long.Message
	dense.MessageActions = append(slices.Clone(long.MessageActions), generated.EmptyListAction{ID: "notice_action:72:2", Key: "SPC h m", Label: "inspect modeline"})
	stages := []struct {
		name   string
		width  int
		status protocol.StatusBar
		form   string
	}{
		{"full notice", 1400, plain, "full"},
		{"key-only notice", 800, long, "keys"},
		{"dense notice", 800, dense, "details"},
		{"narrow notice", 480, dense, "details"},
	}
	app := gtk.NewApplication("dev.mingacode.ModelineNoticeTest", gio.ApplicationNonUnique)
	completed := false
	app.ConnectActivate(func() {
		var sent [][]byte
		f := newFrontend(app, func(packet []byte) bool { sent = append(sent, packet); return true }, app.Quit)
		f.window.SetTitle("Modeline notice controlled fixture")
		// Remove the client-decoration shadow so requested widths are exact
		// content widths on X11 as well as on Wayland.
		f.window.SetDecorated(false)
		f.window.SetTitlebar(nil)
		var run func(int)
		run = func(index int) {
			if index == len(stages) {
				completed = true
				app.Quit()
				return
			}
			stage := stages[index]
			f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: stage.status}}
			modelinePresentAt(f, stage.width)
			f.publishChrome()
			modelineAfterFrame(t, app, f, stage.name, func() bool {
				bar := f.chromeView.modeline
				return f.modelineWidth == stage.width && bar != nil && bar.Mapped() && bar.Width() > 0
			}, func() {
				bar := f.chromeView.modeline
				row := bar.FirstChild().(*gtk.Box)
				var center *gtk.Box
				for child := row.FirstChild(); child != nil; child = gtk.BaseWidget(child).NextSibling() {
					if box, ok := child.(*gtk.Box); ok {
						center = box
						break
					}
				}
				texts, buttons := modelineChildren(bar)
				t.Logf("%s at %d px: %q", stage.name, f.modelineWidth, texts)
				if center == nil {
					t.Error("echo lane missing")
					app.Quit()
					return
				}
				// Check native allocations, not the fit algorithm's internal
				// widths. GtkFixed can lay out a child wider than its viewport.
				if bar.Width() != stage.width {
					t.Errorf("modeline allocated %d px in %d px viewport", bar.Width(), stage.width)
				}
				var checkAllocation func(*gtk.Box)
				checkAllocation = func(parent *gtk.Box) {
					var previousRight float32
					for child := parent.FirstChild(); child != nil; child = gtk.BaseWidget(child).NextSibling() {
						w := gtk.BaseWidget(child)
						bounds, ok := w.ComputeBounds(bar)
						if !ok || !w.Mapped() || bounds.X() < 0 || bounds.X()+bounds.Width() > float32(stage.width) || bounds.Width() <= 0 {
							t.Errorf("%T outside %d px modeline: %v", child, stage.width, bounds)
						}
						if previousRight > 0 && (bounds.X() < previousRight || parent == center && bounds.X()-previousRight != chromeGap) {
							t.Errorf("%T overlaps preceding chip or loses notice spacing: %v", child, bounds)
						}
						previousRight = bounds.X() + bounds.Width()
						if box, ok := child.(*gtk.Box); ok {
							checkAllocation(box)
						} else if _, natural, _, _ := w.Measure(gtk.OrientationHorizontal, -1); float32(natural) > bounds.Width() {
							t.Errorf("%T clipped: natural %d px, allocated %.0f px", child, natural, bounds.Width())
						}
					}
				}
				checkAllocation(row)
				echoTexts, echoButtons := modelineChildren(center)
				// The ordinary inter-chip gap remains unchanged, but the
				// echo lane adds one gap on each boundary when it can fit.
				left := gtk.BaseWidget(center.PrevSibling())
				right := gtk.BaseWidget(center.NextSibling())
				bounds, _ := center.ComputeBounds(bar)
				leading, _ := left.ComputeBounds(bar)
				trailing, _ := right.ComputeBounds(bar)
				startGap := bounds.X() - leading.X() - leading.Width()
				endGap := trailing.X() - bounds.X() - bounds.Width()
				t.Logf("center margins=%d/%d, allocated boundary gaps=%.0f/%.0f px", center.MarginStart(), center.MarginEnd(), startGap, endGap)
				margin := center.MarginStart()
				if margin != center.MarginEnd() || startGap != float32(chromeGap+margin) || endGap != float32(chromeGap+margin) {
					t.Error("echo boundaries did not allocate their measured margins")
				}
				if (stage.form != "details" || len(echoTexts) > 1) && margin != chromeGap {
					t.Error("echo boundaries did not retain wider spacing when it fits")
				}
				var accessibleNames []string
				checkButton := func(button *gtk.Button, text, name, command string) {
					if button == nil {
						t.Errorf("missing %q button", text)
						return
					}
					if button.TooltipText() != name || !gtk.TestAccessibleHasProperty(button, gtk.AccessiblePropertyLabel) {
						t.Errorf("%q lacks the authored accessible label %q", text, name)
					}
					accessibleNames = append(accessibleNames, name)
					before := len(sent)
					button.Emit("clicked")
					if len(sent) != before+1 || !bytes.Equal(sent[before], protocol.EncodeGUIExecuteCommand(command)) {
						t.Errorf("%q did not send exact command %q", text, command)
					}
				}
				if stage.form == "details" {
					checkButton(echoButtons["Actions…"], "Actions…", stage.status.Message+" · Inspect notice actions", "notice_details:"+stage.status.MessageActions[0].ID)
					if len(echoTexts) == 2 {
						checkButton(echoButtons[echoTexts[0]], echoTexts[0], stage.status.Message, "notice_details:"+stage.status.MessageActions[0].ID)
					}
					if len(echoTexts) == 0 || len(echoTexts) > 2 || echoTexts[len(echoTexts)-1] != "Actions…" || slices.Contains(echoTexts, "·") {
						t.Errorf("details fallback has partial action list: %q", echoTexts)
					}
				} else {
					if len(echoTexts) != 5 {
						t.Errorf("notice must show explanation, dot, action, dot, action: %q", echoTexts)
					} else {
						messageText := echoTexts[0]
						checkButton(echoButtons[messageText], messageText, stage.status.Message, "notice_details:"+stage.status.MessageActions[0].ID)
						if stage.form == "full" && messageText != stage.status.Message || stage.form == "keys" &&
							(!strings.HasPrefix(messageText, "No") || !strings.HasSuffix(messageText, "buffer") || !strings.Contains(messageText, "…")) {
							t.Errorf("wrong explanation for %s: %q", stage.form, messageText)
						}
						for i, action := range stage.status.MessageActions {
							at := 2*i + 1
							want := action.Key
							if stage.form == "full" {
								want += " " + action.Label
							}
							if echoTexts[at] != "·" || echoTexts[at+1] != want {
								t.Errorf("notice action %d: got %q, want %q", i, echoTexts[at:at+2], []string{"·", want})
							}
							checkButton(echoButtons[want], want, action.Label+" · "+action.Key, action.ID)
						}
					}
				}
				checkButton(buttons["NORMAL"], "NORMAL", "Normal mode · Commands · SPC", "which_key_open")
				attention := "◉ Needs you 2"
				if buttons[attention] == nil {
					attention = "◉ 2"
				}
				checkButton(buttons[attention], attention, "2 tasks need you · SPC a a", "agent_tasks")
				if more := buttons["More ›"]; more != nil {
					checkButton(more, "More ›", "Inspect modeline · SPC h m", "inspect_modeline")
				}
				modelineAccessibilityReceipt(t, stage.name, accessibleNames, func() { run(index + 1) })
			})
		}
		run(0)
	})
	if status := app.Run([]string{"modeline-notice-test"}); status != 0 {
		t.Errorf("GTK application exited with status %d", status)
	}
	if !completed {
		t.Error("native notice fixture did not complete")
	}
}
