package main

import (
	"testing"

	"github.com/diamondburned/gotk4/pkg/gio/v2"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

func TestTilingDesktopDoesNotInstallClientDecorations(t *testing.T) {
	if !nativeGTKTest(t) {
		return
	}
	app := gtk.NewApplication("dev.mingacode.WindowFrameTest", gio.ApplicationNonUnique)
	app.ConnectActivate(func() {
		defer app.Quit()
		for _, desktop := range []string{"Hyprland", "X-Generic:hyprland", "sway", "i3", "river", "niri", "GNOME", "KDE"} {
			window := gtk.NewApplicationWindow(app)
			f := &frontend{window: window}
			f.installWindowFrame(desktop)
			if got, want := window.Decorated(), !framelessDesktop(desktop); got != want {
				t.Errorf("%s: decorated = %v, want %v", desktop, got, want)
			}
			if got, want := window.Titlebar() != nil, desktop == "GNOME"; got != want {
				t.Errorf("%s: client titlebar installed = %v, want %v", desktop, got, want)
			}
			window.Destroy()
		}
	})
	app.Run([]string{"window-frame-test"})
}
