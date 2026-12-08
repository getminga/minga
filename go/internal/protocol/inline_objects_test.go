package protocol

import (
	"reflect"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func testImageObject(id uint32, start, end uint16) generated.InlineObject {
	return generated.InlineObject{StartCol: start, EndCol: end, Kind: 1, ObjectID: id, Label: "[Image]", AccessibilityLabel: "Image, shot.png, PNG, 412 kilobytes"}
}

func TestDecodeRowCarriesItsInlineObjectsAfterItsSpans(t *testing.T) {
	spans := []generated.Span{{StartCol: 0, EndCol: 3, FG: 0x51AFEF}}
	objects := []generated.InlineObject{testImageObject(7, 4, 15), testImageObject(8, 16, 27)}
	encoded := encodeTestRowWithObjects(WindowRowNormal, 9, 0, 77, 1, "see [Image 7] [Image 8]", spans, objects)

	// Trailing bytes must not be consumed, so the next row stays aligned.
	row, next, ok := decodeRow(append(encoded, 0xEE), 0)
	if !ok || next != len(encoded) {
		t.Fatalf("decodeRow ok=%v next=%d, want true %d", ok, next, len(encoded))
	}
	if !reflect.DeepEqual(row.Spans, spans) || !reflect.DeepEqual(row.InlineObjects, objects) {
		t.Fatalf("row = %+v, want spans %+v and objects %+v", row, spans, objects)
	}

	entry, _, ok := decodeDeltaRowEntry(append([]byte{1}, encoded...), 0)
	if !ok || !reflect.DeepEqual(entry.InlineObjects, objects) {
		t.Fatalf("delta entry = %+v ok=%v, want objects %+v", entry, ok, objects)
	}

	command, err := DecodeCommand(residentContentPacket(encoded))
	if err != nil || len(command.Window.Rows) != 1 || !reflect.DeepEqual(command.Window.Rows[0].InlineObjects, objects) {
		t.Fatalf("window content rows = %+v err=%v, want objects %+v", command.Window.Rows, err, objects)
	}
}

func TestDecodeRowKeepsAnUnknownInlineObjectKindAligned(t *testing.T) {
	unknown := generated.InlineObject{StartCol: 0, EndCol: 3, Kind: 0xEE, ObjectID: 1, Label: "abc", AccessibilityLabel: "mystery"}
	encoded := encodeTestRowWithObjects(WindowRowNormal, 9, 0, 77, 1, "abc", nil, []generated.InlineObject{unknown})
	second := encodeTestRow(WindowRowNormal, 10, 1, 78, 1, "after", nil)

	row, next, ok := decodeRow(append(encoded, second...), 0)
	if !ok || next != len(encoded) || row.Text != "abc" {
		t.Fatalf("decodeRow = %+v ok=%v next=%d", row, ok, next)
	}
	after, _, ok := decodeRow(append(encoded, second...), next)
	if !ok || after.Text != "after" {
		t.Fatalf("following row = %+v ok=%v, want text after", after, ok)
	}
}

func TestDecodeRowRejectsATruncatedInlineObject(t *testing.T) {
	encoded := encodeTestRowWithObjects(WindowRowNormal, 9, 0, 77, 1, "pic", nil, []generated.InlineObject{testImageObject(2, 0, 3)})
	for cut := len(encoded) - 1; cut > len(encoded)-30; cut-- {
		if _, _, ok := decodeRow(encoded[:cut], 0); ok {
			t.Fatalf("decodeRow accepted a row cut to %d of %d bytes", cut, len(encoded))
		}
	}
}
