package main

import (
	"encoding/binary"
	"reflect"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/port"
	"github.com/getminga/minga/go/internal/protocol"
)

// gtkTestRow writes one full protocol 97 row: header, text, no spans, then the inline object list.
func gtkTestRow(id uint64, text string, objects []generated.InlineObject) []byte {
	out := []byte{protocol.WindowRowNormal}
	out = binary.BigEndian.AppendUint64(out, id)
	out = binary.BigEndian.AppendUint32(out, 0)
	out = binary.BigEndian.AppendUint32(out, uint32(id))
	out = binary.BigEndian.AppendUint32(out, 1)
	out = binary.BigEndian.AppendUint32(out, uint32(len(text)))
	out = append(out, text...)
	out = binary.BigEndian.AppendUint16(out, 0)
	out = binary.BigEndian.AppendUint16(out, uint16(len(objects)))
	for _, object := range objects {
		out = binary.BigEndian.AppendUint16(out, object.StartCol)
		out = binary.BigEndian.AppendUint16(out, object.EndCol)
		out = append(out, object.Kind)
		out = binary.BigEndian.AppendUint32(out, object.ObjectID)
		for _, label := range []string{object.Label, object.AccessibilityLabel} {
			out = binary.BigEndian.AppendUint16(out, uint16(len(label)))
			out = append(out, label...)
		}
	}
	return out
}

func gtkTestSection(id byte, body []byte) []byte {
	out := append([]byte{id}, binary.BigEndian.AppendUint32(nil, uint32(len(body)))...)
	return append(out, body...)
}

// The GTK reader decodes a row's inline objects with the shared walk and keeps the following command aligned, so the composer's image markers never break a GTK frame.
func TestGTKReaderDecodesRowInlineObjects(t *testing.T) {
	image := generated.InlineObject{StartCol: 4, EndCol: 15, Kind: 1, ObjectID: 7, Label: "[Image 7]", AccessibilityLabel: "Image 7, shot.png, PNG, 412 kilobytes"}
	unknown := generated.InlineObject{StartCol: 16, EndCol: 19, Kind: 0xEE, ObjectID: 8, Label: "abc"}
	rows := binary.BigEndian.AppendUint32(nil, 2)
	rows = append(rows, gtkTestRow(1, "see [Image 7] abc", []generated.InlineObject{image, unknown})...)
	rows = append(rows, gtkTestRow(2, "after", nil)...)
	header := []byte{0, 7, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 11}
	body := []byte{2}
	body = append(body, gtkTestSection(0x01, header)...)
	body = append(body, gtkTestSection(0x02, rows)...)
	packet := append([]byte{generated.OPGuiWindowContent}, binary.BigEndian.AppendUint32(nil, uint32(len(body)))...)
	packet = append(packet, body...)
	packet = append(packet, generated.OPSetTitle, 0, 5, 'M', 'i', 'n', 'g', 'a')

	var warnings []string
	commands := port.DecodePacket(packet, func(_ byte, text string) { warnings = append(warnings, text) })

	if len(warnings) != 0 || len(commands) != 2 {
		t.Fatalf("commands = %d, warnings = %v; want the window and the title", len(commands), warnings)
	}
	window := commands[0].Window
	if commands[0].Kind != protocol.CommandWindowContent || len(window.Rows) != 2 {
		t.Fatalf("first command = %+v, want window content with two rows", commands[0])
	}
	if got := window.Rows[0].InlineObjects; len(got) == 0 || !reflect.DeepEqual(got[0], image) {
		t.Fatalf("row inline objects = %+v, want the image first", got)
	}
	if window.Rows[1].Text != "after" || len(window.Rows[1].InlineObjects) != 0 {
		t.Fatalf("second row = %+v, want plain text after", window.Rows[1])
	}
	if commands[1].Kind != protocol.CommandSetTitle || commands[1].Title != "Minga" {
		t.Fatalf("second command = %+v, want the title", commands[1])
	}
}
