package protocol

import "github.com/getminga/minga/go/internal/generated"

const LocalEditorRecoveryMessage = "Reconnecting to the editor · input paused"

// LocalEditorRecovery is an out-of-band connection lifecycle control, not a semantic frame.
type LocalEditorRecovery struct {
	Token                uint64
	Generation, Sequence uint32
	Waiting              bool
}

// RecoveryReport distinguishes transport/geometry reports from user input while the editor is interrupted.
func RecoveryReport(packet []byte) bool {
	if len(packet) == 0 {
		return false
	}
	switch packet[0] {
	case generated.OPReady, generated.OPResize, generated.OPCapabilitiesUpdated,
		generated.OPFrontendForeground, generated.OPTerminalReport, generated.OPFrameApplied,
		generated.OPFrameRejected, generated.OPWindowRefMiss, generated.OPRequestKeyframe,
		generated.OPTextPresentationState, generated.OPInputBarrier, generated.OPLogMessage,
		generated.OPNativePresentationObservation, generated.OPOperationNativeResult:
		return true
	case generated.OPGuiAction:
		if len(packet) < 2 {
			return false
		}
		switch packet[1] {
		case generated.GUIActionPickerFit, generated.GUIActionAgentPromptFit,
			generated.GUIActionSystemWillSleep, generated.GUIActionSystemDidWake,
			generated.GUIActionSystemWillUnmount, generated.GUIActionPowerThermalState,
			generated.GUIActionConfigQuery:
			return true
		case generated.GUIActionTaskReviewAction:
			return len(packet) == 25 && packet[20] == 4 // fit, not a decision or field activation
		case generated.GUIActionOutputDrawerAction:
			return len(packet) == 23 && packet[14] == byte(OutputObserveViewport)
		}
	}
	return false
}
