package ui

import "testing"

func TestZoneScanStripsMarkersAndMeasuresCells(t *testing.T) {
	zones := newZoneManager()
	styled := "\x1b[31m界a\x1b[0m"
	unknown := "\x1b[999z"
	value := "top\n" + styled + zones.Mark("first", "bc") + "d\n" + unknown + "x" + zones.Mark("second", "y\nzz") + "!"

	got := zones.Scan(value)

	if want := "top\n" + styled + "bcd\nxy\nzz!"; got != want {
		t.Fatalf("Scan kept a marker or dropped text\ngot:  %q\nwant: %q", got, want)
	}
	assertZone(t, zones.Get("first"), zoneInfo{StartX: 3, StartY: 1, EndX: 4, EndY: 1})
	assertZone(t, zones.Get("second"), zoneInfo{StartX: 1, StartY: 2, EndX: 1, EndY: 3})

	if got := zones.ScanInto("ab"+zones.Mark("layer", "c"), 10, 20); got != "abc" {
		t.Fatalf("ScanInto kept a marker: %q", got)
	}
	assertZone(t, zones.Get("layer"), zoneInfo{StartX: 12, StartY: 20, EndX: 12, EndY: 20})
	if zones.Get("first") == nil {
		t.Fatal("ScanInto dropped a zone the frame scan found")
	}
}

func TestZoneScanWithoutMarkersReturnsTheFrameAndClearsZones(t *testing.T) {
	zones := newZoneManager()
	zones.Scan(zones.Mark("old", "x"))
	plain := "\x1b[1mplain\x1b[0m\nrows"
	if got := zones.Scan(plain); got != plain {
		t.Fatalf("Scan changed a frame without markers: %q", got)
	}
	if zones.Get("old") != nil {
		t.Fatal("a frame without the zone still reports it")
	}
}

func assertZone(t *testing.T, got *zoneInfo, want zoneInfo) {
	t.Helper()
	if got == nil {
		t.Fatalf("zone missing, want %+v", want)
	}
	if got.StartX != want.StartX || got.StartY != want.StartY || got.EndX != want.EndX || got.EndY != want.EndY {
		t.Fatalf("zone %q at (%d,%d)-(%d,%d), want (%d,%d)-(%d,%d)", got.id, got.StartX, got.StartY, got.EndX, got.EndY, want.StartX, want.StartY, want.EndX, want.EndY)
	}
}
