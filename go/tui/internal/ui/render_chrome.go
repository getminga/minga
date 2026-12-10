package ui

import (
	"fmt"
	xansi "github.com/charmbracelet/x/ansi"
	"image/color"
	"sort"
	"strings"
	"unicode"

	"charm.land/lipgloss/v2"
	"github.com/charmbracelet/x/ansi"
	"github.com/getminga/minga/go/internal/generated"
	"github.com/getminga/minga/go/internal/protocol"
)

// pluralCount writes a count with a noun that agrees with it: "1 file", "2 files". It covers nouns that take a plain "s".
func pluralCount[N int | uint8 | uint16 | uint32](count N, label string) string {
	if count == 1 {
		return fmt.Sprintf("%d %s", count, label)
	}
	return fmt.Sprintf("%d %ss", count, label)
}

func (m Model) footerRows() int {
	if mini, ok := m.minibuffer(); ok && mini.Visible {
		if m.framedReviewConfirmation(mini) {
			return 4
		}
		if m.framedNewTask(mini) {
			return 5
		}
		return 2
	}
	return 1
}

func (m Model) footerLines() []string {
	status := fmt.Sprintf("row %d col %d", m.cursorRow+1, m.cursorCol+1)
	if chromeStatus, ok := m.statusBar(); ok {
		if chromeStatus.Review != nil {
			status = m.renderReviewStatus(*chromeStatus.Review)
		} else if len(chromeStatus.Left) > 0 || len(chromeStatus.Right) > 0 || chromeStatus.PendingKeys != "" {
			status = m.renderStatusSegments(chromeStatus)
		} else if chromeStatus.Filename != "" {
			icon := devIconForPath(chromeStatus.Filename, false)
			prefix := chromeStatus.Filename
			if icon.glyph != "" {
				prefix = icon.glyph + " " + chromeStatus.Filename
			}
			status = prefix + gap(modelineSegmentGap) + fmt.Sprintf("%d:%d", chromeStatus.Line, chromeStatus.Column)
			if message := m.renderStatusNotice(chromeStatus); message != "" {
				status += gap(modelineSegmentGap) + message
			}
		} else if message := m.renderStatusNotice(chromeStatus); message != "" {
			status = message
		}
	}
	if search, ok := m.searchState(); ok && search.Active {
		status += gap(modelineSegmentGap) + fmt.Sprintf("search %d/%d", search.CurrentIndex, search.Count)
	}
	if ext := m.extensionRuntimeStatus(); ext != "" {
		status += gap(modelineSegmentGap) + ext
	}
	if m.resyncPending {
		// A frame transaction was discarded and the model asked the BEAM for a
		// keyframe (#2219). Surface a subtle indicator while it waits so a stalled
		// resync is visible without competing with real status content; it clears
		// when a valid commit applies. Styled with the muted error tone at low
		// intensity rather than the loud full-screen surface.
		badge := lipgloss.NewStyle().Faint(true).Foreground(m.palette().Warning()).Background(m.palette().Base()).Render("resync…")
		status += gap(modelineSegmentGap) + badge
	}
	lines := []string{
		lipgloss.NewStyle().Foreground(m.palette().Muted()).Background(m.palette().Base()).Width(m.width).Render(fitStyled(status, m.width)),
	}
	// The committed minibuffer visibility authors the second footer row. Popup
	// visibility must not independently change the body's available allocation.
	if mini, ok := m.minibuffer(); ok && mini.Visible {
		if m.framedReviewConfirmation(mini) {
			return append(m.renderReviewConfirmation(mini), lines...)
		}
		if m.framedNewTask(mini) {
			return append(m.renderNewTaskPrompt(mini), lines...)
		}
		lines = append(lines, m.renderMinibuffer(mini))
	}
	return lines
}

// The echo lane is distinct from the one-cell spacing between persistent chips.
const modelineEchoGap = spaceXL

// renderStatusSegments draws the modeline: the left cluster from the leading inset, the right cluster at the trailing inset, and the echo text between them.
// The BEAM sends the segments in order with drop ranks; this frontend measures its own width (ADR-0001) and applies the ranks, lowest first, until everything fits.
// When the essential labels cannot share a row, More opens the BEAM's focused modeline inspection.
func (m Model) renderStatusSegments(status protocol.StatusBar) string {
	surface := lipgloss.NewStyle().Background(m.palette().ChromeSurface())
	message := m.renderStatusNotice(status)
	echoGap := modelineEchoGap.cols()
	reserved := 0
	if width := lipgloss.Width(message); width > 0 {
		reserved = min(width+2*echoGap, m.width*34/100)
	}
	// Reserve the indivisible details control before fitting essentials. A
	// requested full notice is soft; its last recovery route is not.
	noticeMinimum := 0
	if m.shortestNotice(status) > 0 {
		noticeMinimum = ansi.StringWidth(noticeDetailsLabel) + 2*modelineSegmentGap.cols()
		reserved = max(noticeMinimum, min(lipgloss.Width(message)+2*echoGap, m.width*75/100))
	}
	hovered := -1
	hoverWidth := 0
	hoverFallbackWidth := 0
	hoverCue := false
	twistCue := ""
	if message == "" {
		if index, cue := m.modelineHoverCue(status); cue != "" {
			hovered = index
			message = surface.Foreground(m.palette().ChromeText()).Render(sanitizeTerminalText(cue))
			hoverCue = true
			hoverWidth = lipgloss.Width(message) + 2*echoGap
			if status.ModelineInspectionKey != "" {
				hoverFallbackWidth = ansi.StringWidth(status.ModelineInspectionKey) + 2*echoGap
			}
		} else if m.twistHover.valid && m.twistHover.text != "" && !m.pickerVisible() && !m.whichKeyVisible() && m.actMenu().Visible == 0 {
			twistCue = sanitizeTerminalText(m.twistHover.text)
			message = surface.Foreground(m.palette().ChromeText()).Render(twistCue)
		}
	}
	// showcmd: echo the pending key sequence as a dim segment at the head of the right cluster so every keypress is acknowledged instantly (issue #2666).
	// The BEAM clears it (empty string) when the sequence resolves or aborts, and keeps it while which-key is open, so
	// the modeline names the prefix the panel waits on; no timer lives here. It draws in the text_muted role, secondary to the filetype beside it.
	pending := ""
	if status.PendingKeys != "" {
		pending = lipgloss.NewStyle().Foreground(m.palette().Role(generated.ColorRoleTextMuted)).Background(m.palette().ChromeSurface()).Render(m.modelinePendingText(status)) + surface.Render(gap(modelineSegmentGap))
	}
	inset := modelineInset.cols()
	budget := max(m.width-2*inset-lipgloss.Width(pending), 0)
	segments := make([]protocol.StatusSegment, 0, len(status.Left)+len(status.Right))
	segments = append(append(segments, status.Left...), status.Right...)
	essentialBudget := max(budget-noticeMinimum, 0)
	hoverOffset := m.modelineHover.point.X - inset
	if hovered >= len(status.Left) {
		hoverOffset = m.width - inset - 1 - m.modelineHover.point.X
	}
	fitted := fitModeline(segments, len(status.Left), budget-reserved, essentialBudget, hovered, hoverWidth, hoverFallbackWidth, hoverOffset, m.modelineSegmentWidth)
	more := ""
	moreZone := ""
	if fitted.width(m.modelineSegmentWidth) > essentialBudget || m.modelinePendingText(status) != status.PendingKeys {
		control := m.modelineMoreLabel()
		controlWidth := lipgloss.Width(control) + modelineSegmentGap.cols()
		moreZone = zoneIDModelineMore
		// When two controls would displace mode or attention, a single More
		// carries the exact notice as well as the complete modeline facts.
		if noticeMinimum > 0 && essentialBudget-controlWidth < fitted.protectedWidth(m.modelineSegmentWidth) {
			essentialBudget = budget
			moreZone = zoneIDModelineNoticeMore
			message = ""
		}
		fitted = fitted.prefix(max(essentialBudget-controlWidth, 0), m.modelineSegmentWidth)
		more = surface.Render(gap(modelineSegmentGap)) + m.zones.Mark(moreZone, surface.Foreground(m.palette().ChromeText()).Render(control))
	}
	left := m.renderModelineCluster(fitted.left)
	right := pending + m.renderModelineCluster(fitted.right) + more
	available := max(m.width-2*inset-lipgloss.Width(left)-lipgloss.Width(right), 0)
	leadingGap, trailingGap := echoGap, echoGap
	if left == "" {
		leadingGap = 0
	}
	if right == "" {
		trailingGap = 0
	}
	room := max(available-leadingGap-trailingGap, 0)
	// Plain echo text can use the trailing boundary's extra cell before clipping.
	// Keep the leading boundary distinct from the persistent facts.
	if !hoverCue && noticeMinimum == 0 && lipgloss.Width(message) > room {
		trailingGap = min(trailingGap, modelineSegmentGap.cols())
		room = max(available-leadingGap-trailingGap, 0)
	}
	// Keep the original minimum recovery route even when wider boundaries
	// cannot coexist with the protected facts and More.
	if noticeMinimum > 0 && room < ansi.StringWidth(noticeDetailsLabel) {
		leadingGap = min(leadingGap, modelineSegmentGap.cols())
		trailingGap = min(trailingGap, modelineSegmentGap.cols())
		room = max(available-leadingGap-trailingGap, 0)
	}
	if lipgloss.Width(message) > room {
		if hoverCue {
			message = ""
			// Never leave a partial key or explanation beside the chips.
			cue := "Inspect modeline"
			if status.ModelineInspectionKey != "" && ansi.StringWidth(status.ModelineInspectionKey) <= room {
				cue = status.ModelineInspectionKey
			}
			if ansi.StringWidth(cue) <= room {
				message = surface.Foreground(m.palette().ChromeText()).Render(cue)
			}
		} else if twistCue != "" {
			if room > 0 {
				message = surface.Foreground(m.palette().ChromeText()).Render(ansi.TruncateWc(twistCue, room, "…"))
			} else {
				message = ""
			}
		} else {
			message = m.fitStatusNotice(status, room)
		}
	}
	messageWidth := lipgloss.Width(message)
	// Anchor the echo at the leading edge of its lane; unused width belongs before the right cluster.
	leftSpacer := ""
	if messageWidth > 0 {
		leftSpacer = strings.Repeat(" ", leadingGap)
	}
	rightSpacer := strings.Repeat(" ", max(available-messageWidth-len(leftSpacer), 0))
	// Hover can itself change fitting. Do not teach a fact if the resulting chip
	// no longer contains the pointer (for example after compacting a neighbour).
	rightX := inset + lipgloss.Width(left) + len(leftSpacer) + messageWidth + len(rightSpacer)
	moreEnd := rightX + lipgloss.Width(right)
	moreStart := moreEnd - lipgloss.Width(more) + modelineSegmentGap.cols()
	if hovered >= 0 && !m.modelineHoverFits(fitted, hovered, inset, rightX+lipgloss.Width(pending)) ||
		hoverCue && m.modelineHover.more && (moreZone != zoneIDModelineMore ||
			m.modelineHover.point.X < moreStart || m.modelineHover.point.X >= min(moreEnd, m.width)) {
		m.modelineHover = modelineHover{}
		return m.renderStatusSegments(status)
	}
	edge := surface.Render(gap(modelineInset))
	row := edge + left + surface.Render(leftSpacer) + message + surface.Render(rightSpacer) + right + edge
	if m.width < modelineMinimumWidth {
		return fitStyled(row, m.width)
	}
	return row
}

func (m Model) modelinePendingText(status protocol.StatusBar) string {
	limit := max(m.width/3, 1)
	if m.width < 24 {
		limit = max(m.width/5, 1)
	}
	return ansi.Truncate(status.PendingKeys, limit, "…")
}

// fittedSegment is one segment the modeline keeps: its index in the BEAM's order and whether it shows its compact form (the state mark and compact text).
type fittedSegment struct {
	index   int
	segment protocol.StatusSegment
	compact bool
}

type fittedModeline struct {
	left  []fittedSegment
	right []fittedSegment
}

func (f fittedModeline) width(measure func(protocol.StatusSegment, bool) int) int {
	width, count := 0, 0
	for _, cluster := range [][]fittedSegment{f.left, f.right} {
		for _, kept := range cluster {
			width += measure(kept.segment, kept.compact)
			count++
		}
	}
	return width + max(count-1, 0)*modelineSegmentGap.cols()
}

// Mode and attention lead the BEAM's ordered essentials.
func (f fittedModeline) protectedWidth(measure func(protocol.StatusSegment, bool) int) int {
	width := 0
	for _, kept := range f.left {
		if kept.segment.Name != "mode" && kept.segment.Name != "needs_you" {
			break
		}
		if width > 0 {
			width += modelineSegmentGap.cols()
		}
		width += measure(kept.segment, kept.compact)
	}
	return width
}

const zoneIDModelineMore = "modeline:more"
const zoneIDModelineNoticeMore = "modeline:notice-more"
const modelineMinimumWidth = 20

func (m Model) modelineMoreLabel() string {
	if m.width < modelineMinimumWidth {
		return "…"
	}
	if m.width < 24 {
		return "More"
	}
	return "More ›"
}

// Keep a whole ordered prefix of the compact essentials. The remaining facts
// are explicitly represented by More, rather than by clipped click targets.
func (f fittedModeline) prefix(width int, measure func(protocol.StatusSegment, bool) int) fittedModeline {
	var result fittedModeline
	used, count := 0, 0
	for side, cluster := range [][]fittedSegment{f.left, f.right} {
		for _, kept := range cluster {
			size := measure(kept.segment, kept.compact)
			if count > 0 {
				size += modelineSegmentGap.cols()
			}
			if used+size > width {
				return result
			}
			used += size
			count++
			if side == 0 {
				result.left = append(result.left, kept)
			} else {
				result.right = append(result.right, kept)
			}
		}
	}
	return result
}

// fitModeline applies the BEAM's drop ranks in ascending order until the segments, with one segment gap between neighbours in each cluster, fit in width.
// Every segment at the current rank goes at once; a segment with a compact form collapses instead and stays. Rank 0 never drops.
func fitModeline(segments []protocol.StatusSegment, leftCount int, width, essentialWidth int, hovered int, hoverWidth, hoverFallbackWidth, hoverOffset int, measure func(protocol.StatusSegment, bool) int) fittedModeline {
	compact := make([]bool, len(segments))
	dropped := make([]bool, len(segments))
	// Keep the segments between the hovered chip and its anchored edge unchanged.
	canYield := func(i int) bool {
		return hovered < leftCount && i > hovered || hovered >= leftCount && i < hovered
	}
	total := func(forHover, minimum bool) int {
		sum := 0
		clusters := [2]int{}
		for i, segment := range segments {
			if dropped[i] {
				continue
			}
			if minimum && canYield(i) && segment.Drop != 0 && !segment.HasCompact {
				continue
			}
			sum += measure(segment, compact[i] || minimum && canYield(i) && segment.Drop != 0)
			if i < leftCount {
				clusters[0]++
			} else {
				clusters[1]++
			}
		}
		for _, count := range clusters {
			if count > 1 {
				sum += (count - 1) * modelineSegmentGap.cols()
			}
		}
		if !forHover && clusters[0] > 0 && clusters[1] > 0 {
			sum += modelineSegmentGap.cols()
		}
		return sum
	}
	ranks := modelineDropRanks(segments)
	fit := func(limit int, forHover bool) {
		for _, rank := range ranks {
			if total(forHover, false) <= limit {
				break
			}
			for i, segment := range segments {
				if segment.Drop != rank || forHover && !canYield(i) {
					continue
				}
				if segment.HasCompact {
					compact[i] = true
				} else {
					dropped[i] = true
				}
			}
		}
	}
	fit(width, false)
	// Shorten essential facts only when they cannot fit in the actual row, not merely to grant the notice its requested reservation.
	if total(false, false) > essentialWidth {
		for i, segment := range segments {
			if segment.Drop == 0 && segment.HasCompact {
				compact[i] = true
			}
		}
	}
	if hovered >= 0 && !dropped[hovered] {
		limit := width - hoverWidth
		// Try authored compact essentials only for the complete explanation, and only
		// if the resulting hovered chip still contains the pointer. Never hide an
		// essential just to make room for an explanation.
		if total(true, true) > limit {
			resting := append([]bool(nil), compact...)
			for i, segment := range segments {
				if total(true, true) <= limit {
					break
				}
				if canYield(i) && segment.Drop == 0 && segment.HasCompact {
					compact[i] = true
				}
			}
			if total(true, true) > limit && segments[hovered].HasCompact {
				offset := hoverOffset
				for i, segment := range segments {
					if i != hovered && !canYield(i) && !dropped[i] {
						offset -= measure(segment, compact[i]) + modelineSegmentGap.cols()
					}
				}
				if offset >= 0 && offset < measure(segments[hovered], true) {
					compact[hovered] = true
				}
			}
			if total(true, true) > limit {
				compact = resting
			}
		}
		// If the complete explanation still cannot fit, reserve the active inspection key instead.
		if hoverFallbackWidth > 0 && total(true, true) > limit {
			limit = width - hoverFallbackWidth
		}
		if total(true, false) > limit && total(true, true) <= limit {
			fit(limit, true)
		}
	}
	var fitted fittedModeline
	for i, segment := range segments {
		if dropped[i] {
			continue
		}
		kept := fittedSegment{index: i, segment: segment, compact: compact[i]}
		if i < leftCount {
			fitted.left = append(fitted.left, kept)
		} else {
			fitted.right = append(fitted.right, kept)
		}
	}
	return fitted
}

// modelineDropRanks lists the nonzero drop ranks present, lowest first.
func modelineDropRanks(segments []protocol.StatusSegment) []byte {
	seen := map[byte]bool{}
	ranks := []byte{}
	for _, segment := range segments {
		if segment.Drop != 0 && !seen[segment.Drop] {
			seen[segment.Drop] = true
			ranks = append(ranks, segment.Drop)
		}
	}
	sort.Slice(ranks, func(a, b int) bool { return ranks[a] < ranks[b] })
	return ranks
}

func (m Model) modelineSegmentWidth(segment protocol.StatusSegment, compact bool) int {
	return lipgloss.Width(m.renderModelineSegment(segment, compact))
}

// renderModelineCluster draws kept segments one segment gap apart.
// Each segment is its own mouse zone, so a click runs its command and pointer motion over it echoes what it means and its key.
func (m Model) renderModelineCluster(segments []fittedSegment) string {
	surface := lipgloss.NewStyle().Background(m.palette().ChromeSurface())
	parts := make([]string, 0, len(segments))
	for _, kept := range segments {
		text := m.renderModelineSegment(kept.segment, kept.compact)
		parts = append(parts, m.zones.Mark(zoneIDModelineSegment(kept.index), text))
	}
	return strings.Join(parts, surface.Render(gap(modelineSegmentGap)))
}

// renderModelineSegment draws one segment: the mode pill as the one saturated block, a state's glyph before its words, E and W as the marks of error and warning counts, the detail (such as the file's folder) faint after the words, and the compact form as the state glyph and its compact text.
// Other icon names draw nothing here: a terminal font has no reliable picture for them, and the words already say what the item is.
func (m Model) renderModelineSegment(segment protocol.StatusSegment, compact bool) string {
	theme := m.palette()
	style := modelineText.style(theme).Foreground(theme.ChromeText()).Background(theme.ChromeSurface())
	if segment.Name == "mode" {
		bg, fg := m.modeColors(segment.Text)
		style = style.Background(bg).Foreground(fg).Bold(true).Padding(padding(modelinePillPaddingV, modelinePillPaddingH))
	}
	if segment.FG != 0 {
		style = style.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", segment.FG)))
	}
	if segment.BG != 0 {
		style = style.Background(lipgloss.Color(fmt.Sprintf("#%06X", segment.BG)))
	}
	if segment.Attrs&0x01 != 0 {
		style = style.Bold(true)
	}
	if segment.Attrs&0x02 != 0 {
		style = style.Underline(true)
	}
	if segment.Attrs&0x04 != 0 {
		style = style.Italic(true)
	}
	words := sanitizeTerminalText(segment.Text)
	if compact {
		words = sanitizeTerminalText(segment.Compact)
	}
	mark := ""
	if state, ok := generated.SpineStateFromWire(segment.State); ok {
		mark = state.Token().Glyph
	} else if segment.Icon == "error" || segment.Name == "errors" {
		mark = "E"
	} else if segment.Icon == "warning" || segment.Name == "warnings" {
		mark = "W"
	}
	var drawn string
	switch {
	case mark == "":
		drawn = style.Render(words)
	case words == "":
		drawn = style.Render(mark)
	default:
		drawn = style.Render(mark + gap(modelineGlyphToWords) + words)
	}
	if compact || segment.Detail == "" {
		return drawn
	}
	detail := style.Foreground(theme.TextFaint()).Bold(false)
	return drawn + detail.Render(gap(modelineGlyphToWords)+sanitizeTerminalText(segment.Detail))
}

func modelineHoverText(segment protocol.StatusSegment) string {
	if segment.Label == "" {
		return ""
	}
	if segment.Key != "" {
		return segment.Label + " · " + segment.Key
	}
	return segment.Label
}

// Resolve the exact fact again, not the previous slot. A replacement with the
// same text but a different command or label is not the same fact.
func (m Model) modelineHoverCue(status protocol.StatusBar) (int, string) {
	hover := m.modelineHover
	if !hover.valid || modelineHoverText(hover.segment) == "" ||
		!m.layout.footer.Contains(hover.point.X, hover.point.Y) ||
		m.modelineHoverOccluded(hover.point.X, hover.point.Y) ||
		hover.point.Y != m.layout.footer.Y {
		return -1, ""
	}
	if hover.more {
		if hover.segment == modelineMoreFact(status) {
			return -1, modelineHoverText(hover.segment)
		}
		return -1, ""
	}
	index := 0
	for _, cluster := range [2][]protocol.StatusSegment{status.Left, status.Right} {
		for _, segment := range cluster {
			if segment == hover.segment {
				return index, modelineHoverText(segment)
			}
			index++
		}
	}
	return -1, ""
}

// The picker owns its backdrop, but which-key owns only the panel it paints.
// Resolve its current bounds from the same geometry as the rendered layer.
func (m Model) modelineHoverOccluded(x, y int) bool {
	picker := m.pickerVisible()
	if m.actMenu().Visible == 1 || !modelineChipAllowed(picker, m.modelineHover.segment) {
		return true
	}
	if picker {
		return false // View checks the mode pill against its actual composed layers.
	}
	if m.whichKeyVisible() && m.width >= 4 {
		which, _ := m.whichKey()
		g := m.whichKeyGeometry(which)
		if m.whichKeyPlacement(g.outer, whichKeyBandsHeight(g.bands, g.headingRows)+2).Contains(x, y) {
			return true
		}
	}
	return m.placedOverlayContains(x, y)
}

func (m Model) modelineHoverFits(fitted fittedModeline, index, leftX, rightX int) bool {
	for i, cluster := range [2][]fittedSegment{fitted.left, fitted.right} {
		x := [2]int{leftX, rightX}[i]
		for _, kept := range cluster {
			width := m.modelineSegmentWidth(kept.segment, kept.compact)
			if kept.index == index {
				return x <= m.modelineHover.point.X && m.modelineHover.point.X < min(x+width, m.width)
			}
			x += width + modelineSegmentGap.cols()
		}
	}
	return false
}

// extensionRuntimeStatus returns a compact, deterministic summary of the active
// gui_extension_runtime (0xA3) envelopes for the footer status line. It is the
// minimal honest "expose to render" surface until an extension ships a terminal
// view (mirroring the macOS registry, which also has no in-tree renderer): it
// proves the envelope was consumed and names which extensions are live without
// inventing payload-specific UI.
func (m Model) extensionRuntimeStatus() string {
	if len(m.extensionRuntimes) == 0 {
		return ""
	}
	ids := make([]string, 0, len(m.extensionRuntimes))
	for id := range m.extensionRuntimes {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	return "ext " + strings.Join(ids, ",")
}

// renderStatusNotice draws the echo-line notice and the next steps it names (docs/design/anatomy.md, "Notice"): the message, then each action as a key in the accent colour and its word in the chrome text colour, separated by a muted centred dot. Each action is a click zone that runs its command. The operation lane draws no actions.
func (m Model) renderStatusNotice(status protocol.StatusBar) string {
	message, hasActions := m.renderStatusMessage(status)
	if !hasActions {
		return message
	}
	return m.zones.Mark(zoneIDNoticeDetails, message) + m.renderNoticeActions(status, true)
}

const noticeDetailsLabel = "Actions…"

// Recovery actions are indivisible. Fit the complete answer, then its keys,
// then shorten the explanation ahead of the keys. The message opens the full
// notice; when even the keys cannot fit, show one bounded route to all of them.
func (m Model) fitStatusNotice(status protocol.StatusBar, width int) string {
	message, hasActions := m.renderStatusMessage(status)
	if !hasActions {
		return ansi.Truncate(message, width, "…")
	}
	if full := message + m.renderNoticeActions(status, true); lipgloss.Width(full) <= width {
		return m.zones.Mark(zoneIDNoticeDetails, message) + m.renderNoticeActions(status, true)
	}
	keys := m.renderNoticeActions(status, false)
	if room := width - lipgloss.Width(keys); room > 0 {
		return m.zones.Mark(zoneIDNoticeDetails, fitNoticeMessage(message, room)) + keys
	}
	details := lipgloss.NewStyle().Background(m.palette().ChromeSurface()).Foreground(m.palette().Accent()).Render(noticeDetailsLabel)
	if room := width - lipgloss.Width(details) - noticeMessageToAction.cols(); room > 0 {
		return m.zones.Mark(zoneIDNoticeDetails, fitNoticeMessage(message, room)+gap(noticeMessageToAction)+details)
	}
	if lipgloss.Width(details) <= width {
		return m.zones.Mark(zoneIDNoticeDetails, details)
	}
	return m.zones.Mark(zoneIDNoticeDetails, ansi.Truncate(details, width, "…"))
}

// Preserve both the result and its qualifier: e.g. a no-match notice's scope
// or a reference notice's "(no server)" must not disappear behind a long query.
func fitNoticeMessage(message string, width int) string {
	total := lipgloss.Width(message)
	if total <= width {
		return message
	}
	const ellipsis = "…"
	ellipsisWidth := lipgloss.Width(ellipsis)
	if width <= ellipsisWidth {
		return ansi.Truncate(message, width, ellipsis)
	}
	left := (width - ellipsisWidth) / 2
	right := width - ellipsisWidth - left
	return ansi.Truncate(message, left+ellipsisWidth, ellipsis) + ansi.TruncateLeft(message, total-right, "")
}

// shortestNotice is zero for any echo text without offered actions.
func (m Model) shortestNotice(status protocol.StatusBar) int {
	message, hasActions := m.renderStatusMessage(status)
	if !hasActions {
		return 0
	}
	return lipgloss.Width(message + m.renderNoticeActions(status, false))
}

// renderNoticeActions draws the next steps after a notice that owns the echo line.
func (m Model) renderNoticeActions(status protocol.StatusBar, words bool) string {
	p := m.palette()
	surface := lipgloss.NewStyle().Background(p.ChromeSurface())
	muted := surface.Foreground(p.Muted())
	accent := surface.Foreground(p.Accent())
	actions := ""
	for index, action := range status.MessageActions {
		dot := muted.Render(gap(noticeMessageToAction) + "·" + gap(noticeActionToAction))
		// The word is the next step itself, so it reads in the chrome text colour; only the separating dot is muted.
		part := accent.Render(sanitizeTerminalText(action.Key))
		if action.Key == "" {
			part = accent.Render(sanitizeTerminalText(action.Label))
		} else if words {
			part += surface.Foreground(p.ChromeText()).Render(gap(noticeKeyToAction) + sanitizeTerminalText(action.Label))
		}
		actions += dot + m.zones.Mark(zoneIDNoticeAction(index), part)
	}
	return actions
}

// renderStatusMessage renders whichever source owns the echo line and says whether to show notice actions.
func (m Model) renderStatusMessage(bar protocol.StatusBar) (string, bool) {
	text, status, hasOperationPresentation := m.feedback.presentation()
	operationOwnsLane := hasOperationPresentation && (activeOperation(status) || bar.Message == "")
	hasActions := !operationOwnsLane && len(bar.MessageActions) > 0
	p := m.palette()
	foreground := p.Warning()
	if operationOwnsLane {
		switch status {
		case generated.OperationStatusPending, generated.OperationStatusQueued:
			foreground = p.ChromeText()
		case generated.OperationStatusRunning:
			foreground = p.Accent()
		case generated.OperationStatusSuccess:
			foreground = p.Hint()
		case generated.OperationStatusError:
			foreground = p.Error()
		case generated.OperationStatusTimeout:
			foreground = p.Warning()
		case generated.OperationStatusCanceled:
			foreground = p.Muted()
		case generated.OperationStatusStale:
			foreground = p.Info()
		}
	} else {
		text = bar.Message
		if hasActions {
			foreground = p.ChromeText()
		}
	}
	text = sanitizeTerminalText(text)
	if text == "" {
		return "", false
	}
	return lipgloss.NewStyle().Bold(!hasActions).Foreground(foreground).Background(p.ChromeSurface()).Render(text), hasActions
}

func sanitizeTerminalText(text string) string {
	return strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return ' '
		}
		return r
	}, ansi.Strip(text))
}

// modeColors returns the background and foreground colors for a vi mode pill
// badge based on the segment text content. The palette accessors (ModeNormal,
// ModeInsert, ModeVisual) fall back gracefully when theme slots are absent.
func (m Model) modeColors(text string) (bg, fg color.Color) {
	theme := m.palette()
	trimmed := strings.TrimSpace(strings.ToUpper(text))
	switch {
	case strings.Contains(trimmed, "INSERT"):
		return theme.ModeInsert(), theme.ModeInsertText()
	case strings.Contains(trimmed, "VISUAL"):
		return theme.ModeVisual(), theme.ModeVisualText()
	default:
		// NORMAL and any other/unknown mode get the normal treatment.
		return theme.ModeNormal(), theme.ModeNormalText()
	}
}

func (m Model) gitSummary(git protocol.GitStatus) string {
	parts := []string{"git " + git.Branch}
	if git.Syncing {
		parts = append(parts, "syncing")
	}
	if git.Ahead > 0 {
		parts = append(parts, fmt.Sprintf("ahead %d", git.Ahead))
	}
	if git.Behind > 0 {
		parts = append(parts, fmt.Sprintf("behind %d", git.Behind))
	}
	if len(git.Entries) > 0 {
		parts = append(parts, pluralCount(len(git.Entries), "file"))
	}
	return strings.Join(parts, gap(spaceXL))
}

// renderCleanTree draws a clean tree's empty-state anatomy below the panel title and records each next step for clicks.
func (m Model) renderCleanTree(lines []string, startRow int, empty generated.EmptyList, style lipgloss.Style, width int, hits *gitStatusHits) []string {
	colors := m.treeEmptyListColors()
	body := emptyListHeader(empty, width, colors, m.palette())
	actionStart := len(body)
	body = append(body, emptyListActions(empty, width, colors)...)
	for i, line := range body {
		row := startRow + i
		if row >= len(lines) {
			break
		}
		if i >= actionStart && row < hits.box.Height {
			line = m.zones.Mark(zoneIDEmptyListAction(i-actionStart), line)
			hits.actions = append(hits.actions, empty.Actions[i-actionStart].ID)
		}
		lines[row] = line
	}
	// The rows below the steps keep the panel's surface, so the panel does not end where its text does.
	for row := startRow + len(body); row < len(lines); row++ {
		lines[row] = style.Render(fit("", width))
	}
	return lines
}

func (m Model) renderGitStatusPanel(git protocol.GitStatus, style, selected lipgloss.Style, width, height int, hits *gitStatusHits) []string {
	lines := make([]string, height)
	if height == 0 {
		return lines
	}
	toast := git.Toast
	title := m.gitSummary(git)
	switch {
	case git.RepoState == 1:
		title = "Not a Git repository"
	case git.RepoState == 2:
		title = "Loading Git status…"
	case len(git.Entries) == 0 && !git.Syncing && git.Empty == nil:
		title += " · Clean"
	}
	lines[0] = style.Bold(true).Render(fit(title, width))
	startRow := 1
	closeHint := "q close"
	if git.PanelID != 0 && width >= lipgloss.Width(closeHint) {
		if lipgloss.Width(title)+spaceSM.cols()+lipgloss.Width(closeHint) <= width {
			room := width - lipgloss.Width(closeHint) - spaceSM.cols()
			lines[0] = style.Bold(true).Render(fit(title, room) + gap(spaceSM) + m.zones.Mark(zoneIDGitClose, closeHint))
		} else if height > startRow {
			lines[startRow] = style.Render(m.zones.Mark(zoneIDGitClose, closeHint))
			startRow++
		}
	}
	if toast.Visible && toast.Action == 1 && toast.ID != 0 && height > startRow {
		lines[startRow] = style.Bold(true).Render(fit("Pull & Retry (r)", width))
		if startRow < hits.box.Height {
			hits.retryID = toast.ID
			lines[startRow] = m.zones.Mark(zoneIDGitRetry, lines[startRow])
		}
		startRow++
	}
	// A clean tree shows its next steps below the title and any retry row, as on macOS.
	if len(git.Entries) == 0 && git.Empty != nil {
		return m.renderCleanTree(lines, startRow, *git.Empty, style, width, hits)
	}
	cursor := int(git.TerminalCursor)
	start := max(cursor-(height-startRow)+1, 0)
	rank := 0
	drawRow := func(label string, entry *protocol.GitStatusEntry) {
		if i := rank - start + startRow; i >= startRow && i < height {
			rowStyle := style
			if rank == cursor {
				rowStyle = selected
			}
			line := rowStyle.Render(fit(label, width))
			if entry != nil && git.PanelID != 0 && i < hits.box.Height {
				if hits.rows == nil {
					hits.rows = make([]gitStatusRowTarget, 0, min(len(git.Entries), hits.box.Height-startRow))
				}
				line = m.zones.Mark(zoneIDGitStatusRow(i), line)
				hits.rows = append(hits.rows, gitStatusRowTarget{row: i, path: entry.Path, section: entry.Section})
			}
			lines[i] = line
		}
		rank++
	}

	var counts [4]int
	for _, entry := range git.Entries {
		if entry.Section < 4 {
			counts[entry.Section]++
		}
	}
	names := [4]string{"Staged", "Changes", "Untracked", "Conflicts"}
	for _, section := range [...]byte{3, 0, 1, 2} {
		if counts[section] == 0 || rank >= start+height-startRow {
			continue
		}
		marker := "▾ "
		collapsed := git.TerminalCollapsed&(1<<section) != 0
		if collapsed {
			marker = "▸ "
		}
		drawRow(fmt.Sprintf("%s%s (%d)", marker, names[section], counts[section]), nil)
		if !collapsed {
			for _, entry := range git.Entries {
				if rank >= start+height-startRow {
					break
				}
				if entry.Section == section {
					drawRow(gap(spaceXL)+entry.Path, &entry)
				}
			}
		}
	}
	for i := 1; i < len(lines); i++ {
		if lines[i] == "" {
			lines[i] = style.Render(strings.Repeat(" ", width))
		}
	}
	return lines
}

func (m Model) renderMinibuffer(mini protocol.Minibuffer) string {
	if (mini.Mode == 10 || mini.Mode == reviewConfirmationMode) && len(mini.Items) > 0 {
		return m.renderPromptChoices(mini)
	}
	prompt := mini.Prompt
	if prompt == "" {
		prompt = "> "
	}
	value := mini.Input
	if mini.Context != "" {
		value += gap(spaceXL) + mini.Context
	}
	return m.charmInput(prompt, value, mini.CursorPos, m.palette().Accent())
}

// Completion rows carry semantic hit zones. Give items the available rows
// first, then committed documentation, then the frame and title.
func (m Model) renderCompletion(completion protocol.Completion, width, height int) []string {
	theme := m.palette()
	innerWidth, innerHeight := width, height
	itemRows := min(len(completion.Items), height)
	spareRows := height - itemRows
	doc := completion.Documentation
	frameRows := 3
	if len(doc) > 0 && spareRows >= 2 {
		frameRows += 2 // Keep room for the documentation title and its first line.
	}
	framed := spareRows >= frameRows && width >= 3
	titleRows := 0
	var lines []string
	if framed {
		innerWidth -= 2
		innerHeight -= 2
		titleRows = 1
		titleStyle := lipgloss.NewStyle().Bold(true).Foreground(theme.Accent()).Background(theme.PopupChrome()).Width(innerWidth).ColorWhitespace(true)
		lines = append(lines, renderPadded(titleStyle, " Completion", innerWidth))
	}

	// The doc pane renders for the BEAM-committed selection (two-index split:
	// highlight follows local preview, docs follow committed).
	docLines := []string(nil)
	if len(doc) > 0 {
		docLines = m.renderCompletionDocPane(doc, innerWidth, innerHeight-titleRows-itemRows)
	}

	rowBudget := innerHeight - titleRows - len(docLines)
	selected := m.effectiveCompletionIndex(completion)
	start := 0
	if selected >= rowBudget && rowBudget > 0 {
		start = selected - rowBudget + 1
	}
	end := min(start+rowBudget, len(completion.Items))
	for index := start; index < end; index++ {
		row := m.renderCompletionItemRow(completion.Items[index], index == selected, innerWidth)
		lines = append(lines, m.zones.Mark(zoneIDCompletionItem(index), row))
	}
	lines = append(lines, docLines...)
	if !framed {
		return lines
	}

	content := strings.Join(lines, "\n")
	bordered := lipgloss.NewStyle().
		Border(lipgloss.RoundedBorder()).
		BorderForeground(theme.PopupBorder()).
		BorderBackground(theme.PopupSurface()).
		Background(theme.PopupSurface()).
		ColorWhitespace(true).
		Render(content)

	return strings.Split(bordered, "\n")
}

// renderCompletionDocPane renders the selected item's documentation as a titled,
// word-wrapped block below the completion list. The caller already reserves
// item rows before passing the available documentation budget.
func (m Model) renderCompletionDocPane(doc []protocol.RichLine, width int, budget int) []string {
	if budget < 2 {
		return nil
	}
	theme := m.palette()
	paneBudget := min(budget, 6)
	titleStyle := lipgloss.NewStyle().Bold(true).Foreground(theme.PopupMutedText()).Background(theme.PopupChrome()).Width(width).ColorWhitespace(true)
	bodyStyle := lipgloss.NewStyle().Foreground(theme.PopupText()).Background(theme.PopupSurface()).Width(width).ColorWhitespace(true)

	lines := []string{renderPadded(titleStyle, gap(spaceXS)+"Documentation", width)}
	textWidth := max(width-spaceXS.cols(), 1)
	base := lipgloss.NewStyle().Foreground(theme.PopupText()).Background(theme.PopupSurface())
	for _, rich := range doc {
		// Draw the whole line unclipped, then wrap it, so paragraphs keep their styles across rows.
		lineWidth := textWidth
		if rich.LineType != 6 {
			lineWidth = 0
			for _, segment := range rich.Segments {
				lineWidth += xansi.StringWidth(segment.Text)
			}
		}
		for _, line := range strings.Split(xansi.Wrap(m.renderHoverLine(rich, base, lineWidth, 0, 0), textWidth, ""), "\n") {
			if len(lines) >= paneBudget {
				return lines
			}
			lines = append(lines, renderPadded(bodyStyle, gap(spaceXS)+line, width))
		}
	}
	return lines
}

func (m Model) renderCompletionItemRow(item protocol.CompletionItem, selected bool, width int) string {
	theme := m.palette()
	rowBackground := theme.PopupSurface()
	rowForeground := theme.PopupText()
	if selected {
		rowBackground = theme.PopupSelection()
		rowForeground = theme.PopupSelectionText()
	}
	labelStyle := lipgloss.NewStyle().Foreground(rowForeground).Background(rowBackground).ColorWhitespace(true)
	if selected {
		labelStyle = labelStyle.Bold(true)
	}
	marker := " "
	if selected {
		marker = "▌"
	}
	markerStyle := lipgloss.NewStyle().Foreground(theme.Accent()).Background(rowBackground).ColorWhitespace(true)
	text := markerStyle.Render(marker) + labelStyle.Render(" "+item.Label)
	if strings.TrimSpace(item.Detail) != "" {
		text += lipgloss.NewStyle().Foreground(theme.PopupMutedText()).Background(rowBackground).ColorWhitespace(true).Render(gap(listRowTitleToMeta) + strings.TrimSpace(item.Detail))
	}
	rowStyle := lipgloss.NewStyle().Background(rowBackground).Width(width).ColorWhitespace(true)
	return renderPadded(rowStyle, text, width)
}

func (m Model) renderPicker(picker protocol.Picker, preview protocol.PickerPreview) []string {
	title := sanitizeTerminalText(picker.Title)
	suffix := ""
	if picker.LoadStatus == 1 {
		suffix = gap(spaceXL) + m.feedback.spinner() + " loading"
	} else if picker.LoadStatus == 2 && picker.LoadError != "" {
		suffix = gap(spaceXL) + sanitizeTerminalText(picker.LoadError)
	}
	if query := sanitizeTerminalText(picker.ModePrefix + picker.Query); query != "" {
		lead := title + gap(promptLabelToQuery)
		room := max(m.width-displayWidth(" "+lead+suffix), 1)
		// The prompt edits at the end in the terminal. Keep the typed end visible, even when the pattern is wider than the popup.
		if overflow := displayWidth(query) - room; overflow > 0 {
			query = ansi.TruncateLeft(query, overflow+displayWidth("…"), "…")
		}
		title = lead + query
	}
	title += suffix

	layout := m.pickerLayout(picker, preview)
	if layout.sidePreview {
		return m.renderPickerWithSidePreview(title, picker, preview, layout)
	}

	lines := m.renderPickerList(title, picker, layout.listHeight, m.width)
	if layout.hasPreview {
		lines = append(lines, m.renderPickerPreview(preview, max(layout.height-len(lines)-layout.remedy.height()-1, 1), m.width)...)
	}
	lines = m.appendPickerHelp(lines, picker, layout.remedy)
	return takeLines(m.fillPopupLines(lines, layout.height, m.width), layout.height)
}

// pickerLayout is the one row arithmetic of the picker popup. Drawing and the row fit reported to the BEAM both read it, so a page never moves by a row count the popup does not draw.
type pickerLayout struct {
	// height is every row of the popup content, including its help lines.
	height int
	// listHeight is the rows of the result list: its title, its separator, and the rows for items and section headers.
	listHeight  int
	hasPreview  bool
	sidePreview bool
	remedy      pickerRemedyPage
}

// pickerLayout sizes the popup for a model whose width is the popup's content width.
func (m Model) pickerLayout(picker protocol.Picker, preview protocol.PickerPreview) pickerLayout {
	layout := pickerLayout{height: m.pickerHeight(picker), hasPreview: preview.Visible && len(preview.Lines) > 0}
	layout.sidePreview = layout.hasPreview && m.width >= 100
	// Leave room for the title, separator, selected item and its route headers.
	index := m.effectivePickerIndex(picker)
	if remedy := selectedPickerRemedy(picker, index); remedy != "" {
		minBodyRows := 3 + pickerHeaderRows(picker.Items, index, index)
		if layout.hasPreview && !layout.sidePreview {
			// The narrow preview shares the body height with the list.
			minBodyRows = (minBodyRows-1)*2 + 1
		}
		maxRemedyRows := max(m.popoverFrame().contentHeight(m.layout.grid.Height)-minBodyRows-1, 0)
		layout.remedy = m.pickerRemedyPage(picker, index, remedy, maxRemedyRows)
		if height := layout.remedy.height(); height > 0 {
			layout.height = max(layout.height, minBodyRows+height+1)
		}
	}
	helpHeight := layout.remedy.height() + 1
	bodyHeight := layout.height - helpHeight
	if layout.sidePreview {
		layout.listHeight = max(bodyHeight, 1)
		return layout
	}
	itemBudget := max(bodyHeight-1, 1)
	if layout.hasPreview {
		itemBudget = max(itemBudget/2, 1)
	}
	layout.listHeight = itemBudget + 1
	return layout
}

// pickerHeight is the popup's rows. An empty picker grows to hold what happened and every next step, so a short terminal never hides one.
func (m Model) pickerHeight(picker protocol.Picker) int {
	height := m.maxOverlayHeight()
	if picker.Empty == nil {
		return height
	}
	need := 2 + len(emptyListHeader(*picker.Empty, m.width, m.pickerEmptyColors(), m.palette())) + len(picker.Items) + 1
	limit := max(m.layout.grid.Height-1, 4)
	if picker.ListKeys {
		// A recovery-only list has no results arriving as the user types.
		// Fit its actual rows rather than reserving a search result viewport.
		return min(need, limit)
	}
	return max(height, min(need, limit))
}

// pickerListHeaderRows is the title row, plus the separator when the list has room for it.
func pickerListHeaderRows(listHeight int) int {
	if listHeight > 2 {
		return 2
	}
	return 1
}

// pickerEmptyHeader reserves the next-step rows before drawing the explanation. A long query must not push an
// action out of reach. Drawing and the row fit use the same budget.
func (m Model) pickerEmptyHeader(picker protocol.Picker, listHeight int, width int) []string {
	return m.pickerEmptyHeaderInRows(picker, listHeight-pickerListHeaderRows(listHeight), width)
}

func (m Model) pickerEmptyHeaderInRows(picker protocol.Picker, rows int, width int) []string {
	if picker.Empty == nil {
		return nil
	}
	budget := rows - len(picker.Items)
	if budget <= 0 {
		return nil
	}
	colors, theme := m.pickerEmptyColors(), m.palette()
	header := emptyListHeader(*picker.Empty, width, colors, theme)
	if len(header) <= budget {
		return header
	}

	// Keep one line each for what happened and why. The query may be much wider than the terminal.
	empty := *picker.Empty
	room := max(width-emptyStateInset.cols()-listRowTrailingInset.cols(), 1)
	titleRoom := room
	if empty.Glyph != "" {
		titleRoom -= ansi.StringWidth(empty.Glyph) + emptyStateGlyphToTitle.cols()
	}
	empty.Title = truncateAtWord(empty.Title, max(titleRoom, 1))
	empty.Why = fitLines(empty.Why, room)
	header = emptyListHeader(empty, width, colors, theme)
	if len(header) > budget {
		header = header[emptyStateInset.rows():]
	}
	return header[:min(len(header), budget)]
}

// itemRowBudget is the rows of the list left for items and their section headers.
func (l pickerLayout) itemRowBudget() int {
	return max(l.listHeight-pickerListHeaderRows(l.listHeight), 0)
}

func (m Model) renderPickerList(title string, picker protocol.Picker, height int, width int) []string {
	theme := m.palette()
	titleStyle := lipgloss.NewStyle().Bold(true).Foreground(theme.Accent()).Background(theme.PopupChrome()).Width(width).ColorWhitespace(true)
	lines := []string{renderPadded(titleStyle, " "+title, width)}
	headerRows := pickerListHeaderRows(height)
	if headerRows == 2 {
		sepStyle := lipgloss.NewStyle().Foreground(theme.PopupBorder()).Background(theme.PopupSurface()).Width(width).ColorWhitespace(true)
		lines = append(lines, renderPadded(sepStyle, strings.Repeat("─", max(width, 1)), width))
	}
	emptyHeader := m.pickerEmptyHeader(picker, height, width)
	lines = append(lines, emptyHeader...)
	return m.appendPickerRows(lines, title, picker, max(height-headerRows-len(emptyHeader), 0), width)
}

// appendPickerRows draws the offered item window, preserving section headers and the exact activation zones.
func (m Model) appendPickerRows(lines []string, title string, picker protocol.Picker, rowBudget, width int) []string {
	height := len(lines) + rowBudget
	panelStyle := m.popupLineStyle(width)
	selected := m.effectivePickerIndex(picker)
	start, end, headers := pickerItemWindow(picker.Items, selected, rowBudget)
	activeSlot := pickerUsesActiveSlot(picker.Items)
	sectionInset := spaceXL.cols()
	if picker.Presentation == protocol.PickerSwitcher {
		sectionInset = drawerBodyInset.cols()
	}
	for index := start; index < end; index++ {
		item := picker.Items[index]
		if headers && pickerStartsSection(picker.Items, index, start) {
			lines = append(lines, m.renderPickerSectionHeader(item.Group, width, sectionInset))
		}
		if headers && pickerStartsSubgroup(picker.Items, index, start) {
			lines = append(lines, m.renderPickerSubgroupHeader(item.Subgroup, width))
		}
		var row string
		if picker.Presentation == protocol.PickerSwitcher && picker.Empty == nil {
			row = m.renderSwitcherItemRow(item, index == selected, width)
		} else {
			row = m.renderPickerItemRow(title, item, index == selected, activeSlot, picker.Empty != nil, width)
		}
		if slot := index - start; slot < len(m.zones.picker.items) && item.ActivationID != 0 {
			m.zones.picker.items[slot] = item.ActivationID
			row = m.zones.Mark(pickerPointerZone(slot), row)
		}
		lines = append(lines, row)
	}
	for len(lines) < height {
		lines = append(lines, panelStyle.Render(strings.Repeat(" ", max(width, 1))))
	}
	return lines
}

// nextStep rows are an empty picker's actions. They omit file icons and reserve a trailing column for the shortcut.
func (m Model) renderPickerItemRow(title string, item protocol.PickerItem, selected bool, activeSlot bool, nextStep bool, width int) string {
	if item.HasStatus() {
		return m.renderPickerStatusRow(item, selected, activeSlot, width)
	}
	theme := m.palette()
	marker := " "
	if selected {
		marker = "▌"
	}
	var icon uiIcon
	if !nextStep {
		icon = pickerItemIcon(title, item)
	}
	rowBackground := theme.PopupSurface()
	rowForeground := theme.PopupText()
	if selected {
		rowBackground = theme.PopupSelection()
		rowForeground = theme.PopupSelectionText()
	}
	markerText := lipgloss.NewStyle().Foreground(theme.PopupMutedText()).Background(rowBackground).ColorWhitespace(true).Render(marker)
	if selected {
		markerText = lipgloss.NewStyle().Bold(true).Foreground(theme.Accent()).Background(rowBackground).ColorWhitespace(true).Render(marker)
	}
	labelStyle := lipgloss.NewStyle().Foreground(rowForeground).Background(rowBackground).ColorWhitespace(true)
	if selected {
		labelStyle = labelStyle.Bold(true)
	}
	text := markerText + labelStyle.Render(" ")
	if item.Active {
		text += lipgloss.NewStyle().Foreground(theme.Accent()).Background(rowBackground).ColorWhitespace(true).Render(pickerActiveGlyph) + labelStyle.Render(gap(listRowGlyphToTitle))
	} else if activeSlot {
		text += labelStyle.Render(strings.Repeat(" ", pickerActiveSlotWidth))
	}
	if icon.glyph != "" {
		if icon.color != "" && !selected {
			text += lipgloss.NewStyle().Foreground(lipgloss.Color(icon.color)).Background(rowBackground).ColorWhitespace(true).Render(icon.glyph)
		} else {
			text += labelStyle.Render(icon.glyph)
		}
		text += labelStyle.Render(" ")
	}
	label, detail := item.Label, strings.TrimSpace(item.Description)
	detailGap := listRowTitleToMeta.cols()
	if nextStep {
		if key := strings.TrimSpace(item.Annotation); key != "" {
			// Match the final compositor's grapheme widths, including joined emoji.
			// The row adds one leading cell below.
			remaining := width - 1 - ansi.StringWidth(text) - listRowTrailingInset.cols() - ansi.StringWidth(key)
			detail = ""
			if remaining >= 0 {
				label = ""
				if labelWidth := remaining - detailGap; labelWidth > 0 {
					label = ansi.Truncate(item.Label, labelWidth, "…")
				}
				detail = key
				detailGap = remaining - ansi.StringWidth(label)
			}
		}
	} else if item.Description == "" {
		detail = strings.TrimSpace(item.Annotation)
	}
	text += labelStyle.Render(label)
	if detail != "" {
		text += lipgloss.NewStyle().Foreground(theme.PopupMutedText()).Background(rowBackground).ColorWhitespace(true).Render(strings.Repeat(" ", detailGap) + detail)
	}
	rowStyle := lipgloss.NewStyle().Background(rowBackground).Width(width).ColorWhitespace(true)
	return renderPadded(rowStyle, " "+text, width)
}

func (m Model) renderPickerWithSidePreview(title string, picker protocol.Picker, preview protocol.PickerPreview, layout pickerLayout) []string {
	height := layout.height
	dividerWidth := 1
	leftWidth := min(max(m.width*42/100, 36), max(m.width-20-dividerWidth, 1))
	rightWidth := max(m.width-leftWidth-dividerWidth, 1)
	bodyHeight := layout.listHeight
	left := m.renderPickerList(title, picker, bodyHeight, leftWidth)
	right := m.renderPickerPreview(preview, bodyHeight, rightWidth)
	left = m.fillPopupLines(left, bodyHeight, leftWidth)
	right = m.fillPopupLines(right, bodyHeight, rightWidth)
	lines := make([]string, 0, height)
	leftStyle := lipgloss.NewStyle().Width(leftWidth).Background(m.palette().PopupSurface()).ColorWhitespace(true)
	divider := lipgloss.NewStyle().Foreground(m.palette().PopupBorder()).Background(m.palette().PopupSurface()).Render("│")
	for i := 0; i < bodyHeight; i++ {
		lines = append(lines, lipgloss.JoinHorizontal(lipgloss.Top, leftStyle.Render(left[i]), divider, right[i]))
	}
	return m.appendPickerHelp(lines, picker, layout.remedy)
}

// pickerEmptyColors are the colour roles an empty picker's header is drawn in: the popup's.
func (m Model) pickerEmptyColors() emptyListColors {
	theme := m.palette()
	return emptyListColors{
		surface:       theme.PopupSurface(),
		text:          theme.PopupText(),
		muted:         theme.PopupMutedText(),
		accent:        theme.Accent(),
		selection:     theme.PopupSelection(),
		selectionText: theme.PopupSelectionText(),
	}
}

// renderPickerEmptyHelp names the keys of the next-step rows: the list keys while nothing can be typed, the prompt's list movement otherwise.
func (m Model) renderPickerEmptyHelp(picker protocol.Picker, width int) string {
	p := m.palette()
	// The BEAM resolves the hints from the live picker keymap, so a rebind shows here.
	hints := make([]string, 0, len(picker.Hints))
	for _, hint := range picker.Hints {
		hints = append(hints, hint.Keys+" "+hint.Word)
	}
	text := strings.Join(hints, gap(spaceXL)) + " "
	textStyle := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(p.PopupChrome()).ColorWhitespace(true)
	spacer := textStyle.Render(strings.Repeat(" ", max(width-ansi.StringWidth(text), 0)))
	rowStyle := lipgloss.NewStyle().Background(p.PopupChrome()).Width(width).ColorWhitespace(true)
	return renderPadded(rowStyle, spacer+textStyle.Render(text), width)
}

func (m Model) renderPickerHelp(picker protocol.Picker, width int) string {
	if picker.Empty != nil {
		return m.renderPickerEmptyHelp(picker, width)
	}
	p := m.palette()
	selected := 0
	if len(picker.Items) > 0 {
		selected = m.effectivePickerIndex(picker) + 1
	}
	left := fmt.Sprintf(" %d/%d", selected, len(picker.Items))
	right := strings.Join([]string{"↑↓ move", "Enter choose", "Esc close"}, gap(spaceXL))
	textStyle := lipgloss.NewStyle().Foreground(p.PopupMutedText()).Background(p.PopupChrome()).ColorWhitespace(true)
	leftText := textStyle.Render(left)
	rightText := textStyle.Render(right)
	spacer := textStyle.Render(strings.Repeat(" ", max(width-lipgloss.Width(leftText)-lipgloss.Width(rightText), 0)))
	rowStyle := lipgloss.NewStyle().Background(p.PopupChrome()).Width(width).ColorWhitespace(true)
	return renderPadded(rowStyle, leftText+spacer+rightText, width)
}

func (m Model) appendPickerHelp(lines []string, picker protocol.Picker, remedy pickerRemedyPage) []string {
	lines = append(lines, m.renderPickerRemedy(remedy)...)
	if remedy.compact {
		return lines
	}
	return append(lines, m.renderPickerHelp(picker, m.width))
}

// selectedPickerRemedy returns the selected row's description when its status chip is an error, such as
// an unavailable model route whose description carries the remedy. Otherwise it returns "".
func selectedPickerRemedy(picker protocol.Picker, index int) string {
	if index < 0 || index >= len(picker.Items) {
		return ""
	}
	item := picker.Items[index]
	if !item.HasStatus() || item.StatusTone != generated.PickerStatusToneError {
		return ""
	}
	return strings.TrimSpace(item.Description)
}

func (m Model) renderPickerPreview(preview protocol.PickerPreview, height int, width int) []string {
	theme := m.palette()
	style := m.popupLineStyle(width)
	first := 1
	if height == 1 && len(preview.Lines) == 1 {
		// A short overlay can still show a complete one-row preview.
		first = 0
	}
	limit := min(len(preview.Lines), max(height-first, 0))
	lines := make([]string, 0, height)
	if first != 0 {
		titleStyle := lipgloss.NewStyle().Bold(true).Foreground(theme.Accent()).Background(theme.PopupChrome()).Width(width).ColorWhitespace(true)
		lines = append(lines, renderPadded(titleStyle, " Preview", width))
	}
	for _, line := range preview.Lines[:limit] {
		var builder strings.Builder
		builder.WriteString(lipgloss.NewStyle().Background(theme.PopupSurface()).ColorWhitespace(true).Render(" "))
		for _, segment := range line.Segments {
			segmentStyle := lipgloss.NewStyle().Foreground(theme.PopupText()).Background(theme.PopupSurface()).ColorWhitespace(true)
			if segment.FG != 0 {
				segmentStyle = segmentStyle.Foreground(lipgloss.Color(fmt.Sprintf("#%06X", segment.FG)))
			}
			if segment.Bold {
				segmentStyle = segmentStyle.Bold(true)
			}
			builder.WriteString(segmentStyle.Render(segment.Text))
		}
		lines = append(lines, renderPadded(style, builder.String(), width))
	}
	return m.fillPopupLines(lines, height, width)
}

func (m Model) popupLineStyle(width int) lipgloss.Style {
	return lipgloss.NewStyle().Foreground(m.palette().PopupText()).Background(m.palette().PopupSurface()).Width(width).ColorWhitespace(true)
}

func (m Model) fillPopupLines(lines []string, height int, width int) []string {
	style := m.popupLineStyle(width)
	out := make([]string, 0, height)
	for _, line := range lines[:min(len(lines), height)] {
		out = append(out, renderPadded(style, line, width))
	}
	for len(out) < height {
		out = append(out, renderPadded(style, "", width))
	}
	return out
}

func renderPadded(style lipgloss.Style, value string, width int) string {
	return style.Render(fitStyledWithPad(value, width, style))
}

func fitStyledWithPad(value string, width int, padStyle lipgloss.Style) string {
	if width <= 0 {
		return ""
	}
	value = lipgloss.NewStyle().Inline(true).MaxWidth(width).Render(value)
	visible := lipgloss.Width(value)
	if visible >= width {
		return value
	}
	return value + padStyle.Render(strings.Repeat(" ", width-visible))
}
