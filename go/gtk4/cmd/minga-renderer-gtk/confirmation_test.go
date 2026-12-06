package main

import (
	"bytes"
	"testing"

	"github.com/getminga/minga/go/internal/protocol"
)

func TestReviewConfirmationRequiresCompleteQuestionAndCurrentChoice(t *testing.T) {
	mini := protocol.Minibuffer{Visible: true, Mode: reviewConfirmationMode, Generation: 42, Items: []protocol.MinibufferCandidate{{ID: "Yes"}, {ID: "No"}}}
	for _, tc := range []struct {
		name                   string
		generation             uint32
		id                     string
		question, choice, want bool
	}{
		{"complete confirmation", 42, "Yes", true, true, true},
		{"clipped consequences", 42, "Yes", false, true, false},
		{"clipped choice", 42, "Yes", true, false, false},
		{"replacement question", 41, "Yes", true, true, false},
		{"visible No declines clipped question", 42, "No", false, true, true},
		{"unoffered choice", 42, "Other", true, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			packet := reviewConfirmationPacket(mini, tc.generation, tc.id, tc.question, tc.choice)
			if !tc.want {
				if packet != nil {
					t.Fatalf("unwitnessed answer sent %x", packet)
				}
				return
			}
			want := protocol.EncodeGUISemanticItemActivate(4, 1, tc.generation, []byte(tc.id))
			if !bytes.Equal(packet, want) {
				t.Fatalf("answer %x, want exact displayed choice %x", packet, want)
			}
		})
	}
}
