package ui

import (
	"sync"
	"sync/atomic"
	"time"

	tea "charm.land/bubbletea/v2"
	"github.com/charmbracelet/x/term"
)

const inputFilterInterval = 16 * time.Millisecond // ~60fps

type InputFilter struct {
	now         func() time.Time
	lastMotion  time.Time
	outputEpoch atomic.Uint64
}

func NewInputFilter() *InputFilter {
	return &InputFilter{now: time.Now}
}

func (f *InputFilter) Filter(model tea.Model, msg tea.Msg) tea.Msg {
	if m, ok := model.(Model); ok && m.frames.WaitingForEditor() && recoveryUserInput(msg) {
		return nil
	}
	msg = normalizeTerminalInput(resolveKeyBoundary(msg))
	if m, ok := model.(Model); ok && m.recoveryInput != nil && !m.recoveryInput.admit(msg, m.inputEventTypes) {
		return nil
	}
	switch msg := msg.(type) {
	case tea.KeyPressMsg:
		if m, ok := model.(Model); ok && msg.String() == "enter" {
			mini, _ := m.minibuffer()
			component, _ := m.focusedComponent()
			if newTaskPrompt(mini) && component != "prompt" {
				return msg
			}
			if exactPromptReturn(mini) {
				epoch := f.outputEpoch.Load()
				if msg.IsRepeat || epoch&1 != 0 || m.presentedClick == nil {
					return nil
				}
				m.presentedClick.epoch = &f.outputEpoch
				m.presentedClick.observedEpoch = epoch
				return promptReviewReturn()
			}
		}
	case tea.MouseClickMsg:
		if msg.Button == tea.MouseLeft || msg.Button == tea.MouseRight {
			if m, ok := model.(Model); ok && m.presentedClick != nil {
				epoch := f.outputEpoch.Load()
				// A press that overlaps a write can belong to either frame.
				if epoch&1 != 0 {
					return nil
				}
				m.presentedClick.epoch = &f.outputEpoch
				m.presentedClick.observedEpoch = epoch
			}
		}
	case tea.MouseMotionMsg:
		if !f.allow(&f.lastMotion) {
			return nil
		}
		if msg.Button == tea.MouseNone {
			if m, ok := model.(Model); ok && m.presentedClick != nil {
				m.presentedClick.epoch = &f.outputEpoch
				m.presentedClick.observedEpoch = f.outputEpoch.Load()
			}
		}
	}
	return msg
}

type trackedTerminalOutput struct {
	term.File
	mu    sync.Mutex
	epoch *atomic.Uint64
}

// TrackOutput lets pointer input detect a terminal write that overlaps target selection.
func (f *InputFilter) TrackOutput(writer term.File) term.File {
	return &trackedTerminalOutput{File: writer, epoch: &f.outputEpoch}
}

func (w *trackedTerminalOutput) Write(p []byte) (int, error) {
	w.mu.Lock()
	w.epoch.Add(1)
	n, err := w.File.Write(p)
	w.epoch.Add(1)
	w.mu.Unlock()
	return n, err
}

func (f *InputFilter) allow(last *time.Time) bool {
	at := f.now()
	if !last.IsZero() && at.Sub(*last) < inputFilterInterval {
		return false
	}
	*last = at
	return true
}
