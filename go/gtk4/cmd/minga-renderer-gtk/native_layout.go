package main

import (
	"github.com/diamondburned/gotk4/pkg/graphene"
	"github.com/diamondburned/gotk4/pkg/gtk/v4"
)

// Editor geometry is measured by the trailing drawing area's resize signal.
// Only window-overlay placement crosses that coordinate space. GTK owns the
// transform, including the native divider and any actual sidebar allocation.
func (f *frontend) editorToWindow(x, y int) (int, int) {
	point := graphene.NewPointAlloc().Init(float32(x), float32(y))
	if translated, ok := f.backdrop.ComputePoint(f.root, point); ok {
		return int(translated.X()), int(translated.Y())
	}
	return x, y
}

func (f *frontend) modalSize() (int, int) {
	return max(1, f.root.Width()), max(1, f.root.Height())
}

func (f *frontend) putModal(root gtk.Widgetter) {
	f.modalLayer.Put(root, 0, 0)
	f.modalLayer.SetVisible(true)
}

func (f *frontend) removeModal(root gtk.Widgetter) {
	f.modalLayer.Remove(root)
	if f.modalLayer.FirstChild() == nil {
		f.modalLayer.SetVisible(false)
	}
}
