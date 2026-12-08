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

// framelessDesktop leaves decorations to tiling compositors, including when a window floats or is maximized. Their tiled-edge reports are not a reliable way to decide whether Minga should install its own frame.
func framelessDesktop(currentDesktop string) bool {
	for _, desktop := range []string{"Hyprland", "sway", "i3", "river", "niri"} {
		if desktopIs(currentDesktop, desktop) {
			return true
		}
	}
	return false
}

// headerBarShown preserves GNOME's window controls and hides the fallback header when another desktop reports tiling, even on only some edges.
func headerBarShown(currentDesktop string, state gdk.ToplevelState) bool {
	if framelessDesktop(currentDesktop) {
		return false
	}
	if desktopIs(currentDesktop, "GNOME") || state&gdk.ToplevelStateMaximized != 0 {
		return true
	}
	return state&(gdk.ToplevelStateTiled|tiledEdges) == 0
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
	if framelessDesktop(currentDesktop) {
		f.window.SetDecorated(false)
		return
	}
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
