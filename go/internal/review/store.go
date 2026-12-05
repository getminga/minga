// Package review owns the retained semantic Review document shared by Go frontends.
package review

import (
	"fmt"
	"maps"
	"slices"

	"github.com/getminga/minga/go/internal/frame"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// State attaches meanings to logical lines. Row ordering, hidden rows and
// scroll position remain properties of the ordinary window row store.
// Node maps are read-only to consumers and are changed only at Plan.Commit.
type State struct {
	Target       Target
	Selected     uint32
	Closed       map[uint32]bool
	ByLine       map[uint32]generated.TaskReviewNode
	byID         map[string]uint32
	Pinned       map[uint32]generated.TaskReviewNode
	EmptyActions int
}

type Target struct {
	Window            uint16
	Generation, Offer uint64
}

func (r State) SelectedFile() string {
	node, ok := r.ByLine[r.Selected]
	if !ok {
		return ""
	}
	if node.Kind == generated.TaskReviewNodeKindFile {
		return node.ID
	}
	return node.ParentID
}

func IsPinned(node generated.TaskReviewNode) bool {
	return node.Kind == generated.TaskReviewNodeKindHeader || node.Kind == generated.TaskReviewNodeKindActions
}

func (r State) PinnedLines() []uint32 { return slices.Sorted(maps.Keys(r.Pinned)) }

type update struct {
	window uint16
	nodes  []generated.TaskReviewNode
}

type Plan struct {
	states  map[uint16]State
	updates []update
}

// Prepare validates only changed nodes. Previous-frame maps remain read-only
// until every surface in the transaction has passed validation.
func Prepare(previous map[uint16]State, candidate *frame.Candidate) (Plan, error) {
	windows := candidate.Snapshot.Windows
	plan := Plan{states: make(map[uint16]State)}
	if !candidate.Keyframe {
		for id, review := range previous {
			if _, mounted := windows[id]; mounted {
				plan.states[id] = review
			}
		}
	}
	seen := make(map[uint16]bool)
	for _, command := range candidate.Commands {
		if command.Kind != protocol.CommandChrome || command.Chrome.Opcode != generated.OPGuiTaskReview {
			continue
		}
		wire := command.Chrome.TaskReview
		if seen[wire.WindowID] {
			return plan, fmt.Errorf("duplicate task review update")
		}
		seen[wire.WindowID] = true
		if wire.Generation == 0 {
			clear(plan.states)
			plan.updates = nil
			continue
		}
		if _, mounted := windows[wire.WindowID]; !mounted {
			return plan, fmt.Errorf("task review window not mounted")
		}
		state, exists := plan.states[wire.WindowID]
		if wire.ReplaceNodes != 0 {
			state = State{ByLine: make(map[uint32]generated.TaskReviewNode, len(wire.Nodes)), byID: make(map[string]uint32, len(wire.Nodes)), Pinned: make(map[uint32]generated.TaskReviewNode)}
		} else if !exists || state.Target.Generation != wire.Generation {
			return plan, fmt.Errorf("task review update without matching resident generation")
		}
		state.Target = Target{wire.WindowID, wire.Generation, wire.Offer}
		state.Selected = wire.SelectedLine
		state.Closed = make(map[uint32]bool, len(wire.ClosedGroups))
		for _, fold := range wire.ClosedGroups {
			state.Closed[fold.Line] = true
		}
		// Every replacement has a detached store. A patch can move nodes,
		// but not overwrite another unchanged node's logical line.
		moving := make(map[string]bool, len(wire.Nodes))
		incoming := make(map[uint32]generated.TaskReviewNode, len(wire.Nodes))
		for _, node := range wire.Nodes {
			moving[node.ID] = true
			incoming[node.Line] = node
		}
		for _, node := range wire.Nodes {
			if previous, exists := state.ByLine[node.Line]; exists && !moving[previous.ID] {
				return plan, fmt.Errorf("task review logical line collision")
			}
			if node.ParentID != "" && !moving[node.ParentID] {
				if _, exists := state.byID[node.ParentID]; !exists {
					return plan, fmt.Errorf("task review parent is not resident")
				}
			}
		}
		lookup := func(line uint32) (generated.TaskReviewNode, bool) {
			if node, exists := incoming[line]; exists {
				return node, true
			}
			node, exists := state.ByLine[line]
			return node, exists && !moving[node.ID]
		}
		if state.Selected != protocol.TaskReviewNoSelection {
			if _, exists := lookup(state.Selected); !exists {
				return plan, fmt.Errorf("task review selection is not resident")
			}
		}
		for line := range state.Closed {
			if node, exists := lookup(line); !exists || node.Flags&protocol.TaskReviewExpandable == 0 {
				return plan, fmt.Errorf("task review closed group is not resident")
			}
		}
		plan.states[wire.WindowID] = state
		if len(wire.Nodes) != 0 {
			plan.updates = append(plan.updates, update{wire.WindowID, wire.Nodes})
		}
	}
	return plan, nil
}

// Commit installs the sparse patch. Call only once, when the entire frame is
// ready to publish; previous maps must no longer be read by any input handler.
func (p Plan) Commit() map[uint16]State {
	for _, update := range p.updates {
		state := p.states[update.window]
		for _, node := range update.nodes {
			if oldLine, exists := state.byID[node.ID]; exists {
				if state.ByLine[oldLine].Kind == generated.TaskReviewNodeKindEmptyAction {
					state.EmptyActions--
				}
				delete(state.ByLine, oldLine)
				delete(state.Pinned, oldLine)
			}
		}
		for _, node := range update.nodes {
			state.ByLine[node.Line] = node
			state.byID[node.ID] = node.Line
			if IsPinned(node) {
				state.Pinned[node.Line] = node
			}
			if node.Kind == generated.TaskReviewNodeKindEmptyAction {
				state.EmptyActions++
			}
		}
		p.states[update.window] = state
	}
	if len(p.states) == 0 {
		return nil
	}
	return p.states
}
