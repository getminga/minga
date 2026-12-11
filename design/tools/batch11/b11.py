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


def diag_row(sev, msg, loc, producer="Expert", selected=False):
    col = {"E": R, "W": A, "I": "#8f8d88"}[sev]
    bg = "background:rgba(44,62,87,0.55);border-radius:6px;" if selected else ""
    edge = f'<span style="position:absolute;left:4px;top:3px;bottom:3px;width:3px;border-radius:1.5px;background:{col}"></span>' if selected else ""
    return f'''<div style="position:relative;height:24px;display:flex;align-items:center;gap:6px;padding:0 12px;{bg}">
  {edge}
  <span style="width:16px;flex:none;text-align:center;font-weight:600;font-size:11.5px;color:{col}">{sev}</span>
  <span style="flex:1;min-width:0;color:#ecebe8;font-size:13px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{H.escape(msg)}</span>
  <span style="flex:none;margin-left:16px;color:#8f8d88;font-size:11.5px;white-space:nowrap">{H.escape(loc)} &nbsp;{H.escape(producer)}</span>
</div>'''


ROWS = [
    ("E", "The pattern %{col: 0} can never match the type %{col: pos_integer()}", "296:16"),
    ("W", 'variable "flags" is unused (if the variable is not meant to be used, prefix it with an underscore)', "315:42"),
    ("I", "Say how long the scan ran before it timed out", "381:18"),
    ("W", "This diagnostic message is intentionally long to verify that the drawer ellipsizes the message cleanly before the line, column, and language server label without clipping or overlapping adjacent text, even at wide desktop window widths", "110:7"),
    ("E", "undefined function normalize_query/2 (expected Ledger.Search.ProjectSearch to define such a function or for it to be imported)", "142:9"),
    ("W", "the result of calling String.trim_trailing/2 is ignored; bind it or use _ =", "198:11"),
    ("I", "Consider extracting parse_rg_json_line/1 into a dedicated JSON stream decoder module", "241:5"),
    ("W", "module attribute @default_timeout was set but never used", "19:3"),
]


def gen_diagnostics_list():
    body = "".join(diag_row(sev, msg, loc, selected=(i == 0)) for i, (sev, msg, loc) in enumerate(ROWS))
    body_wrap = f'<div style="position:absolute;inset:0;padding:6px 12px;overflow:hidden">{body}</div>'
    hints = " &nbsp;&nbsp; ".join([hint("j/k", "move"), hint("↩", "open"), hint("q", "close")])
    drw = drawer(("", "Diagnostics"), "", hints, body_wrap, h=196, focus=True)
    mac = macwin(
        editor_area(code(8, dim=True)) + drw + diag_modeline(),
        title="project_search.ex",
        path="lib/ledger/search",
        h=398,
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
            ("SPC c x", "Diagnostics drawer for the current file: errors, warnings, info, a long message, and an overflowing list"),
            mac,
            "",
            tui,
            [
                ("↩ or row click", "code.diagnostics.in_file (visits the diagnostic location and closes)"),
                ("j/k or ↑/↓", "code.diagnostics.list (moves selection)"),
                ("q / esc / click editor", "edit.plain (closes the drawer)"),
            ],
            "Diagnostics describes the current file's problems in document order. Long messages ellipsize cleanly before the line:column and checker label; lists taller than the drawer scroll to keep the selected row in view.",
        ),
    )


gen_diagnostics_list()
