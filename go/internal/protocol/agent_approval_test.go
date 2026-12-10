package protocol

import (
	"bytes"
	"strings"
	"testing"

	"github.com/getminga/minga/go/internal/generated"
)

func TestEncodeGUIAgentToolApprovalExactTargetAndDecision(t *testing.T) {
	target := AgentApprovalTarget{SessionID: "s_1", RequestID: "r_2", ToolCallID: "tc_3"}
	for _, decision := range []generated.AgentApprovalDecision{
		generated.AgentApprovalDecisionApprove,
		generated.AgentApprovalDecisionApproveSession,
		generated.AgentApprovalDecisionApproveTurn,
		generated.AgentApprovalDecisionReject,
		generated.AgentApprovalDecisionApproveRuleSession,
		generated.AgentApprovalDecisionApproveRuleProject,
	} {
		want := []byte{generated.OPGuiAction, 0x68, 0, 3, 's', '_', '1', 0, 3, 'r', '_', '2', 0, 4, 't', 'c', '_', '3', byte(decision)}
		if got := EncodeGUIAgentToolApproval(target, decision); !bytes.Equal(got, want) {
			t.Fatalf("decision %d packet = %x, want %x", decision, got, want)
		}
	}
	for _, decision := range []generated.AgentApprovalDecision{generated.AgentApprovalDecisionUnknown, 7, 255} {
		if got := EncodeGUIAgentToolApproval(target, decision); got != nil {
			t.Fatalf("unknown decision %d emitted %x", decision, got)
		}
	}
}

func TestEncodeGUIAgentToolApprovalNeverTruncatesOrOmitsIdentity(t *testing.T) {
	valid := AgentApprovalTarget{SessionID: "s", RequestID: "r", ToolCallID: "t"}
	for field := range 3 {
		for _, value := range []string{"", strings.Repeat("x", 65536)} {
			target := valid
			switch field {
			case 0:
				target.SessionID = value
			case 1:
				target.RequestID = value
			case 2:
				target.ToolCallID = value
			}
			if got := EncodeGUIAgentToolApproval(target, generated.AgentApprovalDecisionApprove); got != nil {
				t.Fatalf("invalid identity field %d length %d emitted a packet", field, len(value))
			}
		}
	}
}

func TestDecodeApprovalRequiresVersion32IdentityBeforePreview(t *testing.T) {
	prefix := []byte{0x09, 0}
	for _, value := range []string{"shell", "run command", "tool:old"} {
		prefix = append(prefix, string16(value)...)
	}
	body := append([]byte(nil), prefix...)
	body = append(body, string16("session:old")...)
	body = append(body, string16("request:old")...)
	body = append(body, 2, 0, 1)
	body = append(body, string16("echo safe")...)
	body = append(body, 0, 0, 0, 0, 0, 0, 0, 0, 0)
	message, ok := decodeAgentMessageBody(99, body)
	if !ok || message.ID != 99 || message.ApprovalTarget != (AgentApprovalTarget{SessionID: "session:old", RequestID: "request:old", ToolCallID: "tool:old"}) || message.PreviewKind != 2 || len(message.PreviewLines) != 1 || message.PreviewLines[0] != "echo safe" || message.Result != "" {
		t.Fatalf("approval identity/preview = %+v, ok=%t", message, ok)
	}
	for end := range len(body) {
		if _, ok := decodeAgentMessageBody(99, body[:end]); ok {
			t.Fatalf("approval accepted truncated body at %d/%d", end, len(body))
		}
	}
	legacy := append(prefix, 2, 0, 0)
	if _, ok := decodeAgentMessageBody(99, legacy); ok {
		t.Fatal("accepted version31 ID-less approval body")
	}
}

func TestDecodeApprovalCarriesTheBEAMAuthoredOffer(t *testing.T) {
	body := []byte{0x09, 0}
	for _, value := range []string{"shell", "Run `gh pr view 3`?", "tc", "s", "r"} {
		body = append(body, string16(value)...)
	}
	body = append(body, 2, 0, 1)
	body = append(body, string16("$ gh pr view 3")...)
	body = append(body, 0, 2)
	body = append(body, string16("Network access")...)
	body = append(body, string16("Why: read the PR")...)
	body = append(body, string16("`gh pr` with network")...)
	actions := []AgentApprovalAction{
		{Key: "y", Decision: generated.AgentApprovalDecisionApprove, Label: "Approve once"},
		{Key: "l", Decision: generated.AgentApprovalDecisionApproveRuleSession, Label: "Trust `gh pr` with network for this session"},
		{Key: "a", Decision: generated.AgentApprovalDecisionApproveRuleProject, Label: "Always for this project"},
		{Key: "n", Decision: generated.AgentApprovalDecisionReject, Label: "Deny"},
	}
	body = append(body, byte(len(actions)))
	for _, action := range actions {
		body = append(body, byte(len(action.Key)))
		body = append(body, action.Key...)
		body = append(body, byte(action.Decision))
		body = append(body, string16(action.Label)...)
	}
	body = append(body, string16("esc esc")...)
	body = append(body, string16("answer with keys")...)

	message, ok := decodeAgentMessageBody(1, body)
	if !ok {
		t.Fatalf("offer not decoded: %+v", message)
	}
	if message.ApprovalKeyHint != (generated.ComposerHint{Keys: "esc esc", Action: "answer with keys"}) {
		t.Fatalf("key hint = %+v", message.ApprovalKeyHint)
	}
	if strings.Join(message.ApprovalAccessLines, "|") != "Network access|Why: read the PR" || message.ApprovalRuleText != "`gh pr` with network" {
		t.Fatalf("access/rule = %q %q", message.ApprovalAccessLines, message.ApprovalRuleText)
	}
	if len(message.ApprovalActions) != len(actions) {
		t.Fatalf("actions = %+v", message.ApprovalActions)
	}
	for i, action := range actions {
		if message.ApprovalActions[i] != action {
			t.Fatalf("action %d = %+v, want %+v", i, message.ApprovalActions[i], action)
		}
	}
	for end := range len(body) {
		if _, ok := decodeAgentMessageBody(1, body[:end]); ok {
			t.Fatalf("accepted truncated offer at %d/%d", end, len(body))
		}
	}

	unknown := append([]byte(nil), body...)
	unknown[len(unknown)-len(string16("answer with keys"))-len(string16("esc esc"))-len(string16("Deny"))-1] = 7
	if _, ok := decodeAgentMessageBody(1, unknown); ok {
		t.Fatal("accepted an action with an unknown decision byte")
	}
}
