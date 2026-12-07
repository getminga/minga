package main

import (
	"strings"

	"github.com/diamondburned/gotk4/pkg/gdk/v4"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

// The desktop decides the window frame; Minga adds only the title
// (docs/design/linux.md, "The window frame").

// serverSideFrame reports whether the desktop draws the frame itself. On KDE
// Plasma, a window with no custom titlebar lets GTK ask KWin for server-side
// decoration, so KWin draws the frame in the user's decoration theme.
func serverSideFrame(currentDesktop string) bool {
	return desktopIs(currentDesktop, "KDE")
}

const tiledEdges = gdk.ToplevelStateTopTiled | gdk.ToplevelStateRightTiled |
	gdk.ToplevelStateBottomTiled | gdk.ToplevelStateLeftTiled

// headerBarShown hides the header bar while a tiling window manager owns the
// window, which then draws the border and the gaps. A tiling manager tiles all
// four edges of a window it does not call maximized. GNOME always keeps the
// header bar: Mutter can report a maximized or snapped window as tiled on
// every edge, and the header bar holds GNOME's only close button.
func headerBarShown(currentDesktop string, state gdk.ToplevelState) bool {
	if desktopIs(currentDesktop, "GNOME") || state&gdk.ToplevelStateMaximized != 0 {
		return true
	}
	return state&tiledEdges != tiledEdges
}

func desktopIs(currentDesktop, name string) bool {
	for _, desktop := range strings.Split(currentDesktop, ":") {
		if strings.EqualFold(strings.TrimSpace(desktop), name) {
			return true
		}
	}
	return false
}

func (f *frontend) installWindowFrame(currentDesktop string) {
	if serverSideFrame(currentDesktop) {
		return
	}
	header := gtk.NewHeaderBar()
	header.SetShowTitleButtons(true)
	f.window.SetTitlebar(header)
	f.window.ConnectRealize(func() {
		surface := gdk.BaseSurface(f.window.Surface())
		toplevel := &gdk.Toplevel{Surface: gdk.Surface{Object: surface.Object}}
		follow := func() { header.SetVisible(headerBarShown(currentDesktop, toplevel.State())) }
		toplevel.NotifyProperty("state", follow)
		follow()
	})
}
