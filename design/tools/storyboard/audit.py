"""Layout audit: measures every rendered storyboard scenario against docs/design/anatomy.md (#4036, AC 5).

Usage, from the repository root, after `renders.py render` and `renders.py render-macos`:

  python3 design/tools/storyboard/audit.py [--out DIR] [--frontends macos] [--check]

It reads the parts macOS measured in its renders (the views tagged with `anatomyPart`), and the pixel inks macOS
sampled under the text parts whose visibility a rule checks. It reads shared measurements from `docs/design_tokens.toml`,
native measurements from Swift, and the minimum row pitch from `docs/design/anatomy.md`.

It writes DIR/audit.json, one row per finding:

  {"scenario", "frontend", "theme", "size", "part", "rule", "expected", "actual", "exception"}

and exits 1 with --check when a finding has no exception. Exceptions live in test/storyboard/audit_exceptions.toml,
each with a scenario, frontend, part, rule, reason and the issue that removes it; an exception that matches nothing
fails too, so the list only shrinks.

After a filtered run (`renders.py render --only`, which writes DIR/selection.json), it audits only the selected scenarios,
compares a part's metrics only among them, and counts an exception stale only for the selected scenarios it names; its
report says which scenarios it covered. Python 3.11+, standard library only.
"""

import argparse
import json
import re
import sys
import tomllib
from collections import defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import selection  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
DEFAULT_OUT = ROOT / "_build" / "storyboard"
DESIGN_TOKENS = ROOT / "docs/design_tokens.toml"
SWIFT_TOKENS = ROOT / "macos/Sources/Views/Shared/ChromeTokens.swift"
STATUS_BAR = ROOT / "macos/Sources/Views/EditorChrome/StatusBarView.swift"
WHICH_KEY_OVERLAY = ROOT / "macos/Sources/Views/Overlays/WhichKeyOverlay.swift"
ANATOMY = ROOT / "docs/design/anatomy.md"
EXCEPTIONS = ROOT / "test/storyboard/audit_exceptions.toml"
MAC_TOLERANCE = 0.5


class Failure(Exception):
    pass


# -- the scales -------------------------------------------------------------------------------------------------


def _spacing_expr(points, source, name, default=None):
    match = re.search(rf"static let {name}: CGFloat = ([^\n]+)", source)
    if not match:
        if default is not None:
            return default
        raise Failure(f"missing static let {name} in {WHICH_KEY_OVERLAY}")
    expr = match.group(1).strip()
    if re.fullmatch(r"[\d.]+", expr):
        return float(expr)
    steps = re.findall(r"Spacing\.(\w+)", expr)
    if steps and re.fullmatch(r"(?:Spacing\.\w+\s*\+\s*)*Spacing\.\w+", expr):
        return sum(points[step] for step in steps)
    raise Failure(f"unsupported spacing expression for {name}: {expr}")


def _shared_points(metrics, name):
    group, key = name.split(".")
    if group == "type_steps":
        return next(step["points"] for step in metrics[group] if step["id"] == key)
    value = metrics[group][key]
    if isinstance(value, int):
        return value
    match value.split():
        case [ref]:
            return _shared_points(metrics, ref)
        case [left, "+", right]:
            return _shared_points(metrics, left) + _shared_points(metrics, right)
        case [left, "-", right]:
            return _shared_points(metrics, left) - _shared_points(metrics, right)
        case _:
            raise Failure(f"unsupported shared point measurement for {name}: {value}")


class Scale:
    """Every measurement the audit expects, read from shared or native token sources."""

    def __init__(self):
        shared = tomllib.loads(DESIGN_TOKENS.read_text())["chrome_metrics"]
        self.points = shared["spacing"]
        sb_source = STATUS_BAR.read_text()
        side_inset = re.search(r"static let sideInset: CGFloat = Spacing\.(\w+)", sb_source).group(1)
        self.modeline_mac_inset = self.points[side_inset]
        sb_gap = re.search(r"gap: Spacing\.(\w+)", sb_source).group(1)
        wk_source = WHICH_KEY_OVERLAY.read_text()
        wk_row_pitch = _spacing_expr(self.points, wk_source, "rowPitch")
        wk_row_spacing = _spacing_expr(self.points, wk_source, "rowSpacing", default=0.0)
        self.which_key_mac_pitch = wk_row_pitch + wk_row_spacing
        self.which_key_mac_inset = _spacing_expr(self.points, wk_source, "sideInset")
        self.which_key_mac_row_inset = _spacing_expr(self.points, wk_source, "rowInsetH", default=0.0)
        self.which_key_mac_icon_to_label = _spacing_expr(self.points, wk_source, "iconToLabelGap")
        wk_col_gap = re.search(r"columnGap: Spacing\.(\w+)", wk_source).group(1)
        self.metrics = {"whichKeyColumnGap": wk_col_gap, "modelineSegmentGap": sb_gap}
        anatomy = ANATOMY.read_text()
        self.row_pitch = float(re.search(r"every clickable row is (\d+) pt", anatomy).group(1))
        self.pane_header_height = _shared_points(shared, "pane_header.height")
        self.pane_header_inset = _shared_points(shared, "pane_header.rail_padding_h")
        swift = SWIFT_TOKENS.read_text()
        home_block = re.search(r"enum HomeMetrics \{(.*?)\n\}", swift, re.S).group(1)
        self.home_max_width = _spacing_expr(self.points, home_block, "maxWidth")
        self.home_column_gap = _spacing_expr(self.points, home_block, "columnGap")
        self.home_collapse_width = _spacing_expr(self.points, home_block, "collapseWidth")
        self.home_outer_padding_h = _spacing_expr(self.points, home_block, "outerPaddingH")
        self.home_card_header_height = _spacing_expr(self.points, home_block, "cardHeaderHeight")
        self.home_card_footer_height = _spacing_expr(self.points, home_block, "cardFooterHeight")
        self.home_chats_min_height = _spacing_expr(self.points, home_block, "chatsMinHeight")
        self.home_action_height = _spacing_expr(self.points, home_block, "actionHeight")
        self.home_dialog_max_width = _spacing_expr(self.points, home_block, "dialogMaxWidth")
        onboarding_block = re.search(r"enum OnboardingMetrics \{(.*?)\n\}", swift, re.S).group(1)
        self.onboarding_max_width = _spacing_expr(self.points, onboarding_block, "maxWidth")
        self.onboarding_collapse_width = _spacing_expr(self.points, onboarding_block, "collapseWidth")
        self.onboarding_header_height = _spacing_expr(self.points, onboarding_block, "headerHeight")
        self.onboarding_segmented_height = _spacing_expr(self.points, onboarding_block, "segmentedHeight")
        self.onboarding_button_height = _spacing_expr(self.points, onboarding_block, "buttonHeight")
        self.onboarding_secondary_button_height = _spacing_expr(self.points, onboarding_block, "secondaryButtonHeight")

    def step(self, metric):
        """The spacing step a part metric names in the Swift views (whichKeyColumnGap -> panel)."""
        if metric not in self.metrics:
            raise Failure(f"unknown spacing metric {metric}")
        return self.metrics[metric]

    def mac(self, metric):
        return self.points[self.step(metric)]


# -- findings --------------------------------------------------------------------------------------------------------


class Audit:
    def __init__(self, scale):
        self.scale = scale
        self.findings = []
        self.index = {}
        self.metrics = defaultdict(dict)

    def check(self, frame, part, rule, expected, actual, tolerance=0):
        if actual is not None and abs(actual - expected) > tolerance:
            self.flag(frame, part, rule, expected, actual)

    def flag(self, frame, part, rule, expected, actual):
        """One finding per frame, part and rule; every distinct value it measured is kept."""
        key = (frame["scenario"], frame["frontend"], frame["theme"], frame["size"], part, rule)
        finding = self.index.get(key)
        if finding is None:
            finding = {**frame, "part": part, "rule": rule, "expected": expected, "actual": [], "count": 0}
            self.index[key] = finding
            self.findings.append(finding)
        finding["count"] += 1
        if actual not in finding["actual"]:
            finding["actual"].append(actual)

    def record(self, frame, part, rule, value):
        """Remembers a measurement so the same part can be compared across scenarios."""
        key = (frame["frontend"], frame["theme"], frame["size"], part, rule)
        self.metrics[key][frame["scenario"]] = value


def by_part(parts, name):
    return [p for p in parts if p["part"] == name]


def which_key(audit, frame, parts, mac):
    if not mac:
        return
    panel = by_part(parts, "whichKey.panel")
    keys, labels = by_part(parts, "whichKey.entryKey"), by_part(parts, "whichKey.entryLabel")
    if not panel or not keys:
        return
    panel = panel[0]["frame"]
    scale = audit.scale
    tolerance = MAC_TOLERANCE
    trailing = by_part(parts, "whichKey.entryCount") + by_part(parts, "whichKey.platformKey")
    icons = by_part(parts, "whichKey.entryIcon")
    headings = by_part(parts, "whichKey.groupName")
    bands = which_key_bands(parts, keys, labels, mac)
    pitch = scale.which_key_mac_pitch
    column_gap = scale.mac("whichKeyColumnGap")
    inset = scale.which_key_mac_inset
    for column, next_column in (pair for cols in bands for pair in zip(cols, cols[1:] + [None])):
        key_edge = max(k["frame"][0] + k["frame"][2] for k, _ in column)
        label_edges = {l["frame"][0] for _, l in column}
        label_edge = min(label_edges)
        if mac:
            col_icons = []
            for k, l in column:
                k_mid = k["frame"][1] + k["frame"][3] / 2
                row_icons = [ic for ic in icons if abs((ic["frame"][1] + ic["frame"][3] / 2) - k_mid) <= 2 and ic["frame"][0] < l["frame"][0]]
                if row_icons:
                    col_icons.append(max(row_icons, key=lambda ic: ic["frame"][0]))
            if col_icons:
                icon_right = max(ic["frame"][0] + ic["frame"][2] for ic in col_icons)
                audit.check(frame, "whichKey.entry", "icon to label", scale.which_key_mac_icon_to_label, label_edge - icon_right, tolerance)
            key_rights = [k["frame"][0] + k["frame"][2] for k, _ in column]
            if max(key_rights) - min(key_rights) > tolerance:
                audit.flag(frame, "whichKey.entryKey", "one trailing edge per key column", max(key_rights), min(key_rights))
        else:
            audit.check(frame, "whichKey.entry", "key to label", key_to_label, label_edge - key_edge, tolerance)
            audit.record(frame, "whichKey.entry", "key to label", label_edge - key_edge)
        if max(label_edges) - label_edge > tolerance:
            audit.flag(frame, "whichKey.entryLabel", "one leading edge per key column", label_edge, max(label_edges))
        for (key, _), (next_key, _) in zip(column, column[1:]):
            if heading_between(headings, key, next_key):
                # The TUI and older exports can have multiple bands without recorded column frames.
                continue
            step = next_key["frame"][1] - key["frame"][1]
            audit.check(frame, "whichKey.entry", "entry pitch", pitch, step, tolerance)
            audit.record(frame, "whichKey.entry", "entry pitch", step)
        if mac:
            for key, label in column:
                if key.get("baseline") is not None and label.get("baseline") is not None:
                    audit.check(frame, "whichKey.entry", "one baseline per row", key["baseline"], label["baseline"], MAC_TOLERANCE)
                else:
                    key_mid = key["frame"][1] + key["frame"][3] / 2
                    label_mid = label["frame"][1] + label["frame"][3] / 2
                    audit.check(frame, "whichKey.entry", "row alignment", key_mid, label_mid, 1.0)
        if not mac and next_column is not None:
            col_left = min(k["frame"][0] for k, _ in column)
            next_left = min(k["frame"][0] for k, _ in next_column)
            band_top = min(k["frame"][1] for k, _ in column) - 1
            # The column ends after its longest entry (label, count, ⌘ key) or its section heading when wider.
            right = max(row_right(label, trailing, next_left, mac) for _, label in column)
            for heading in headings:
                hx, hy, hw, _ = heading["frame"]
                if col_left <= hx < next_left and hy == band_top:
                    right = max(right, hx + hw)
            audit.check(frame, "whichKey.column", "column gap", column_gap, next_left - right, tolerance)
    if mac:
        mac_cols = by_part(parts, "whichKey.column")
        if mac_cols:
            by_band = defaultdict(list)
            for col in mac_cols:
                band_y = round(col["frame"][1] * 2) / 2
                by_band[band_y].append(col["frame"])
            for band_cols in by_band.values():
                band_cols.sort(key=lambda c: c[0])
                for col_f, next_col_f in zip(band_cols, band_cols[1:]):
                    audit.check(frame, "whichKey.column", "column gap", column_gap, next_col_f[0] - (col_f[0] + col_f[2]), tolerance)
        else:
            for column, next_column in (pair for cols in bands for pair in zip(cols, cols[1:] + [None])):
                if next_column is not None:
                    next_left = min(l["frame"][0] for _, l in next_column)
                    right = max(k["frame"][0] + k["frame"][2] for k, _ in column)
                    audit.check(frame, "whichKey.column", "column gap", column_gap, next_left - right, tolerance)
    if mac:
        mac_cols = by_part(parts, "whichKey.column")
        if mac_cols:
            first = min(c["frame"][0] for c in mac_cols)
        else:
            leading_candidates = [ic["frame"][0] for ic in icons] or [l["frame"][0] for cols in bands if cols for _, l in cols[0]]
            first = min(leading_candidates) - scale.which_key_mac_row_inset
        audit.check(frame, "whichKey.panel", "inset", inset, first - panel[0], tolerance)
    else:
        first = min(k["frame"][0] for cols in bands if cols for k, _ in cols[0])
        audit.check(frame, "whichKey.panel", "inset", inset, first - panel[0] - 1, tolerance)
    for part in keys + labels + trailing + icons:
        x, y, w, h = part["frame"]
        if x < panel[0] or y < panel[1] or x + w > panel[0] + panel[2] or y + h > panel[1] + panel[3]:
            audit.flag(frame, part["part"], "nothing clips", "inside the panel", part["frame"])
    for label in labels:
        if label.get("truncated") and not label.get("ellipsis"):
            audit.flag(frame, "whichKey.entryLabel", "truncates with …", label.get("text", ""), "cut without …")


def row_right(label, trailing, before, mac):
    """The right edge of an entry: its label, or the count or ⌘ key after it on the same row, before the next column."""
    x, y, w, h = label["frame"]
    y_mid = y + h / 2
    right = x + w
    for part in trailing:
        px, py, pw, ph = part["frame"]
        same_y = abs((py + ph / 2) - y_mid) <= 2 if mac else py == y
        if same_y and right <= px < before:
            right = max(right, px + pw)
    return right


def heading_between(headings, key, next_key):
    """Whether a group name sits between two entries of one column, which starts a new band of columns."""
    top, bottom = key["frame"][1], next_key["frame"][1]
    left = key["frame"][0]
    return any(top < h["frame"][1] < bottom and h["frame"][0] <= left + key["frame"][2] for h in headings)


def which_key_bands(parts, keys, labels, mac):
    """Native column frames (macOS) or group headings (TUI) identify each band and column."""
    columns = by_part(parts, "whichKey.column") if mac else []
    if mac and columns:
        by_band = defaultdict(list)
        for col in columns:
            by_band[round(col["frame"][1] * 2) / 2].append(col["frame"])
        bands = []
        for band_y in sorted(by_band):
            band = []
            for cx, cy, cw, ch in sorted(by_band[band_y], key=lambda c: c[0]):
                col_keys = [k for k in keys if cx - 1 <= k["frame"][0] <= cx + cw + 1 and cy - 1 <= k["frame"][1] <= cy + ch + 1]
                col_labels = [l for l in labels if cx - 1 <= l["frame"][0] <= cx + cw + 1 and cy - 1 <= l["frame"][1] <= cy + ch + 1]
                pairs = _pair_entries(col_keys, col_labels, mac=True)
                if pairs:
                    band.append(sorted(pairs, key=lambda e: e[0]["frame"][1]))
            if band:
                bands.append(band)
        return bands

    headings = by_part(parts, "whichKey.groupName") if not mac else []
    tops = sorted({h["frame"][1] for h in headings})
    if len(tops) <= 1:
        return [cluster_columns(keys, labels, mac)]

    # All columns in a band are top-aligned. Partition the text by the next band's top, not by horizontal overlap.
    bounds = [float("-inf"), *tops[1:], float("inf")]
    return [
        cluster_columns(
            [key for key in keys if top <= key["frame"][1] < bottom],
            [label for label in labels if top <= label["frame"][1] < bottom],
            mac,
        )
        for top, bottom in zip(bounds, bounds[1:])
    ]


def _pair_entries(keys, labels, mac):
    entries = []
    for key in keys:
        k_mid = key["frame"][1] + key["frame"][3] / 2
        same_row = [
            l for l in labels
            if (abs((l["frame"][1] + l["frame"][3] / 2) - k_mid) <= 2 if mac else l["frame"][1] == key["frame"][1])
            and (l["frame"][0] < key["frame"][0] if mac else l["frame"][0] > key["frame"][0])
        ]
        if same_row:
            matched = max(same_row, key=lambda l: l["frame"][0]) if mac else min(same_row, key=lambda l: l["frame"][0])
            entries.append((key, matched))
    return entries


def cluster_columns(keys, labels, mac):
    entries = _pair_entries(keys, labels, mac)
    entries.sort(key=lambda e: e[1]["frame"][0])
    groups = []
    for entry in entries:
        if mac:
            if groups and entry[1]["frame"][0] < max(k["frame"][0] + k["frame"][2] for k, _ in groups[-1]):
                groups[-1].append(entry)
            else:
                groups.append([entry])
        else:
            # A new column starts where a label's leading edge is past the previous column's widest label.
            if groups and entry[0]["frame"][0] < max(l["frame"][0] + l["frame"][2] for _, l in groups[-1]):
                groups[-1].append(entry)
            else:
                groups.append([entry])
    return [sorted(group, key=lambda e: e[0]["frame"][1]) for group in groups]


def modeline(audit, frame, parts, mac):
    if not mac:
        return
    bar = by_part(parts, "modeline")
    segments = sorted(by_part(parts, "modeline.segment"), key=lambda p: p["frame"][0])
    controls = by_part(parts, "modeline.control")
    if not bar or not segments:
        return
    bar = bar[0]["frame"]
    scale = audit.scale
    tolerance = MAC_TOLERANCE
    inset = scale.modeline_mac_inset
    gap = scale.mac("modelineSegmentGap")
    leading = min(p["frame"][0] for p in segments + controls)
    audit.check(frame, "modeline", "leading inset", inset, leading - bar[0], tolerance)
    left = [s for s in segments if s["frame"][0] < bar[0] + bar[2] / 2]
    for this, following in zip(left, left[1:]):
        step = following["frame"][0] - (this["frame"][0] + this["frame"][2])
        audit.check(frame, "modeline.segment", "gap between segments", gap, step, tolerance)
    if mac:
        audit.record(frame, "modeline", "height", bar[3])
        for target in [{"frame": bar, "part": "modeline"}] + controls:
            if target["frame"][3] < scale.row_pitch:
                audit.flag(frame, target["part"], "hit target at least one row pitch", scale.row_pitch, target["frame"][3])
    for segment in segments:
        x, y, w, h = segment["frame"]
        if x < bar[0] or x + w > bar[0] + bar[2] + tolerance:
            audit.flag(frame, "modeline.segment", "nothing clips", "inside the modeline", segment["frame"])


def queue_header(audit, frame, parts, mac):
    titles = by_part(parts, "queue.title")
    summaries = by_part(parts, "queue.summary")
    if frame["scenario"] == "minga.queue" or (frame["scenario"] == "minga.queue.empty" and not mac):
        for name, found in [("queue.title", titles), ("queue.summary", summaries)]:
            if not found:
                audit.flag(frame, name, "part tagged", "shown in the focused queue header", "none")
    if not titles or not summaries or titles[0].get("missing") or summaries[0].get("missing"):
        return
    title = titles[0]["frame"]
    summary = summaries[0]["frame"]
    tolerance = MAC_TOLERANCE if mac else 0
    if title[0] + title[2] > summary[0] + tolerance:
        audit.flag(frame, "queue.summary", "header order", "after the title", summary)
    if title[1] >= summary[1] + summary[3] or summary[1] >= title[1] + title[3]:
        audit.flag(frame, "queue.summary", "header line", "on the title's row", summary)


def fold_summary(audit, frame, parts, samples, mac):
    """A closed fold's capsule, closer and count: the capsule found, then on its row what its kind of fold puts after it,
    and the capsule in its row.

    A window fold's header keeps its closing word after the capsule when the fold has one and draws no count, because
    its line and the line numbers already say what it hides, so its capsule is followed by the closer or by nothing. A
    decoration fold's row has no other text, so its capsule (tagged `fold: decoration`) is followed by the count. A frame
    shows a fold header row when it tags a capsule, a closer or a count. A frame with none is not judged here, so the
    rule is inert until a built scenario shows a fold.

    A tail cut by the pane edge is not found in the TUI cells, so it is a missing part. macOS reports frames already
    clipped to the pane, so it has no clip rule here. On macOS the capsule and the count must each show sampled ink."""
    capsules = sorted(by_part(parts, "editor.foldCapsule"), key=lambda p: (p["frame"][1], p["frame"][0]))
    closers = by_part(parts, "editor.foldCloser")
    counts = by_part(parts, "editor.foldCount")
    if (counts or closers) and not capsules:
        audit.flag(frame, "editor.foldCapsule", "part tagged", "shown on a closed fold's header", "none")
    tolerance = MAC_TOLERANCE if mac else 0
    for capsule in capsules:
        if capsule.get("missing"):
            continue
        x, y, w, h = capsule["frame"]

        def after(group):
            row = [c for c in group if not c.get("missing") and c["frame"][1] < y + h and y < c["frame"][1] + c["frame"][3]]
            return sorted((c for c in row if c["frame"][0] >= x + w - tolerance), key=lambda c: c["frame"][0])

        closer, count = after(closers), after(counts)
        if capsule.get("fold") == "decoration":
            if not count:
                audit.flag(frame, "editor.foldCount", "after a decoration fold's capsule", "the hidden-line count",
                           capsule["frame"])
                continue
        elif count:
            audit.flag(frame, "editor.foldCount", "on a window fold", "none: the capsule or the closer ends the row",
                       count[0]["frame"])
        if not closer and not count:
            continue
        nearest = min(closer[:1] + count[:1], key=lambda c: c["frame"][0])["frame"]
        if mac and (y < nearest[1] - tolerance or y + h > nearest[1] + nearest[3] + tolerance):
            audit.flag(frame, "editor.foldCapsule", "within its row", nearest, capsule["frame"])
    if mac:
        measured = {(s["part"], s["text"]) for s in samples if s.get("inks")}
        for part in capsules + counts:
            if part.get("text") and (part["part"], part["text"]) not in measured:
                audit.flag(frame, part["part"], "pixels sampled", "visible ink", part["text"])


ACT_MENU_SCENARIOS = {"minga.act_menu", "minga.act_menu.filtered", "minga.act_menu.selection"}


def act_menu(audit, frame, parts, samples, mac):
    panels = by_part(parts, "actMenu.panel")
    if not panels and frame["scenario"] not in ACT_MENU_SCENARIOS:
        return
    if len(panels) != 1 or not all(value > 0 for value in panels[0]["frame"][2:]):
        audit.flag(frame, "actMenu.panel", "panel measured", "one visible menu", len(panels))
        return
    if not mac:
        return

    for name in ("actMenu.title", "actMenu.filter", "actMenu.label"):
        if not by_part(parts, name):
            audit.flag(frame, name, "part located", "visible menu text", "none")
    measured = {(s["part"], s["text"]) for s in samples if s.get("inks")}
    for part in parts:
        name, text = part["part"], part.get("text")
        if name.startswith("actMenu.") and text and (name, text) not in measured:
            audit.flag(frame, name, "pixels sampled", "visible text ink", text)

    if frame["scenario"] in ACT_MENU_SCENARIOS - {"minga.act_menu.filtered"}:
        decisions = [p["frame"] for p in by_part(parts, "actMenu.decision")]
        if len(decisions) != 2 or any(abs(a - b) > MAC_TOLERANCE
                                       for a, b in zip(decisions[0][1:], decisions[1][1:])):
            audit.flag(frame, "actMenu.decision", "aligned decisions", "two equal boxes on the same top edge", decisions)


def pane_headers(audit, frame, parts, mac):
    """Shared 32 pt split pane header rail: fixed height, shared leading inset, non-overlapping body (#5571)."""
    if not mac:
        return
    headers = [p for p in by_part(parts, "pane.header") if not p.get("missing")]
    if not headers:
        return
    scale = audit.scale
    icons = [p for p in by_part(parts, "pane.header.icon") if not p.get("missing")]
    conv_panes = [p for p in by_part(parts, "conversation.pane") if not p.get("missing")]
    for header in headers:
        hx, hy, hw, hh = header["frame"]
        audit.check(frame, "pane.header", "rail height", scale.pane_header_height, hh, MAC_TOLERANCE)
        audit.record(frame, "pane.header", "height", hh)
        in_header = [
            icon for icon in icons
            if hx - MAC_TOLERANCE <= icon["frame"][0] <= hx + hw
            and hy - MAC_TOLERANCE <= icon["frame"][1] <= hy + hh
        ]
        if in_header:
            icon = min(in_header, key=lambda p: p["frame"][0])
            audit.check(frame, "pane.header.icon", "shared leading inset", scale.pane_header_inset, icon["frame"][0] - hx, MAC_TOLERANCE)
        for cp in conv_panes:
            cx, cy, cw, ch = cp["frame"]
            overlaps_x = cx < hx + hw - MAC_TOLERANCE and hx < cx + cw - MAC_TOLERANCE
            overlaps_y = cy < hy + hh - MAC_TOLERANCE and hy < cy + ch - MAC_TOLERANCE
            if overlaps_x and overlaps_y:
                audit.flag(frame, "pane.header", "non-overlapping body", f"body starts at >= {hy + hh}", cp["frame"])


def _home_is_stacked(audit, frame, parts, scale):
    """Whether Home is in stacked layout: explicit `home.pane` mode (safe across half-pt rounding), else pane/card width."""
    panes = [p for p in by_part(parts, "home.pane") if not p.get("missing")]
    if panes:
        pane = panes[0]
        pane_width = pane["frame"][2]
        mode = pane.get("text")
        if mode in ("stacked", "twoColumn"):
            is_stacked = mode == "stacked"
            # Half-point rounding can map < 840 up to 840.0, never >= 840.5, and >= 840 never <= 839.5.
            if is_stacked and pane_width >= scale.home_collapse_width + MAC_TOLERANCE:
                audit.flag(frame, "home.pane", "layout mode", "twoColumn", mode)
            elif not is_stacked and pane_width <= scale.home_collapse_width - MAC_TOLERANCE:
                audit.flag(frame, "home.pane", "layout mode", "stacked", mode)
            return is_stacked
        return pane_width < scale.home_collapse_width

    left_cards = [
        p for p in by_part(parts, "home.composer") + by_part(parts, "home.primaryCard")
        if not p.get("missing")
    ]
    chats_cards = [p for p in by_part(parts, "home.chatsCard") if not p.get("missing")]
    if left_cards and chats_cards:
        left = left_cards[0]["frame"]
        chats = chats_cards[0]["frame"]
        if chats[0] >= left[0] + left[2] - MAC_TOLERANCE and chats[1] < left[1] + left[3] - MAC_TOLERANCE:
            content_width = (chats[0] + chats[2]) - left[0]
            return content_width + 2 * scale.home_outer_padding_h < scale.home_collapse_width
        if chats[1] >= left[1] + left[3] - MAC_TOLERANCE:
            content_width = max(left[2], chats[2])
            return content_width + 2 * scale.home_outer_padding_h < scale.home_collapse_width

    return int(str(frame["size"]).split("x")[0]) < scale.home_collapse_width


def home(audit, frame, parts, mac):
    """Home (*home*) and window-level New project dialog metrics (docs/design/anatomy.md)."""
    if not mac:
        return
    scale = audit.scale
    left_cards = [
        p for p in by_part(parts, "home.composer") + by_part(parts, "home.primaryCard")
        if not p.get("missing")
    ]
    chats_cards = [p for p in by_part(parts, "home.chatsCard") if not p.get("missing")]
    if _home_is_stacked(audit, frame, parts, scale):
        for card in chats_cards:
            if left_cards:
                bottom_y = max(p["frame"][1] + p["frame"][3] for p in left_cards)
                if card["frame"][1] + MAC_TOLERANCE < bottom_y:
                    audit.flag(frame, "home.chatsCard", "stacked below", f">= {bottom_y}", card["frame"][1])
    else:
        for card in chats_cards:
            _, _, _, ch = card["frame"]
            if ch + MAC_TOLERANCE < scale.home_chats_min_height:
                audit.flag(frame, "home.chatsCard", "min height", f">= {scale.home_chats_min_height}", ch)
            if left_cards:
                left = left_cards[0]["frame"]
                audit.check(
                    frame,
                    "home.chatsCard",
                    "column gap",
                    scale.home_column_gap,
                    card["frame"][0] - (left[0] + left[2]),
                    MAC_TOLERANCE,
                )
    for footer in [p for p in by_part(parts, "home.chatsFooter") if not p.get("missing")]:
        fx, fy, fw, fh = footer["frame"]
        audit.check(frame, "home.chatsFooter", "footer height", scale.home_card_footer_height, fh, MAC_TOLERANCE)
        for all_sess in [p for p in by_part(parts, "home.allSessions") if not p.get("missing")]:
            ax, ay, aw, ah = all_sess["frame"]
            if ax < fx - MAC_TOLERANCE or ax + aw > fx + fw + MAC_TOLERANCE or ay < fy - MAC_TOLERANCE or ay + ah > fy + fh + MAC_TOLERANCE:
                audit.flag(frame, "home.allSessions", "inside footer", footer["frame"], all_sess["frame"])
    for header in [p for p in by_part(parts, "home.chatsHeader") if not p.get("missing")]:
        audit.check(frame, "home.chatsHeader", "header height", scale.home_card_header_height, header["frame"][3], MAC_TOLERANCE)
    for btn in [p for p in by_part(parts, "home.quickAction") if not p.get("missing")]:
        audit.check(frame, "home.quickAction", "button height", scale.home_action_height, btn["frame"][3], MAC_TOLERANCE)
    for btn in [p for p in by_part(parts, "home.reviewButton") if not p.get("missing")]:
        audit.check(frame, "home.reviewButton", "button height", scale.home_action_height, btn["frame"][3], MAC_TOLERANCE)
    strips = [p for p in by_part(parts, "home.quickActions") if not p.get("missing")]
    actions = [p for p in by_part(parts, "home.quickAction") if not p.get("missing")]
    for strip in strips:
        sx, sy, sw, sh = strip["frame"]
        for btn in actions:
            bx, by, bw, bh = btn["frame"]
            if bx < sx - MAC_TOLERANCE or bx + bw > sx + sw + MAC_TOLERANCE:
                audit.flag(frame, "home.quickAction", "no horizontal clipping", strip["frame"], btn["frame"])
    dialogs = [p for p in by_part(parts, "newProject.dialog") if not p.get("missing")]
    for dialog in dialogs:
        dx, dy, dw, dh = dialog["frame"]
        if dw > scale.home_dialog_max_width + MAC_TOLERANCE:
            audit.flag(frame, "newProject.dialog", "max width", f"<= {scale.home_dialog_max_width}", dw)
        for part_name in ("newProject.submit", "newProject.cancel"):
            for item in [p for p in by_part(parts, part_name) if not p.get("missing")]:
                ix, iy, iw, ih = item["frame"]
                if ix < dx - MAC_TOLERANCE or ix + iw > dx + dw + MAC_TOLERANCE or iy < dy - MAC_TOLERANCE or iy + ih > dy + dh + MAC_TOLERANCE:
                    audit.flag(frame, part_name, "inside dialog", dialog["frame"], item["frame"])


def onboarding(audit, frame, parts, mac):
    """Servus. onboarding wizard metrics (docs/design/anatomy.md)."""
    if not mac:
        return
    shells = [p for p in by_part(parts, "onboarding.shell") if not p.get("missing")]
    if not shells:
        return
    scale = audit.scale
    pane_width = int(str(frame["size"]).split("x")[0])
    is_narrow = pane_width < scale.onboarding_collapse_width

    for header in [p for p in by_part(parts, "onboarding.previewHeader") if not p.get("missing")]:
        audit.check(frame, "onboarding.previewHeader", "header height", scale.onboarding_header_height, header["frame"][3], MAC_TOLERANCE)
    for header in [p for p in by_part(parts, "onboarding.sampleHeader") if not p.get("missing")]:
        audit.check(frame, "onboarding.sampleHeader", "header height", scale.onboarding_header_height, header["frame"][3], MAC_TOLERANCE)
    for stepper in [p for p in by_part(parts, "onboarding.fontStepper") if not p.get("missing")]:
        audit.check(frame, "onboarding.fontStepper", "segmented height", scale.onboarding_segmented_height, stepper["frame"][3], MAC_TOLERANCE)
    for btn in [p for p in by_part(parts, "onboarding.next") if not p.get("missing")]:
        audit.check(frame, "onboarding.next", "button height", scale.onboarding_button_height, btn["frame"][3], MAC_TOLERANCE)
    for btn in [p for p in by_part(parts, "onboarding.back") if not p.get("missing")]:
        audit.check(frame, "onboarding.back", "button height", scale.onboarding_secondary_button_height, btn["frame"][3], MAC_TOLERANCE)

    bodies = [p for p in by_part(parts, "onboarding.body") if not p.get("missing")]
    footers = [p for p in by_part(parts, "onboarding.footer") if not p.get("missing")]
    for body in bodies:
        _, by, _, bh = body["frame"]
        for footer in footers:
            _, fy, _, _ = footer["frame"]
            if by + bh > fy + MAC_TOLERANCE:
                audit.flag(frame, "onboarding.footer", "zero body overlap", f"body maxY <= {fy}", by + bh)

    subtitles = [p for p in by_part(parts, "onboarding.subtitle") if not p.get("missing")]
    if is_narrow and subtitles:
        audit.flag(frame, "onboarding.subtitle", "hidden when narrow", f"hidden below {scale.onboarding_collapse_width}", "visible")

    for form_name, preview_name in (
        ("onboarding.keysForm", "onboarding.keysPreview"),
        ("onboarding.appearanceForm", "onboarding.appearancePreview"),
        ("onboarding.aiForm", "onboarding.aiPreview"),
        ("onboarding.integrationsForm", "onboarding.integrationsPreview"),
    ):
        forms = [p for p in by_part(parts, form_name) if not p.get("missing")]
        previews = [p for p in by_part(parts, preview_name) if not p.get("missing")]
        for form in forms:
            fx, fy, fw, fh = form["frame"]
            for preview in previews:
                px, py, _, _ = preview["frame"]
                if is_narrow:
                    if py + MAC_TOLERANCE < fy + fh:
                        audit.flag(frame, preview_name, "stacked below form", f"preview minY >= {fy + fh}", py)
                else:
                    if px + MAC_TOLERANCE < fx + fw:
                        audit.flag(frame, preview_name, "beside form", f"preview minX >= {fx + fw}", px)


def same_component(audit):
    for (frontend, theme, size, part, rule), values in audit.metrics.items():
        if len(set(values.values())) > 1:
            for scenario, value in sorted(values.items()):
                audit.flag({"scenario": scenario, "frontend": frontend, "theme": theme, "size": size}, part,
                           f"same metrics everywhere ({rule})", sorted(set(values.values())), value)


# -- driver ------------------------------------------------------------------------------------------------------


def load_exceptions():
    if not EXCEPTIONS.is_file():
        return []
    exceptions = tomllib.loads(EXCEPTIONS.read_text()).get("exception", [])
    for exception in exceptions:
        missing = [key for key in ("scenario", "frontend", "part", "rule", "reason", "issue") if not exception.get(key)]
        if missing:
            raise Failure(f"an audit exception needs {', '.join(missing)}: {exception}")
    return exceptions


def listed(value):
    return value if isinstance(value, list) else [value]


def matches(exception, finding):
    """An exception names its scenarios (one id, a list, or "*"), frontend, part and rule, and optionally a theme."""
    for key in ("scenario", "frontend", "part", "rule", "theme"):
        wanted = exception.get(key, "*")
        if wanted == "*":
            continue
        if finding[key] not in listed(wanted):
            return False
    return True


def stale_entries(exceptions, used, frontends, quarantine_native_tooltip=False, chosen=None):
    """Each listed scenario of an exception that excused nothing, so a partial fix shrinks the list.

    An exception for a frontend this run did not audit (macOS skipped because none of its inputs changed) is not stale,
    and neither is one for a scenario a filtered run did not select."""
    stale = []
    for index, exception in enumerate(exceptions):
        if exception["frontend"] not in list(frontends) + ["*"]:
            continue
        hits = used.get(index, [])
        scenarios = [] if exception["scenario"] == "*" else listed(exception["scenario"])
        if quarantine_native_tooltip and exception["frontend"] == "macos":
            scenarios = [s for s in scenarios if s != "chrome.tooltip"]
        scenarios = [s for s in scenarios if selection.selected(chosen, s)]
        unused = [s for s in scenarios if not any(f["scenario"] == s for f in hits)]
        if exception["scenario"] == "*" and not hits and chosen is None:
            unused = ["*"]
        if unused:
            stale.append({**exception, "unused_scenarios": unused})
    return stale


def run_audit(out, frontends, chosen=None):
    scale = Scale()
    audit = Audit(scale)
    manifest = json.loads((out / "manifest.json").read_text())
    renders = out / "renders"
    for scenario in manifest["scenarios"]:
        if scenario["status"] != "built" or not selection.selected(chosen, scenario["id"]):
            continue
        sid = scenario["id"]
        exports = sorted((renders / sid).glob("macos-*.json"))
        for path in exports:
            export = json.loads(path.read_text())
            frontend = export["frontend"]
            if frontend not in frontends:
                continue
            frame = {"scenario": sid, "frontend": frontend, "theme": export["theme"], "size": export["size"]}
            parts = export.get("parts", [])
            mac = frontend == "macos"
            for part in parts:
                if part.get("missing"):
                    audit.flag(frame, part["part"], "part located", "located in the frame", part.get("text", ""))
            which_key(audit, frame, parts, mac)
            modeline(audit, frame, parts, mac)
            queue_header(audit, frame, parts, mac)
            pane_headers(audit, frame, parts, mac)
            home(audit, frame, parts, mac)
            onboarding(audit, frame, parts, mac)
            act_menu(audit, frame, parts, export.get("samples", []), mac)
            fold_summary(audit, frame, parts, export.get("samples", []), mac)
    same_component(audit)
    return audit.findings


def evaluate(out, frontends, quarantine_native_tooltip=False):
    """Runs the audit and applies the exceptions: every finding with its exception or None, and the stale exceptions."""
    chosen = selection.load(out)
    findings = run_audit(out, frontends, chosen)
    exceptions = load_exceptions()
    used = defaultdict(list)
    for finding in findings:
        finding["exception"] = None
        for index, exception in enumerate(exceptions):
            if matches(exception, finding):
                finding["exception"] = f"#{exception['issue']}: {exception['reason']}"
                used[index].append(finding)
                break
    return findings, stale_entries(exceptions, used, frontends, quarantine_native_tooltip, chosen)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT)
    parser.add_argument("--frontends", default="macos")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--quarantine-native-tooltip", action="store_true", help="do not require macOS chrome.tooltip exception hits pending #4614")
    args = parser.parse_args(argv)
    out = args.out.resolve()
    try:
        findings, stale = evaluate(out, args.frontends.split(","), args.quarantine_native_tooltip)
    except Failure as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    (out / "audit.json").write_text(json.dumps({"findings": findings, "stale_exceptions": stale}, indent=2) + "\n")
    open_findings = [f for f in findings if f["exception"] is None]
    lines = [f"## Layout audit", "", f"{len(findings)} findings, {len(open_findings)} without an exception, "
             f"{len(stale)} stale exceptions (rules: docs/design/anatomy.md, \"The layout audit\").", ""]
    manifest = json.loads((out / "manifest.json").read_text())
    coverage = selection.note(selection.load(out), {s["id"] for s in manifest["scenarios"] if s["status"] == "built"})
    if coverage:
        lines[2:2] = [coverage, ""]
    for finding in open_findings:
        lines.append(f"- `{finding['scenario']}` {finding['frontend']} {finding['theme']} {finding['size']} "
                     f"{finding['part']}: {finding['rule']}: expected {finding['expected']}, got {finding['actual']}")
    for exception in stale:
        lines.append(f"- stale exception #{exception['issue']} {exception['frontend']} {exception['part']} "
                     f"{exception['rule']}: remove scenarios {exception['unused_scenarios']} (all of them: remove the entry)")
    summary = "\n".join(lines) + "\n"
    (out / "audit.md").write_text(summary)
    print(summary)
    return 1 if args.check and (open_findings or stale) else 0


if __name__ == "__main__":
    sys.exit(main())
