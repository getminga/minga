package ui

import (
	"time"

	tea "charm.land/bubbletea/v2"

	"github.com/getminga/minga/go/internal/port"
)

// presentedFrame is the view one build produced: the painted frame together with the mouse handler and input binding
// that resolve against it. View hands it to Bubble Tea unchanged, so what is painted and what answers a click are
// always from the same build.
type presentedFrame struct {
	view  tea.View
	built bool
}

// frameBuild paces building. Every message is still applied in order; only building the frame waits.
//
// With a zero interval every message builds and View renders the result itself, which is what most tests rely on. The renderer sets one frame interval
// (WithFrameInterval): the first message after a quiet interval builds at once, and later messages in the same
// interval mark the frame stale and leave it to one pending tick at the end of the interval.
type frameBuild struct {
	interval time.Duration
	// clock is separate from Model.now so that tests can pace builds without moving the feedback clock.
	clock       func() time.Time
	last        time.Time
	stale       bool
	tickPending bool
	// wheelAhead says a wheel tick moved a local scroll offset since the last build. A press then cannot be resolved
	// against the model, because the rows under the pointer are the ones the earlier frame painted. Wheel ticks that
	// only go to the BEAM, such as the picker's, leave it unset.
	wheelAhead bool
	// count is the number of frames built, for the burst tests.
	count uint64
	// inputSeqs are latency stamps whose commit has applied; they resolve when the frame showing them is built.
	inputSeqs []uint32
}

// frameBuildTickMsg builds a frame that was left stale during a burst.
type frameBuildTickMsg struct{}

// WithFrameInterval makes the model build at most one frame per interval. The renderer sets it to the terminal's
// frame rate; a zero interval builds after every message.
func (m Model) WithFrameInterval(interval time.Duration) Model {
	m.build.interval = interval
	return m
}

func (b frameBuild) now() time.Time {
	if b.clock != nil {
		return b.clock()
	}
	return time.Now()
}

// awaitInput holds a committed latency stamp until the frame that shows its result is built.
func (b *frameBuild) awaitInput(seq uint32) {
	if seq != 0 {
		b.inputSeqs = append(b.inputSeqs, seq)
	}
}

// deferrableFrameBuild reports whether a message may leave the frame stale. A message on this list only applies
// state; it reads nothing the build settles. Every other message, such as a key or a click, builds pending work first,
// because it may act on state the build settles (the expanded task review, the hit tables). The burst tests in
// frame_build_test.go cover this list.
func deferrableFrameBuild(msg tea.Msg) bool {
	switch msg := msg.(type) {
	case tea.MouseWheelMsg:
		return true
	case tea.MouseMotionMsg:
		return msg.Mouse().Button == tea.MouseNone
	case port.PacketMsg, frameBuildTickMsg, feedbackTickMsg, motionTickMsg, agentAnimationTickMsg:
		return true
	}
	return false
}

// settleFrame builds the frame after msg has applied, or leaves it stale with one tick pending.
func (m *Model) settleFrame(msg tea.Msg) tea.Cmd {
	if _, tick := msg.(frameBuildTickMsg); tick {
		m.build.tickPending = false
		if m.build.stale {
			m.present()
		}
		return nil
	}
	if m.build.interval <= 0 || !deferrableFrameBuild(msg) {
		m.present()
		return nil
	}
	wait := m.build.last.Add(m.build.interval).Sub(m.build.now())
	if wait <= 0 {
		m.present()
		return nil
	}
	m.build.stale = true
	if m.build.tickPending {
		return nil
	}
	m.build.tickPending = true
	return tea.Tick(wait, func(time.Time) tea.Msg { return frameBuildTickMsg{} })
}

// present builds the frame: it composes the body, settles what composing decides (the transcript pin, the hit
// tables, the expanded task review), and stores the view View returns.
func (m *Model) present() {
	m.viewport.SetWidth(max(m.width, 1))
	m.viewport.SetHeight(m.layout.body.Height)
	body := m.composeBody()
	if _, fitted := m.viewportFittedBody(); fitted {
		// The view paints the fitted rows and never the viewport, so skip measuring every line of the body again.
		body = ""
	}
	m.viewport.SetContent(body)
	// The transcript render resolves any queued local scroll and records a pin edge (#2654). Report it to the BEAM so
	// its authoritative follow-bottom state tracks the frontend; rendering already happened without waiting for it.
	m.reportTranscriptPinTransition()
	for _, seq := range m.build.inputSeqs {
		m.latency.Resolve(seq)
	}
	m.build.inputSeqs = nil
	m.build.stale = false
	m.build.wheelAhead = false
	m.build.count++
	if m.build.interval <= 0 {
		return // View renders this state itself.
	}
	m.build.last = m.build.now()
	// The view's mouse handler keeps a copy of the model it was built from. Leave the previous view out of that copy,
	// or every frame would keep the one before it alive.
	source := *m
	source.presented = presentedFrame{}
	m.presented = presentedFrame{view: source.render(), built: true}
}
