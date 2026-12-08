package protocol

import (
	"encoding/binary"

	"github.com/getminga/minga/go/internal/generated"
)

const AgentPromptWindowID uint16 = 65534

// AgentPromptFit observes the physical text aperture of a committed source presentation.
// Generation is TextPresentation.PresentationID, not ContentEpoch.
type AgentPromptFit struct {
	WindowID   uint16
	Generation uint64
	Columns    uint16
	MaxRows    uint16
}

func EncodeGUIAgentPromptFit(fit AgentPromptFit) []byte {
	out := make([]byte, 16)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionAgentPromptFit
	binary.BigEndian.PutUint16(out[2:4], fit.WindowID)
	binary.BigEndian.PutUint64(out[4:12], fit.Generation)
	binary.BigEndian.PutUint16(out[12:14], fit.Columns)
	binary.BigEndian.PutUint16(out[14:16], fit.MaxRows)
	return out
}

// AgentPromptScroll requests authoritative wrapped-row scrolling.
// Positive DeltaRows moves down; it does not navigate or edit the prompt cursor.
type AgentPromptScroll struct {
	WindowID   uint16
	Generation uint64
	DeltaRows  int32
}

func EncodeGUIAgentPromptScroll(scroll AgentPromptScroll) []byte {
	out := make([]byte, 16)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionAgentPromptScroll
	binary.BigEndian.PutUint16(out[2:4], scroll.WindowID)
	binary.BigEndian.PutUint64(out[4:12], scroll.Generation)
	binary.BigEndian.PutUint32(out[12:16], uint32(scroll.DeltaRows))
	return out
}

// InlineObjectKindImage is the inline object kind of a composer image marker.
const InlineObjectKindImage byte = 1

// InlineObjectAction is what an inline_object_action asks the BEAM to do with an object a row drew.
type InlineObjectAction byte

const (
	InlineObjectOpen    InlineObjectAction = 0
	InlineObjectRemove  InlineObjectAction = 1
	InlineObjectActMenu InlineObjectAction = 2
	InlineObjectMove    InlineObjectAction = 3
)

// EncodeGUIInlineObjectAction encodes an open, remove or act-menu request for an object: <gui_action, 0x85, object_id:u32, action:u8>.
// A move names where the object lands, so it uses EncodeGUIInlineObjectMove instead.
func EncodeGUIInlineObjectAction(objectID uint32, action InlineObjectAction) []byte {
	out := make([]byte, 7)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionInlineObjectAction
	binary.BigEndian.PutUint32(out[2:6], objectID)
	out[6] = byte(action)
	return out
}

// EncodeGUIInlineObjectMove encodes moving an object to a text position, named as editor_text_event names one:
// <gui_action, 0x85, object_id:u32, 3, window_id:u16, presentation_id:u64, row_index:u32, row_id:u64, utf16_offset:u32>.
func EncodeGUIInlineObjectMove(objectID uint32, windowID uint16, presentationID uint64, rowIndex uint32, rowID uint64, utf16Offset uint32) []byte {
	out := make([]byte, 33)
	out[0], out[1] = generated.OPGuiAction, generated.GUIActionInlineObjectAction
	binary.BigEndian.PutUint32(out[2:6], objectID)
	out[6] = byte(InlineObjectMove)
	binary.BigEndian.PutUint16(out[7:9], windowID)
	binary.BigEndian.PutUint64(out[9:17], presentationID)
	binary.BigEndian.PutUint32(out[17:21], rowIndex)
	binary.BigEndian.PutUint64(out[21:29], rowID)
	binary.BigEndian.PutUint32(out[29:33], utf16Offset)
	return out
}
