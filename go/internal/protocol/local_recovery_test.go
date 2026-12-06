package protocol

import (
	"encoding/binary"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func TestLocalEditorRecoveryControl(t *testing.T) {
	var packet [18]byte
	packet[0], packet[1] = generated.OPLocalEditorRecovery, 2
	binary.BigEndian.PutUint64(packet[2:10], 7)
	binary.BigEndian.PutUint32(packet[10:14], 5)
	binary.BigEndian.PutUint32(packet[14:18], 9)
	command, err := DecodeCommand(packet[:])
	if err != nil || command.LocalRecovery != (LocalEditorRecovery{Token: 7, Generation: 5, Sequence: 9}) || command.Size != len(packet) {
		t.Fatalf("exact replacement control = %+v, %v", command, err)
	}
	for _, phase := range []byte{0, 1, 3} {
		packet[1] = phase
		if _, err := DecodeCommand(packet[:]); err == nil {
			t.Fatalf("accepted malformed phase %d", phase)
		}
	}
}

func TestRecoveryReportAllowsObservationNotActivation(t *testing.T) {
	if !RecoveryReport(EncodeFrameApplied(3, 7)) || !RecoveryReport(EncodeOutputViewport(1, 1, OutputObserveViewport, 1, 1)) {
		t.Fatal("frame/viewport reports must continue while input is paused")
	}
	if RecoveryReport(EncodeOutputViewport(1, 1, OutputScrolledAway, 1, 1)) || RecoveryReport(EncodeGUIExecuteCommand("save")) || RecoveryReport(EncodeKeyPress('x', 0, 1)) {
		t.Fatal("user actions must not pass the recovery gate")
	}
}
