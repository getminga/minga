package protocol

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func TestAgentPromptFitWire(t *testing.T) {
	fit := AgentPromptFit{WindowID: AgentPromptWindowID, Generation: 0x0102030405060708, Columns: 0x0123, MaxRows: 8}
	want := []byte{generated.OPGuiAction, 0x66, 0xff, 0xfe, 1, 2, 3, 4, 5, 6, 7, 8, 1, 0x23, 0, 8}
	if got := EncodeGUIAgentPromptFit(fit); !bytes.Equal(got, want) {
		t.Fatalf("fit = %x, want %x", got, want)
	}
}

func TestAgentPromptScrollSignedRowsWire(t *testing.T) {
	for _, delta := range []int32{-2147483648, -8192, -1, 0, 1, 8192, 2147483647} {
		packet := EncodeGUIAgentPromptScroll(AgentPromptScroll{WindowID: AgentPromptWindowID, Generation: 0x0102030405060708, DeltaRows: delta})
		if len(packet) != 16 || packet[0] != generated.OPGuiAction || packet[1] != 0x67 || binary.BigEndian.Uint16(packet[2:4]) != AgentPromptWindowID || binary.BigEndian.Uint64(packet[4:12]) != 0x0102030405060708 || int32(binary.BigEndian.Uint32(packet[12:16])) != delta {
			t.Fatalf("scroll %d = %x", delta, packet)
		}
	}
}

// A completion row carries its group heading and the grapheme indices of its
// name that the typed letters matched (protocol 108).
func TestDecodeAgentCompletionGroupAndMatches(t *testing.T) {
	section := []byte{1, 1, 0, 0, 2, 0, 3, 2}
	section = append(section, str16("clear")...)
	section = append(section, str16("Start a fresh session")...)
	section = append(section, str16("clear")...)
	section = append(section, str16("")...)
	section = append(section, str16("Conversation")...)
	section = append(section, 2, 0, 0, 0, 1)
	section = append(section, str16("café.ex")...)
	section = append(section, str16("lib")...)
	section = append(section, str16("lib/café.ex")...)
	section = append(section, str16("open")...)
	section = append(section, str16("")...)
	section = append(section, 0)
	section = append(section, str16("+3 more")...)

	got := decodeAgentCompletion(section)
	if len(got.Candidates) != 2 || got.Note != "+3 more" {
		t.Fatalf("completion = %+v", got)
	}
	first, second := got.Candidates[0], got.Candidates[1]
	if first.Group != "Conversation" || len(first.Matches) != 2 || first.Matches[0] != 0 || first.Matches[1] != 1 {
		t.Fatalf("first = %+v", first)
	}
	if second.Group != "" || len(second.Matches) != 0 || second.Tag != "open" {
		t.Fatalf("second = %+v", second)
	}
}
