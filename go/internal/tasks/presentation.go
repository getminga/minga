// Package tasks shares the task drawer's presentation identity rules. The
// frontend measures visibility and captures the result with its displayed
// model; only the BEAM interprets the offered actions and keys.
package tasks

import (
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	ListView  = 0
	DiffView  = 1
	LastChild = 0x01
	Selected  = 0x02
)

// FilterHint distinguishes the BEAM's filter controls from other hints,
// notably Escape in a diff, which is a back action rather than Clear filter.
func FilterHint(hint generated.TasksDrawerHint) bool {
	return hint.Key == "/" || (hint.Key == "esc" && hint.Label == "Clear filter")
}

func Expanded(row generated.TasksDrawerRow) bool {
	return row.Flags&Selected != 0 && len(row.Detail) != 0
}

func SelectedID(drawer generated.GuiTasksDrawerFields) string {
	for _, row := range drawer.Rows {
		if row.Flags&Selected != 0 {
			return row.ID
		}
	}
	return ""
}

// Presentation belongs to a single painted drawer, not the next committed
// model. A clipped request retains its offer for revealing a diff but not
// authority to decide. A Stop prompt replaces the row's approval witness.
type Presentation struct {
	KeyOffer     uint64
	OutputOffer  uint64
	KeyVisible   bool
	requestOffer uint64
	requestRow   string
}

func Present(drawer generated.GuiTasksDrawerFields, fullyVisible bool) Presentation {
	var p Presentation
	if drawer.Visible == 0 {
		return p
	}
	if drawer.Focused != 0 {
		p.KeyOffer = drawer.KeyOffer
	}
	if drawer.View != ListView && drawer.View != DiffView {
		p.OutputOffer = drawer.KeyOffer
	}
	if !fullyVisible {
		return p
	}
	if drawer.Prompt != "" || drawer.View == DiffView {
		p.KeyVisible = p.KeyOffer != 0
	} else if drawer.View == ListView {
		for _, row := range drawer.Rows {
			if row.Flags&Selected != 0 {
				p.requestOffer, p.requestRow = row.ApprovalOffer, row.ID
				p.KeyVisible = p.KeyOffer != 0 && p.KeyOffer == p.requestOffer
				break
			}
		}
	}
	return p
}

// KeyTarget denies a held key the authority of a newly displayed offer.
func KeyTarget(offer uint64, visible, repeated bool) (uint64, bool) {
	if repeated {
		return 0, false
	}
	return offer, visible
}

func (p Presentation) Key(r rune, mods byte, repeated bool) []byte {
	offer, visible := KeyTarget(p.KeyOffer, p.KeyVisible, repeated)
	return protocol.EncodeGUITasksDrawerKey(uint32(r), mods, offer, visible)
}

// RowTarget is the identity captured when creating a native widget or cell
// hit region. A click on one row cannot borrow another row's witness.
type RowTarget struct {
	ID    string
	Offer uint64
}

func (t RowTarget) Visible(p Presentation) bool {
	return t.Offer != 0 && t.Offer == p.requestOffer && t.ID == p.requestRow
}

func (t RowTarget) Action(action string, p Presentation) []byte {
	return protocol.EncodeGUITasksDrawerAction(t.ID, action, t.Offer, t.Visible(p))
}
