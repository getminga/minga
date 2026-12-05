// Package transcript defines the resident conversation wire update contract.
// Frontends retain their own presentation and indexes; neither owns the
// conversation data or chooses which entries remain resident.
package transcript

import "github.com/getminga/minga/go/internal/protocol"

type Rejection string

const (
	Admitted      Rejection = ""
	BeforeSeed    Rejection = "append before seed"
	EpochMismatch Rejection = "epoch mismatch"
	ShortStore    Rejection = "desynced (short store)"
	Undecodable   Rejection = "undecodable frame"
)

// Validate admits a full snapshot or an append against the exact retained base.
// Counts are widened before addition so a malformed pair cannot wrap.
func Validate(update protocol.AgentTranscript, seeded bool, epoch uint32, retained uint64) Rejection {
	if !update.Present || update.Mode > 1 {
		return Undecodable
	}
	if update.FullReplace() {
		return Admitted
	}
	if !seeded {
		return BeforeSeed
	}
	if update.Epoch != epoch {
		return EpochMismatch
	}
	if uint64(update.TrimFront)+uint64(update.BaseCount) > retained {
		return ShortStore
	}
	return Admitted
}

// AppendTarget selects the first surviving occurrence of a nonzero ID. Zero
// IDs are anonymous occurrences, even when the same message appeared earlier.
// Callers supply their existing occurrence index; the wire rule never scans or
// copies retained messages. Lookup is called only for nonzero IDs.
func AppendTarget[Ordinal any](id uint32, lookup func(uint32) (Ordinal, bool)) (Ordinal, bool) {
	if id != 0 {
		return lookup(id)
	}
	var zero Ordinal
	return zero, false
}
