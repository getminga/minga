"""Batch 11: populated Diagnostics drawer (code.diagnostics.list, #5527).

Writes one paired macOS + TUI board:
  - Batch11_code_diagnostics_list.dc.html: Diagnostics drawer (SPC c x) with errors, warnings, info, a long message, and a list taller than the drawer.
"""
import os as _os

TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
import os

S = TOOLS
src = open(S + "/batch1/b1.py").read()
head = src[: src.index("# ===== 1.")]
os.environ.setdefault("OUT_DIR", S + "/batch11/out")
exec(head)
OUT = os.environ["OUT_DIR"]
os.makedirs(OUT, exist_ok=True)


def diag_modeline():
    err = f'<span style="color:{R};font-weight:700">E 1</span> <span style="color:{A};font-weight:700">W 2</span>'
    return modeline(
        mode="NORMAL",
        file="project_search.ex",
        minga=None,
        right=f"{err} &nbsp; Elixir",
        pos="296:16",
    )


def sev_svg(sev, col):
    if sev == "E":
        return f'<svg width="14" height="14" viewBox="0 0 16 16" style="flex:none"><polygon points="5,1 11,1 15,5 15,11 11,15 5,15 1,11 1,5" fill="{col}"/><path d="M5.5 5.5 L10.5 10.5 M10.5 5.5 L5.5 10.5" stroke="#1e1f24" stroke-width="1.6" stroke-linecap="round"/></svg>'
    if sev == "W":
        return f'<svg width="14" height="14" viewBox="0 0 16 16" style="flex:none"><path d="M8 1.5 L14.8 13.5 L1.2 13.5 Z" fill="{col}"/><path d="M8 6 L8 9.6" stroke="#1e1f24" stroke-width="1.6" stroke-linecap="round"/><circle cx="8" cy="11.6" r="0.9" fill="#1e1f24"/></svg>'
    return f'<svg width="14" height="14" viewBox="0 0 16 16" style="flex:none"><circle cx="8" cy="8" r="6.3" fill="none" stroke="{col}" stroke-width="1.4"/><path d="M8 7 L8 11.2" stroke="{col}" stroke-width="1.5" stroke-linecap="round"/><circle cx="8" cy="4.8" r="0.9" fill="{col}"/></svg>'


def diag_pill(key, label):
    return f'<span style="display:inline-flex;align-items:center;gap:6px;height:24px;padding:0 11px;border-radius:12px;background:rgba(236,235,232,0.08);font-size:12px"><span style="font-family:ui-monospace,\'SF Mono\',Menlo,monospace;font-weight:600;color:#6cb8f5">{H.escape(key)}</span><span style="color:#ecebe8">{H.escape(label)}</span></span>'


def diag_row(sev, msg, loc, producer="Expert", selected=False):
    col = {"E": R, "W": A, "I": "#8f8d88"}[sev]
    if sev == "E":
        tint = "rgba(229,112,122,0.12)"
    elif sev == "W":
        tint = "rgba(242,181,68,0.12)"
    else:
        tint = "rgba(236,235,232,0.035)"
    sel = "rgba(44,62,87,0.45)" if selected else "transparent"
    edge = f'<span style="position:absolute;left:0;top:0;bottom:0;width:3px;background:{col}"></span>' if (sev in ("E", "W") or selected) else ""
    chip = f'<span style="font-size:11px;padding:2px 7px;border-radius:4px;background:rgba(236,235,232,0.08);color:#a5a39e">{H.escape(producer)}</span>' if producer else ""
    return f'''<div style="position:relative;min-height:32px;display:flex;align-items:center;gap:12px;padding:6px 16px;background:linear-gradient({sel},{sel}),{tint}">
  {edge}
  {sev_svg(sev, col)}
  <span style="flex:1;min-width:0;color:#ecebe8;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{H.escape(msg)}</span>
  <span style="flex:none;margin-left:16px;display:inline-flex;align-items:center;gap:12px;color:#a5a39e;font-size:12px;font-variant-numeric:tabular-nums;white-space:nowrap">{chip}<span style="min-width:44px;text-align:right">{H.escape(loc)}</span></span>
</div>'''


ROWS = [
    ("W", "This diagnostic message is intentionally long to verify that the drawer ellipsizes the message cleanly before the line, column, and language server label without clipping or overlapping adjacent text, even at wide desktop window widths", "123:8"),
    ("E", "undefined function rg_coverage/4 (expected Ledger.Search.ProjectSearch to define such a function)", "126:33"),
    ("W", "the result of calling search_with_grep/3 may omit ignored files", "137:19"),
    ("I", "Consider extracting rg_coverage/4 into a dedicated flag parser module", "146:24"),
    ("W", 'variable "hidden?" is shadowed by a later clause', "151:29"),
    ("E", "pattern match can never succeed for non-list submatches", "252:11"),
    ("W", "Function parse_grep_line/1 has no @doc since attribute", "287:7"),
    ("E", "The pattern %{col: 0} can never match the type %{col: pos_integer()}", "296:16"),
    ("W", 'variable "flags" is unused (if the variable is not meant to be used, prefix it with an underscore)', "315:42"),
    ("I", "Say how long the scan ran before it timed out", "381:18"),
]


def gen_diagnostics_list():
    body = '<div style="display:flex;flex-direction:column;gap:2px;padding:6px 0">' + "".join(
        diag_row(sev, msg, loc, selected=(i == 0)) for i, (sev, msg, loc) in enumerate(ROWS[:6])
    ) + "</div>"
    hints = '<div style="display:flex;align-items:center;gap:10px">' + "".join([
        diag_pill("j/k", "move"),
        diag_pill("↩", "open"),
        diag_pill("q", "close"),
    ]) + "</div>"
    drw = f'''<div style="flex:none;height:248px;background:#1e1f24;border-top:1px solid #5b9bd5;display:flex;flex-direction:column">
  <div style="height:42px;flex:none;display:flex;align-items:center;gap:10px;padding:0 16px;background:rgba(236,235,232,0.045)">
    <span style="font-size:13px;font-weight:600;color:#ecebe8">Diagnostics</span>
    <span style="flex:1"></span>
    {hints}
  </div>
  <div style="flex:1;min-height:0;overflow:hidden">{body}</div>
</div>'''
    mac = macwin(
        editor_area(code(6, dim=True)) + drw + diag_modeline(),
        title="project_search.ex",
        path="lib/ledger/search",
        h=430,
    )

    g = G.Grid(128, 20)
    tcode(g, 19, dim=True)
    d = G.Grid(118, 9, bg=G.SURF)
    d.box(
        0,
        0,
        9,
        118,
        G.FOCUS,
        G.SURF,
        title=[("Diagnostics", G.TXT, "b")],
        bottom=[("j/k", G.TXT), (" move  ", G.DIM), ("↩", G.TXT), (" open  ", G.DIM), ("q", G.TXT), (" close", G.DIM)],
    )
    visible = ROWS[:7]
    for idx, (sev, msg, loc) in enumerate(visible):
        ry = 1 + idx
        sel = idx == 0
        bg = "#1e1f24" if sel else G.SURF
        scol = {"E": G.RED, "W": G.AMBER, "I": G.DIM}[sev]
        if sel:
            d.bgrow(ry, 1, 116, bg)
            d.put(ry, 1, "▌", scol, bg)
        else:
            d.put(ry, 1, " ", G.TXT, bg)
        d.put(ry, 2, sev, scol, bg, "b" if sel else None)
        meta = f"{loc} Expert"
        max_msg = 118 - 4 - len(meta) - 2
        shown_msg = msg if len(msg) <= max_msg else msg[: max_msg - 1] + "…"
        d.put(ry, 4, shown_msg, G.TXT, bg, "b" if sel else None)
        d.put(ry, 118 - 1 - len(meta), meta, G.DIM if not sel else G.TXT, bg)
    g.blit(d, 10, 5)
    tmode(
        g,
        19,
        "NORMAL",
        [("project_search.ex", G.TXT, "#30313a", "b"), ("main+11", G.DIM, "#25262c"), ("E 1", G.RED, "#25262c", "b"), ("W 2", G.AMBER, "#25262c", "b")],
        right=" 296:16 ",
    )
    tui = tterm(g, "TUI 128 × 20", "SPC c x — Diagnostics drawer (list taller than drawer)")

    write(
        "Batch11_code_diagnostics_list.dc.html",
        board(
            "Batch 11: populated Diagnostics drawer",
            ("SPC c x", "Diagnostics drawer for the current file: brand severity icons, Chrome_Type row spacing, a long message, and an overflowing list"),
            mac,
            "",
            tui,
            [
                ("↩ or row click", "code.diagnostics.in_file (visits the diagnostic location and closes)"),
                ("j/k or ↑/↓", "code.diagnostics.list (moves selection)"),
                ("q / esc / click editor", "edit.plain (closes the drawer)"),
            ],
            "Diagnostics describes the current file's problems in document order. macOS uses the Chrome_Type drawer header (42 pt) and row proportions (32 pt minimum height, 14 pt severity icons, 13 pt message, 11 pt producer chip, 12 pt location) matching *Messages*; long messages ellipsize cleanly before the metadata.",
        ),
    )


gen_diagnostics_list()
