package protocol

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func TestQuestionCardRejectsTruncatedAndDuplicateOffers(t *testing.T) {
	section := binary.BigEndian.AppendUint64(nil, 90000000001)
	section = append(section, 1, 0, 1)
	section = appendString16(section, "When")
	section = append(section, 0)
	section = appendString16(section, "When?")
	section = append(section, 0, 1)
	section = appendString16(section, "Now")
	section = appendString16(section, "Full description")
	section = append(section, 1, 0, 0)
	section = appendString16(section, "")
	section = append(section, 0, 0, 0)
	section = appendString16(section, "Send")
	section = appendString16(section, "")
	if card := decodeQuestionCard(section); card == nil || card.Options[0].Description != "Full description" {
		t.Fatalf("question lost: %#v", card)
	}
	for n := range len(section) {
		if decodeQuestionCard(section[:n]) != nil {
			t.Fatalf("prefix of length %d was admitted", n)
		}
	}
	command := []byte{generated.OPGuiAgentChat, 2}
	for range 2 {
		command = append(command, 0x0B)
		command = binary.BigEndian.AppendUint16(command, uint16(len(section)))
		command = append(command, section...)
	}
	if chat, _, _ := decodeAgentChat(command); chat.Question != nil {
		t.Fatal("duplicate offers were admitted")
	}
}

func TestQuestionActionNamesExactOfferAndStep(t *testing.T) {
	const offer = uint64(0x100000002)
	want := []byte{generated.OPGuiAction, generated.GUIActionAgentQuestionAction, 0, 0, 0, 1, 0, 0, 0, 2, 3, 0, 2}
	if got := EncodeGUIAgentQuestionAction(offer, 3, 0, 2); !bytes.Equal(got, want) {
		t.Fatalf("got %x want %x", got, want)
	}
	for _, fields := range [][3]int{{-1, 0, 0}, {5, 0, 0}, {0, 9, 0}, {0, 0, 9}} {
		if got := EncodeGUIAgentQuestionAction(offer, fields[0], fields[1], fields[2]); got != nil {
			t.Fatalf("invalid target encoded: %x", got)
		}
	}
}
