package ui

import (
	renderframe "github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/protocol"
	"github.com/getminga/minga/go/internal/review"
)

type taskReviewState = review.State
type taskReviewTarget = review.Target

func (m Model) prepareTaskReviews(candidate *renderframe.Candidate) (review.Plan, error) {
	return review.Prepare(m.taskReviews, candidate)
}

// A frame carries a single mounted Review, so fit deduplication is by its
// presentation generation and actual fitted body dimensions.
type taskReviewFit struct {
	window     uint16
	generation uint64
	cols, rows uint16
}

func (m *Model) reportTaskReviewFit() {
	for id, review := range m.taskReviews {
		box, fitted := m.reviewFrameRect(m.frames.Windows[id])
		if !fitted {
			continue
		}
		fit := taskReviewFit{id, review.Target.Generation, uint16(min(box.Width-2, 65535)), uint16(min(box.Height-2, 65535))}
		if fit != m.taskReviewFit && m.send(protocol.EncodeTaskReviewFit(fit.window, fit.generation, fit.cols, fit.rows)) {
			m.taskReviewFit = fit
		}
		return
	}
	m.taskReviewFit = taskReviewFit{}
}
