package ui

import (
	"image"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/colorprofile"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

func recoveryUserInput(msg tea.Msg) bool {
	switch msg.(type) {
	case tea.KeyPressMsg, tea.KeyReleaseMsg, tea.PasteMsg, tea.MouseMsg,
		presentedTasksKey, presentedTasksPaste, presentedReviewChoice,
		presentedTaskReviewKey, presentedTaskReviewFieldKey, presentedTaskReviewMore:
		return true
	}
	return false
}

// Only a fresh press may begin repeat or drag/release activity in the resumed scope.
// Bubble Tea checks the originating scope before this filter or any captured handler.
type recoveryInputState struct {
	keys    map[rune]bool
	buttons map[tea.MouseButton]bool
}

func (s *recoveryInputState) admit(msg tea.Msg, trackKeys bool) bool {
	switch msg := msg.(type) {
	case tea.KeyPressMsg:
		code := msg.Key().Code
		if msg.IsRepeat {
			return s.keys[code]
		}
		if trackKeys {
			s.keys[code] = true
		}
	case tea.KeyReleaseMsg:
		delete(s.keys, msg.Key().Code)
	case tea.MouseClickMsg:
		if !isWheelButton(msg.Button) {
			s.buttons[msg.Button] = true
		}
	case tea.MouseReleaseMsg:
		// A legacy terminal may omit the button on release. Only an outstanding fresh press authorizes that release.
		if msg.Button == tea.MouseNone {
			fresh := len(s.buttons) != 0
			clear(s.buttons)
			return fresh
		}
		fresh := s.buttons[msg.Button]
		delete(s.buttons, msg.Button)
		return fresh
	case tea.MouseMotionMsg:
		return msg.Button == tea.MouseNone || s.buttons[msg.Button]
	}
	return true
}

func (m *Model) localEditorRecoveryChanged() {
	if m.frames.WaitingForEditor() {
		// Revoke synchronously, before any later packet can acknowledge a replacement.
		if m.inputScope != nil {
			m.inputScope.Revoke()
		}
		m.recoveryInput = nil
		m.presentedClick = &presentedMouseClick{}
		m.mouseDrag, m.textDrag, m.rawMouseDrag = nil, nil, false
		m.localPresentation.discard(transformIdentity, 0)
		m.completionPendingInputSeq, m.pickerPendingInputSeq = 0, 0
		m.completionAwaitingSequence, m.pickerAwaitingUnsequencedInput = false, false
		m.endFoldMotion()
		m.modelineHover = modelineHover{}
		if m.transcript != nil {
			m.transcript.discardPendingScroll()
			m.transcript.takePinTransition()
		}
		if m.peekTranscript != nil {
			m.peekTranscript.discardPendingScroll()
			m.peekTranscript.takePinTransition()
		}
		return
	}
	// A new scope exists only after the exact committed keyframe's matching resume.
	m.inputScope = &tea.InputScope{}
	m.recoveryInput = &recoveryInputState{
		keys: make(map[rune]bool), buttons: make(map[tea.MouseButton]bool),
	}
}

func (m Model) waitingEditorFrame(frame string) string {
	width, height := max(m.width, 1), max(m.height, 1)
	canvas := lipgloss.NewCanvas(width, height)
	uv.NewStyledString(frame).Draw(canvas, canvas.Bounds())
	dimActMenuBackdrop(canvas, m.palette().Text(), m.palette().Role(generated.ColorRoleTextMuted), m.editorBackground())
	pad := 0
	if width > 2 {
		pad = 1
	}
	message := ansi.Truncate(protocol.LocalEditorRecoveryMessage, width-2*pad, "")
	label := lipgloss.NewStyle().Foreground(m.palette().Text()).Background(m.palette().Base()).Bold(true).Padding(0, pad).Render(message)
	layer := lipgloss.NewLayer(label)
	x, y := max(0, (width-layer.Width())/2), height/2
	layer.Draw(canvas, image.Rect(x, y, x+layer.Width(), y+layer.Height()))
	return m.renderFrameCanvas(canvas, m.colorProfile == colorprofile.ANSI256 || m.colorProfile == colorprofile.ANSI)
}
