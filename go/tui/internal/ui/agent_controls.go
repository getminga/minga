package ui

import (
	"encoding/hex"
	"fmt"
	"hash/maphash"
	"image/color"
	"net/url"
	"strconv"
	"strings"

	tea "charm.land/bubbletea/v2"
	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

const (
	zoneIDAgentModel              = "agent:pick-model"
	zoneIDAgentQueue              = "agent:queue"
	zonePrefixAgentApproval       = "agent:approval:"
	zonePrefixAgentRetainedOutput = "agent:retained-output:"
	zonePrefixAgentFolderRecovery = "agent:folder-recovery:"
	zonePrefixAgentSourceLink     = "agent:source-link:"
	// The failed-start action zone retains the remedy it displayed, so a click
	// sends that remedy even if a later frame has changed the notice.
	zonePrefixAgentStartRemedy = "agent:start-remedy:"
)

func agentStartRemedyZoneID(kind protocol.AgentStartRemedyKind) string {
	return zonePrefixAgentStartRemedy + strconv.Itoa(int(kind))
}

func agentStartRemedyZonePacket(id string) []byte {
	kind, err := strconv.ParseUint(strings.TrimPrefix(id, zonePrefixAgentStartRemedy), 10, 8)
	if err != nil {
		return nil
	}
	return protocol.EncodeGUIAgentStartRemedy(protocol.AgentStartRemedyKind(kind))
}

// Approval zones retain their complete displayed target, including in cached
// transcript rows. Neither a resident index nor the current chat can retarget it.
func zoneIDAgentApproval(target protocol.AgentApprovalTarget, decision generated.AgentApprovalDecision) string {
	return fmt.Sprintf("%s%d:%s:%s:%s", zonePrefixAgentApproval, decision,
		url.QueryEscape(target.SessionID), url.QueryEscape(target.RequestID), url.QueryEscape(target.ToolCallID))
}

func agentApprovalZonePacket(id string) []byte {
	target, decision := agentApprovalZoneTarget(id)
	return protocol.EncodeGUIAgentToolApproval(target, decision)
}

func agentApprovalZoneTarget(id string) (protocol.AgentApprovalTarget, generated.AgentApprovalDecision) {
	parts := strings.Split(strings.TrimPrefix(id, zonePrefixAgentApproval), ":")
	if !strings.HasPrefix(id, zonePrefixAgentApproval) || len(parts) != 4 {
		return protocol.AgentApprovalTarget{}, 0
	}
	decision, err := strconv.ParseUint(parts[0], 10, 8)
	if err != nil {
		return protocol.AgentApprovalTarget{}, 0
	}
	var ids [3]string
	for index := range ids {
		ids[index], err = url.QueryUnescape(parts[index+1])
		if err != nil {
			return protocol.AgentApprovalTarget{}, 0
		}
	}
	return protocol.AgentApprovalTarget{
		SessionID: ids[0], RequestID: ids[1], ToolCallID: ids[2],
	}, generated.AgentApprovalDecision(decision)
}

func agentRetainedOutputZonePacket(id string) []byte {
	identity, ok := strings.CutPrefix(id, zonePrefixAgentRetainedOutput)
	if !ok {
		return nil
	}
	messageID, offer := agentToolOfferZoneTarget(identity)
	return protocol.EncodeGUIAgentReadRetainedOutput(messageID, offer)
}

func agentToolOfferZoneTarget(identity string) (uint32, [16]byte) {
	messageText, offerText, ok := strings.Cut(identity, ":")
	var offer [16]byte
	if !ok || len(offerText) != hex.EncodedLen(len(offer)) {
		return 0, offer
	}
	messageID, messageErr := strconv.ParseUint(messageText, 10, 32)
	_, offerErr := hex.Decode(offer[:], []byte(offerText))
	if messageErr != nil || offerErr != nil {
		return 0, offer
	}
	return uint32(messageID), offer
}

var agentToolOfferHitSeed = maphash.MakeSeed()

func (m Model) presentedAgentToolOfferHandler(layers []*lipgloss.Layer) (func(tea.MouseClickMsg), uint64) {
	if !m.agentChatVisible() || m.pickerVisible() || m.whichKeyVisible() {
		return nil, 0
	}
	type toolOfferHit struct {
		zone   *zoneInfo
		packet []byte
	}
	var hits []toolOfferHit
	var stamp uint64
	for id, zone := range m.zones.zones {
		var packet []byte
		switch {
		case strings.HasPrefix(id, zonePrefixAgentFolderRecovery):
			// Each wrapped label line has its own zone, all echoing the same offer.
			_, identity, _ := strings.Cut(id[len(zonePrefixAgentFolderRecovery):], ":")
			messageID, offer := agentToolOfferZoneTarget(identity)
			packet = protocol.EncodeGUIAgentFolderRecovery(messageID, offer)
		case strings.HasPrefix(id, zonePrefixAgentSourceLink):
			messageID, offer := agentToolOfferZoneTarget(id[len(zonePrefixAgentSourceLink):])
			packet = protocol.EncodeGUIAgentOpenTranscriptSource(messageID, offer)
		case strings.HasPrefix(id, zonePrefixAgentRetainedOutput):
			packet = agentRetainedOutputZonePacket(id)
		}
		if packet != nil {
			hits = append(hits, toolOfferHit{zone, packet})
			stamp ^= maphash.Comparable(agentToolOfferHitSeed, *zone)
		}
	}
	if len(hits) == 0 {
		return nil, 0
	}
	body, claim := m.layout.body, m.presentedClick
	return func(click tea.MouseClickMsg) {
		if !body.Contains(click.X, click.Y) {
			return
		}
		for _, layer := range layers {
			box := uiRect{X: layer.GetX(), Y: layer.GetY(), Width: layer.Width(), Height: layer.Height()}
			if box.Contains(click.X, click.Y) {
				return
			}
		}
		for _, hit := range hits {
			if hit.zone.InBounds(click) {
				claim.claimed, claim.packet = true, hit.packet
				return
			}
		}
	}, stamp
}

const zoneIDConversationClose = "agent:conversation-close"

func (m Model) agentDisplayedControlPacket(msg tea.MouseMsg) ([]byte, bool) {
	mouse := msg.Mouse()
	if !m.agentChatVisible() || !m.layout.body.Contains(mouse.X, mouse.Y) ||
		mouse.X < 0 || mouse.X >= m.width || mouse.Y < 0 || mouse.Y >= m.height ||
		m.editorTextOccluded(mouse.X, mouse.Y) {
		return nil, false
	}
	for _, control := range [...]struct{ zone, command string }{
		{zoneIDAgentModel, "agent_pick_model"},
		{zoneIDAgentHeaderHelp, "agent_toggle_help"},
		{zoneIDAgentHistory, "agent_retained_history"},
		{zoneIDAgentChecklist, "agent_checklist"},
		{zoneIDAgentQueue, "agent_queued_inputs"},
		{zoneIDConversationClose, "agent_close"},
	} {
		if zone := m.zones.Get(control.zone); zone != nil && zone.InBounds(msg) {
			return protocol.EncodeGUIExecuteCommand(control.command), true
		}
	}
	// Only scanned (actually displayed) zones are eligible. Looking up a current
	// resident message here would silently change the subject of an old control.
	// The completion popup floats over everything else, so its rows go first.
	for id, zone := range m.zones.zones {
		if strings.HasPrefix(id, zonePrefixAgentPromptCompletion) && zone.InBounds(msg) {
			packet := agentPromptCompletionZonePacket(id)
			return packet, packet != nil
		}
	}
	for id, zone := range m.zones.zones {
		if strings.HasPrefix(id, zonePrefixAgentApproval) && zone.InBounds(msg) {
			packet := agentApprovalZonePacket(id)
			return packet, packet != nil
		}
		if strings.HasPrefix(id, zonePrefixAgentStartRemedy) && zone.InBounds(msg) {
			packet := agentStartRemedyZonePacket(id)
			return packet, packet != nil
		}
	}
	return nil, false
}

func (m Model) renderAgentApprovalActions(message protocol.AgentChatMessage, width int, background color.Color) []string {
	muted := lipgloss.NewStyle().Foreground(m.palette().Muted()).Background(background)
	if message.Status != 0 {
		return []string{muted.Render("Waiting for approval update")}
	}
	if !message.ApprovalTarget.Valid() || len(message.ApprovalActions) == 0 {
		return []string{muted.Render("Approval unavailable")}
	}
	keyed := message.ApprovalKeyHint.Keys == ""
	rows := approvalActionRows(message.ApprovalActions, width, keyed)
	lines := make([]string, len(rows), len(rows)+1)
	for rowIndex, row := range rows {
		for index, placed := range row {
			if index != 0 {
				lines[rowIndex] += muted.Render(gap(approvalActionGap(placed.decision)))
			}
			// The label is cut to the row before it is drawn, so the whole control is visible and clickable.
			rendered := m.zones.markCachedTranscriptControl(zoneIDAgentApproval(message.ApprovalTarget, placed.decision), muted.Render(placed.label))
			lines[rowIndex] += rendered
		}
	}
	if !keyed {
		lines = append(lines, m.renderApprovalKeyHint(message.ApprovalKeyHint, background))
	}
	return lines
}

// renderApprovalKeyHint says how to reach the card's keys while the composer holds them, exactly as the BEAM wrote it:
// the keys, then what they let you do ("esc esc answer with keys"). The card line cuts it to the card.
func (m Model) renderApprovalKeyHint(hint generated.ComposerHint, background color.Color) string {
	keys := lipgloss.NewStyle().Bold(true).Foreground(m.palette().AgentText()).Background(background)
	muted := lipgloss.NewStyle().Foreground(m.palette().Muted()).Background(background)
	return keys.Render(sanitizeTerminalText(hint.Keys)) + muted.Render(" "+sanitizeTerminalText(hint.Action))
}

// placedApprovalAction is one control as drawn: its decision and its label, already fitted to the row.
type placedApprovalAction struct {
	decision generated.AgentApprovalDecision
	label    string
}

// approvalActionRows lays the card's BEAM-authored actions out in their order, filling each row before
// starting the next. Each is drawn as "[key] label" while its key answers the card (keyed), and as its label
// alone while the composer holds the keys. A label wider than the card is cut to fit a row of its own.
// approvalActionGap is the space before a control on a card's action row. Deny is set apart from the ways to allow by a
// wider gap, so the primary Allow once and the refusal are never read as neighbours.
func approvalActionGap(decision generated.AgentApprovalDecision) space {
	if decision == generated.AgentApprovalDecisionReject {
		return spacePanel
	}
	return decisionBarHalfGap
}

func approvalActionRows(actions []protocol.AgentApprovalAction, width int, keyed bool) [][]placedApprovalAction {
	width = max(width, 3)
	var rows [][]placedApprovalAction
	used := 0
	for _, action := range actions {
		label := sanitizeTerminalText(action.Label)
		if keyed {
			label = "[" + action.Key + "] " + label
		}
		if lipgloss.Width(label) > width {
			label = ansi.Truncate(label, width, "…")
		}
		needed := lipgloss.Width(label)
		separation := approvalActionGap(action.Decision).cols()
		if len(rows) > 0 && used+separation+needed <= width {
			rows[len(rows)-1] = append(rows[len(rows)-1], placedApprovalAction{action.Decision, label})
			used += separation + needed
			continue
		}
		rows = append(rows, []placedApprovalAction{{action.Decision, label}})
		used = needed
	}
	return rows
}
