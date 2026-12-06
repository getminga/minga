package main

import (
	"os"
	"os/exec"
	"runtime"
	"slices"
	"testing"

	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// Controlled presentation of the native fence's resume result, not a physical X11 smooth-scroll gesture. The C regression exercises the result itself.
func TestNativeX11ScrollNotice(t *testing.T) {
	if os.Getenv("DISPLAY") == "" && os.Getenv("WAYLAND_DISPLAY") == "" {
		t.Skip("GTK display unavailable")
	}
	// GTK initialization and the main context are process-wide. The native modeline test may already have initialized GTK on a different thread.
	if os.Getenv("MINGA_TEST_X11_NOTICE_CHILD") != "1" {
		cmd := exec.Command(os.Args[0], "-test.run=^TestNativeX11ScrollNotice$", "-test.v")
		cmd.Env = append(os.Environ(), "MINGA_TEST_X11_NOTICE_CHILD=1")
		output, err := cmd.CombinedOutput()
		t.Logf("%s", output)
		if err != nil {
			t.Fatal(err)
		}
		return
	}
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	if !gtk.InitCheck() {
		t.Skip("GTK display unavailable")
	}
	app := gtk.NewApplication("dev.mingacode.RecoveryNoticeTest", gio.ApplicationNonUnique)
	app.ConnectActivate(func() {
		f := newFrontend(app, func([]byte) bool { return true }, app.Quit)
		f.window.SetTitle("X11 recovery notice controlled fixture")
		status := protocol.StatusBar{Left: []protocol.StatusSegment{{Name: "mode", Text: "NORMAL"}}, Message: "Editor restarted."}
		f.scene.chrome = map[byte]protocol.ChromePayload{generated.OPGuiStatusBar: {Status: status}}
		f.window.Present()
		glib.TimeoutAdd(150, func() {
			f.backdrop.GrabFocus()
			before := f.backdrop.Height()
			f.showX11ScrollNotice(false)
			if f.x11ScrollNotice.Visible() {
				t.Error("unaffected recovery displayed the X11 limitation")
			}
			f.showX11ScrollNotice(true)
			glib.TimeoutAdd(150, func() {
				notice := f.x11ScrollNotice
				if !notice.Mapped() || notice.Height() <= 0 || f.backdrop.Height() >= before {
					t.Error("notice did not reserve its own visible space")
				}
				if notice.AccessibleRole() != gtk.AccessibleRoleLabel || notice.CanTarget() || notice.Focusable() || !f.backdrop.HasFocus() {
					t.Error("notice is not a non-interactive accessible label, or stole editor focus")
				}
				if notice.Text() != "X11 touchpad scrolling is blocked on the affected device. Use the keyboard or a mouse wheel to scroll. Lift your fingers, then close and reopen Minga." {
					t.Errorf("incorrect recovery guidance: %q", notice.Text())
				}
				texts, _ := modelineChildren(f.chromeView.modeline)
				if !slices.Contains(texts, "Editor restarted.") {
					t.Errorf("native notice replaced the ordinary restart notice: %q", texts)
				}
				f.window.SetDefaultSize(420, 360)
				glib.TimeoutAdd(200, func() {
					width, height := notice.Layout().PixelSize()
					t.Logf("compact editor %dx%d, label %dx%d, text %dx%d, %d lines", f.width, f.height, notice.Width(), notice.Height(), width, height, notice.Layout().LineCount())
					if f.width > 450 || notice.Layout().LineCount() < 2 || width > notice.Width() || height > notice.Height() || f.backdrop.Height() <= 0 || !f.backdrop.HasFocus() {
						t.Error("compact guidance clipped, did not wrap, or displaced editor focus/content")
					}
					texts, _ := modelineChildren(f.chromeView.modeline)
					if !slices.Contains(texts, "Editor restarted.") {
						t.Errorf("compact notice replaced the ordinary restart notice: %q", texts)
					}
					f.showX11ScrollNotice(false)
					if notice.Visible() {
						t.Error("waiting/unaffected status did not hide the notice")
					}
					app.Quit()
				})
			})
		})
	})
	if result := app.Run([]string{"recovery-notice-test"}); result != 0 {
		t.Fatalf("GTK app exited %d", result)
	}
}
