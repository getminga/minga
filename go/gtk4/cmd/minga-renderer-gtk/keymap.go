package main

/*
#cgo pkg-config: gtk4
#include <gtk/gtk.h>
#include <stdint.h>

static gboolean minga_map_keycode(uintptr_t display, guint keycode, GdkKeymapKey **keys, guint **keyvals, int *count) {
	return gdk_display_map_keycode((GdkDisplay *)display, keycode, keys, keyvals, count);
}
*/
import "C"

import (
	"runtime"
	"unsafe"

	"github.com/diamondburned/gotk4/pkg/gdk/v4"
)

// mapKeycode lists every keyval a hardware key produces, by layout and level.
// gotk4's Display.MapKeycode sets a free finalizer on each element of the one
// array GDK returns, which aborts with "free(): invalid pointer", so call GDK
// directly and free the arrays once.
func mapKeycode(display *gdk.Display, hardwareCode uint) []keymapEntry {
	var keys *C.GdkKeymapKey
	var keyvals *C.guint
	var count C.int
	ok := C.minga_map_keycode(C.uintptr_t(display.Object.Native()), C.guint(hardwareCode), &keys, &keyvals, &count)
	runtime.KeepAlive(display)
	defer C.g_free(C.gpointer(unsafe.Pointer(keys)))
	defer C.g_free(C.gpointer(unsafe.Pointer(keyvals)))
	if ok == 0 || keys == nil || keyvals == nil || count <= 0 {
		return nil
	}
	entries := make([]keymapEntry, 0, int(count))
	for n, key := range unsafe.Slice(keys, int(count)) {
		keyval := unsafe.Slice(keyvals, int(count))[n]
		entries = append(entries, keymapEntry{group: int(key.group), level: int(key.level), keyval: uint(keyval)})
	}
	return entries
}
