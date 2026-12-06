package ui

import (
	"strings"
	"testing"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/protocol"
)

func TestLocalEditorRecoveryRevokesScopeThroughExactResume(t *testing.T) {
	for _, size := range [][2]uint16{{120, 40}, {80, 24}} {
		out := make(chan []byte, 64)
		m := New(size[0], size[1], out)
		frame := func(generation, seq uint32) {
			m.applyCommands([]protocol.Command{
				{Kind: protocol.CommandBeginFrame, Generation: generation, FrameSeq: seq},
				testThemeCommand(),
				{Kind: protocol.CommandCommitFrame, FrameSeq: seq},
			})
		}
		control := func(token uint64, waiting bool, generation, seq uint32) {
			m.applyCommands([]protocol.Command{{Kind: protocol.CommandLocalEditorRecovery, LocalRecovery: protocol.LocalEditorRecovery{
				Token: token, Waiting: waiting, Generation: generation, Sequence: seq,
			}}})
		}
		frame(1, 1)
		old := m.View().InputScope
		control(1, true, 0, 0)
		if old == nil || !old.Revoked() || m.View().InputScope != old || !strings.Contains(ansi.Strip(m.View().Content), protocol.LocalEditorRecoveryMessage) {
			t.Fatal("waiting must revoke the visible scope and retain it through the waiting presentation")
		}
		filter := NewInputFilter()
		key := tea.KeyPressMsg{Code: 'i', Text: "i"}
		if filter.Filter(m, key) != nil || filter.Filter(m, tea.MouseWheelMsg{Button: tea.MouseWheelDown}) != nil {
			t.Fatal("waiting admitted input or local scrolling")
		}
		frame(2, 2)
		control(1, false, 2, 3)
		if m.View().InputScope != old || !m.frames.WaitingForEditor() {
			t.Fatal("commit or wrong resume admitted input")
		}
		control(1, false, 2, 2)
		fresh := m.View().InputScope
		if fresh == old || fresh == nil || fresh.Revoked() || !old.Revoked() {
			t.Fatal("resume must publish a distinct live scope")
		}
		for len(out) > 0 {
			<-out
		}
		if filter.Filter(m, tea.MouseReleaseMsg{Button: tea.MouseLeft}) != nil {
			t.Fatal("release without a fresh press was admitted")
		}
		if filter.Filter(m, tea.MouseClickMsg{Button: tea.MouseLeft}) == nil || filter.Filter(m, tea.MouseReleaseMsg{Button: tea.MouseNone}) == nil {
			t.Fatal("fresh press and legacy release must continue after recovery")
		}
		if filter.Filter(m, tea.MouseReleaseMsg{Button: tea.MouseNone}) != nil {
			t.Fatal("duplicate legacy release was admitted")
		}
		m.inputEventTypes = true
		if filter.Filter(m, tea.KeyPressMsg{Code: 'i', Text: "i", IsRepeat: true}) != nil {
			t.Fatal("held key was replayed on replacement")
		}
		if filter.Filter(m, key) == nil {
			t.Fatal("fresh key was rejected")
		}
		if filter.Filter(m, tea.KeyPressMsg{Code: 'i', Text: "i", IsRepeat: true}) == nil {
			t.Fatal("fresh key cannot repeat")
		}
		m.Update(key)
		if len(out) == 0 {
			t.Fatal("fresh key did not reach the ordered transport")
		}
	}
}
