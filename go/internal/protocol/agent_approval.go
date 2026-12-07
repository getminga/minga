package protocol

import "github.com/getminga/minga/go/internal/generated"

// AgentApprovalTarget is the backend-issued identity of one displayed approval.
// It is retained with the transcript message, never derived from the active chat.
type AgentApprovalTarget struct {
	SessionID  string
	RequestID  string
	ToolCallID string
}

func (target AgentApprovalTarget) Valid() bool {
	return len(target.SessionID) > 0 && len(target.SessionID) <= 65535 &&
		len(target.RequestID) > 0 && len(target.RequestID) <= 65535 &&
		len(target.ToolCallID) > 0 && len(target.ToolCallID) <= 65535
}

// AgentApprovalAction is one BEAM-authored control on an approval card: the key
// that answers it, the decision byte it sends back and its words.
type AgentApprovalAction struct {
	Key      string
	Decision generated.AgentApprovalDecision
	Label    string
}

// ValidApprovalDecision reports whether decision is one the BEAM accepts on 0x68.
func ValidApprovalDecision(decision generated.AgentApprovalDecision) bool {
	switch decision {
	case generated.AgentApprovalDecisionApprove, generated.AgentApprovalDecisionApproveSession,
		generated.AgentApprovalDecisionApproveTurn, generated.AgentApprovalDecisionReject,
		generated.AgentApprovalDecisionApproveRuleSession, generated.AgentApprovalDecisionApproveRuleProject:
		return true
	default:
		return false
	}
}
