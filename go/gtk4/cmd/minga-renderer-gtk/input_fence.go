package main

/*
#cgo pkg-config: gtk4
#include "input_fence.h"
*/
import "C"

import (
	"runtime"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

// GTK owns this capture controller. Its native callback reads the borrowed GdkEvent directly, before any descendant can act on it.
type localInputFence uintptr

func installLocalInputFence(window *gtk.ApplicationWindow) localInputFence {
	fence := localInputFence(C.minga_input_fence_install(C.uintptr_t(window.Object.Native())))
	runtime.KeepAlive(window)
	return fence
}

// setWaiting reports whether resuming leaves an X11 smooth-scroll device retired.
func (f localInputFence) setWaiting(waiting bool) bool {
	var value C.int
	if waiting {
		value = 1
	}
	return C.minga_input_fence_set_waiting(C.uintptr_t(f), value) != 0
}
