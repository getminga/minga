package frame

import "github.com/getminga/minga/go/internal/protocol"

// localEditorRecovery tracks only control identity and the committed replacement, never semantic input.
type localEditorRecovery struct {
	token                                uint64
	waiting                              bool
	previousGeneration                   uint32
	keyframeGeneration, keyframeSequence uint32
}

func (r *localEditorRecovery) apply(control protocol.LocalEditorRecovery, generation, sequence uint32) bool {
	if control.Waiting {
		if control.Token <= r.token {
			return false
		}
		*r = localEditorRecovery{token: control.Token, waiting: true, previousGeneration: generation}
		return true
	}
	if !r.waiting || control.Token != r.token || control.Generation <= r.previousGeneration ||
		control.Generation != r.keyframeGeneration || control.Sequence != r.keyframeSequence ||
		control.Generation != generation || control.Sequence != sequence {
		return false
	}
	r.waiting = false
	return true
}
