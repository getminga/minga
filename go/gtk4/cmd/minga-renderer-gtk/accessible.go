package main

/*
#cgo pkg-config: gtk4
#include "accessible.h"

// Query the same native accessible text interface that assistive technology uses.
static GBytes *minga_accessible_editor_contents(uintptr_t widget, int *first, int *last) {
    GtkAccessibleText *text = GTK_ACCESSIBLE_TEXT((GtkWidget *) widget);
    GtkAccessibleTextInterface *iface = GTK_ACCESSIBLE_TEXT_GET_IFACE(text);
    gsize count = 0;
    GtkAccessibleTextRange *ranges = NULL;
    *first = *last = -1;
    if (iface->get_selection(text, &count, &ranges) && count > 0) {
        *first = ranges[0].start;
        *last = ranges[0].start + ranges[0].length;
    }
    g_free(ranges);
    return iface->get_contents(text, 0, G_MAXUINT);
}

// gotk4 does not bind GTK's variadic accessibility test-property reader.
static char *minga_accessible_label_mismatch(uintptr_t widget, const char *name) {
	return gtk_test_accessible_check_property(GTK_ACCESSIBLE((void *)widget), GTK_ACCESSIBLE_PROPERTY_LABEL, name);
}
*/
import "C"

import (
	"runtime"
	"unsafe"

	"github.com/diamondburned/gotk4/pkg/cairo"
	"github.com/diamondburned/gotk4/pkg/core/glib"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
	"github.com/diamondburned/gotk4/pkg/pango"
	"github.com/diamondburned/gotk4/pkg/pangocairo"
)

const pangoScale = int(C.PANGO_SCALE)

func newAccessibleEditor() *gtk.DrawingArea {
	return glib.Take(unsafe.Pointer(C.minga_accessible_editor_new())).CastType(gtk.GTypeDrawingArea).(*gtk.DrawingArea)
}

func updateAccessibleEditor(view *gtk.DrawingArea, name, text string, caret, first, last int) {
	C.minga_accessible_editor_update(C.uintptr_t(view.Object.Native()), (*C.char)(unsafe.Pointer(unsafe.StringData(name))), C.size_t(len(name)), (*C.char)(unsafe.Pointer(unsafe.StringData(text))), C.size_t(len(text)), C.uint(caret), C.int(first), C.int(last))
	runtime.KeepAlive(view)
}

func accessibleEditorContents(view *gtk.DrawingArea) (string, int, int) {
	var first, last C.int
	bytes := C.minga_accessible_editor_contents(C.uintptr_t(view.Object.Native()), &first, &last)
	defer C.g_bytes_unref(bytes)
	var size C.gsize
	data := C.g_bytes_get_data(bytes, &size)
	runtime.KeepAlive(view)
	return C.GoStringN((*C.char)(unsafe.Pointer(data)), C.int(size)), int(first), int(last)
}

// GdkEvent is not a GObject. Pass the borrowed event directly from the controller to the input method.
func filterInputMethod(im *gtk.IMMulticontext, keys *gtk.EventControllerKey) bool {
	handled := C.minga_filter_input_method(C.uintptr_t(im.Object.Native()), C.uintptr_t(keys.Object.Native()))
	runtime.KeepAlive(im)
	runtime.KeepAlive(keys)
	return handled != 0
}

func showLayout(cr *cairo.Context, layout *pango.Layout) { pangocairo.ShowLayout(cr, layout) }

// The generated binding returns only one integer per Pango range, which drops the trailing edge.
func fillLayoutRange(cr *cairo.Context, layout *pango.Layout, first, last int, x, y, height float64) {
	C.minga_fill_layout_range(C.uintptr_t(cr.Native()), C.uintptr_t(layout.Object.Native()), C.int(first), C.int(last), C.double(x), C.double(y), C.double(height))
	runtime.KeepAlive(cr)
	runtime.KeepAlive(layout)
}

func nativeAccessibleLabelMatches(widget gtk.Widgetter, name string) bool {
	expected := C.CString(name)
	defer C.free(unsafe.Pointer(expected))
	mismatch := C.minga_accessible_label_mismatch(C.uintptr_t(gtk.BaseWidget(widget).Object.Native()), expected)
	runtime.KeepAlive(widget)
	if mismatch == nil {
		return true
	}
	C.g_free(C.gpointer(mismatch))
	return false
}
