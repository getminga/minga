// Package gtktest exposes GTK's native accessibility assertions to renderer tests.
package gtktest

/*
#cgo pkg-config: gtk4
#include <gtk/gtk.h>
#include <stdint.h>
#include <stdlib.h>

static char *check_accessible_label(uintptr_t widget, const char *label) {
	return gtk_test_accessible_check_property(GTK_ACCESSIBLE((void *)widget), GTK_ACCESSIBLE_PROPERTY_LABEL, label);
}
*/
import "C"

import (
	"runtime"
	"testing"
	"unsafe"

	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

// AssertAccessibleLabel checks the actual accessible label, not the widget's visible text.
func AssertAccessibleLabel(t testing.TB, widget gtk.Widgetter, want string) {
	t.Helper()
	label := C.CString(want)
	defer C.free(unsafe.Pointer(label))
	mismatch := C.check_accessible_label(C.uintptr_t(gtk.BaseWidget(widget).Object.Native()), label)
	runtime.KeepAlive(widget)
	if mismatch != nil {
		defer C.g_free(C.gpointer(mismatch))
		t.Errorf("accessible label = %s, want %q", C.GoString(mismatch), want)
	}
}
