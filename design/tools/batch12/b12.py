"""Batch 12: extensions that install in the background (#5792).

Writes three paired macOS + TUI boards:
  - Batch12_edit_extensions_installing.dc.html: the modeline chip while extensions install (edit.modeline.extensions_installing).
  - Batch12_settings_extensions_installing.dc.html: SPC h e l with installing rows and their live stages (settings.extensions, settings.extensions.installing).
  - Batch12_errors_extension_install_failed.dc.html: the failed-install card, its output and the Messages record (errors.extension_install_failed, settings.extensions.install_output).
"""
import os as _os

TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
import os

S = TOOLS
os.environ.setdefault("OUT_DIR", S + "/batch12/out")
b3 = open(S + "/batch3/b3.py").read()
exec(b3[: b3.index("# ===== 1. errors.crash_reconnect")])
OUT = os.environ["OUT_DIR"]
os.makedirs(OUT, exist_ok=True)

MUTED = "#a5a39e"


def tall_board(title, body, h):
    page = f'''<div style="width:1440px;height:{h}px;box-sizing:border-box;background:#141519;color:#e6e4df;font-family:-apple-system,system-ui,sans-serif;border-radius:12px;overflow:hidden;padding:18px 24px;display:flex;flex-direction:column;gap:16px">{body}</div>'''
    return f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>{title}</title><script src="./support.js"></script></head><body><x-dc>
<helmet><link rel="preconnect" href="https://fonts.googleapis.com"><link href="https://fonts.googleapis.com/css2?family=Instrument+Serif:ital@0;1&display=swap" rel="stylesheet"><style>body{{margin:0}}{CSSX}</style></helmet>
{page}
</x-dc><script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":1440,"height":{h}}}}}'>class Component extends DCLogic {{ renderVals() {{ return {{}}; }} }}</script></body></html>'''


def lab(b, t):
    return f'<div class="lab"><b>{b}</b>  {t}</div>'


def headline(title, sub):
    return f'<div style="font-size:15px;font-weight:600">{title} <span style="font-weight:400;color:#a5a39e;font-size:13px">· {sub}</span></div>'


def rules(items, width=None):
    w = f"width:{width}px;flex:none;" if width else "flex:1;"
    rows = "".join(f'<div style="margin-bottom:8px"><span style="color:#e6e4df;font-weight:600">{t}.</span> {d}</div>' for t, d in items)
    return f'<div class="ex" style="{w}padding-top:22px;font-size:12px;line-height:18px">{rows}</div>'


# ---- Marks. Installing stages reuse existing shapes: the orbit in the waiting role (as a host that is reconnecting),
# the hollow waiting dot, the done dot and the failed diamond. No new token.
def orbit(size=14, col=MUTED):
    body = (f'<circle cx="8" cy="8" r="5.5" fill="none" stroke="{col}" stroke-opacity="0.28" stroke-width="1.5"/>'
            f'<path d="M8 2.5 A5.5 5.5 0 0 1 13.5 8" fill="none" stroke="{col}" stroke-width="1.5" stroke-linecap="round"/>'
            f'<circle cx="13.5" cy="8" r="2.1" fill="{col}"/>')
    return f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" aria-label="Installing" style="flex:none">{body}</svg>'


def mark(stage, size=14):
    if stage in ("Resolving", "Downloading", "Compiling"):
        return orbit(size)
    if stage == "Waiting":
        return B.st("Waiting", size)
    if stage == "Ready":
        return B.st("Done", size)
    if stage == "Failed":
        return B.st("Failed", size)
    return f'<span style="width:{size}px;flex:none;display:inline-block"></span>'


STAGE_COL = {"Waiting": MUTED, "Resolving": MUTED, "Downloading": MUTED, "Compiling": MUTED, "Ready": "#7fbf7a", "Failed": "#e5707a", "": "#a5a39e"}
TGLYPH = {"Waiting": ("○", G.SUB), "Resolving": ("◐", G.SUB), "Downloading": ("◐", G.SUB), "Compiling": ("◐", G.SUB), "Ready": ("●", G.GREEN), "Failed": ("◆", G.RED), "": (" ", G.SUB)}
TCOL = {"Waiting": G.SUB, "Resolving": G.SUB, "Downloading": G.SUB, "Compiling": G.SUB, "Ready": G.GREEN, "Failed": G.RED, "": G.DIM}


# ---- The modeline chip: the extension icon (muted, like every non-state icon) and the count in words.
def ext_icon(col=MUTED, size=12):
    return (f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" aria-hidden="true" style="flex:none">'
            f'<path d="M2.5 5.5 H5.6 A2 2 0 1 1 9.4 5.5 H12.5 V8.6 A2 2 0 1 1 12.5 12.4 V14 H2.5 Z" fill="none" stroke="{col}" stroke-width="1.4" stroke-linejoin="round"/></svg>')


def chip(text, hover=False):
    bg = "background:rgba(255,255,255,0.07);border-radius:5px;" if hover else ""
    return f'<span style="display:flex;align-items:center;gap:6px;padding:0 6px;height:22px;{bg}color:{MUTED}">{ext_icon()}<span>{text}</span></span>'


def ml(mode="NORMAL", file="chrome_state.ex", folder="lib/minga_editor/session", ext=None, minga=None, filetype="Elixir", pos="Ln 240, Col 31", hover=False):
    f = seg(f'<span style="color:#ecebe8;font-weight:600">{file}</span><span style="color:#7a7c85">{folder}</span>') if file else ""
    branch = seg('<span style="color:#8f8d88">main</span>')
    m = seg(minga) if minga else ""
    x = seg(chip(ext, hover), "padding:0 4px") if ext else ""
    ft = seg(filetype) if filetype else ""
    p = seg(f'<span style="font-family:ui-monospace,monospace;font-size:11.5px">{pos}</span>', "padding-right:14px") if pos else ""
    return f'''<div style="height:32px;flex:none;display:flex;align-items:center;background:#25262c;font-size:12px;color:#a5a39e;position:relative;white-space:nowrap">
{mode_pill(mode)}{f}{branch}{m}<span style="flex:1"></span>{x}{ft}{p}</div>'''


def tooltip(text, key, right):
    return (f'<div style="position:absolute;right:{right}px;bottom:38px;padding:3px 9px;border-radius:5px;background:#3a3b44;color:#dcdce2;font-size:11.5px;white-space:nowrap;box-shadow:0 2px 8px rgba(0,0,0,0.4)">'
            f'{text} <span style="{MONO};color:#8f8d88">· {key}</span></div>')


def strip(modeline_html, w=684, label=None, note=None):
    l = lab(*label) if label else ""
    n = f'<div style="margin-top:6px;font-size:11.5px;color:#8f8d88">{note}</div>' if note else ""
    return f'<div>{l}<div style="width:{w}px;border-radius:8px;overflow:hidden;border:1px solid #2e3038;background:#1e1f24">{modeline_html}</div>{n}</div>'


def tml_ext(g, r, mode, parts, chip_text, right=" 240:31 "):
    tmode(g, r, mode=mode, parts=parts, right=right)
    if chip_text:
        ft = " Elixir "
        x = g.w - len(right) - len(ft) - len(chip_text) - 2
        g.segs(r, x, [(chip_text, G.SUB, "#25262c"), ("  ", None, "#25262c"), (ft, G.SUB, "#25262c")])


# ========== A. edit.modeline.extensions_installing: the chip
body = headline("Extensions install while you work", "edit.modeline.extensions_installing · the first launch after you add or update an extension")

tip = tooltip("Installing minga_org, minga_tools and minga_knowledge_graph", "SPC h e l", 150)
win = macwin(f'<div style="flex:1;min-height:0;position:relative;display:flex;flex-direction:column">{editor_area(code(13))}</div>'
             + f'<div style="position:relative">{tip}{ml(ext="Installing 3 extensions", hover=True)}</div>', h=330)
body += f'<div>{lab("macOS · the first frame", "the editor opens at once; the chip is the only sign that work is going on, and hovering it names the extensions and the key")}{win}</div>'

s1 = strip(ml(folder="", ext="Installing 3 extensions"), label=("Starting", "every missing extension is counted, waiting or not"))
s2 = strip(ml(folder="", ext="Installing 1 extension"), label=("Two are ready", "their commands, keys and panels are already live; nothing else is said"))
s3 = strip(ml(folder=""), label=("All done", "the chip goes away; *Messages* has one line per extension"))
s4 = strip(ml(file="chrome_state.ex", folder="", ext="Installing 2", filetype=None, pos="Ln 240, Col 31"), w=480, label=("Narrow window, 480 pt", "the compact form keeps the verb and the count"))
body += f'<div style="display:flex;gap:24px">{s1}{s2}</div><div style="display:flex;gap:24px;align-items:flex-end">{s3}{s4}</div>'

g = G.Grid(TW, TH)
tcode(g, 17, dim=False)
g.fill(17, 0, TW, "#1e1f24")
g.segs(17, 1, [("Installing minga_org, minga_tools and minga_knowledge_graph", G.SUB), ("  ·  ", G.FAINT), ("SPC h e l", G.TXT)])
tml_ext(g, 18, "NORMAL", [(" chrome_state.ex ", G.TXT, "#30313a", "b"), ("  main ", G.SUB, "#25262c")], "Installing 3 extensions")
t = tterm(g, "TUI", "the same words with no icon; pointing at the chip puts its explanation in the echo line")
rl = rules([
    ("What it says", "Installing 3 extensions, or Installing 1 extension: the number of extensions still waiting or installing. A failed install is not counted; it has its own card. The compact form is Installing 2."),
    ("When", "Only while an install is waiting or running. On a launch where everything is already installed there is no chip, and extensions load before the first frame as they do today."),
    ("Where", "The first item of the right cluster, before MCP and the filetype. The left cluster is about your file and Minga; this is the editor's own background work."),
    ("How it looks", "The extension icon and the words in the muted chrome colour, with no state colour and no animation. Nothing here needs you, so it stays quiet."),
    ("Key and click", "Click it or press SPC h e l to open Extensions with the installing rows. On macOS the hover names the extensions and the key; in the TUI the echo line says it when it fits."),
    ("Narrow windows", "It drops with the optional segments and stays listed in Inspect modeline (SPC h m)."),
    ("When it ends", "Each finished install adds one line to *Messages* and nothing else: no echo, no card. Accessibility label: 2 extensions installing. Press SPC h e l. VoiceOver does not announce it."),
])
body += f'<div style="display:flex;gap:24px;align-items:flex-start">{t}{rl}</div>'
write("Batch12_edit_extensions_installing.dc.html", tall_board("Batch 12: extensions install while you work", body, 1040))


# ========== B. settings.extensions + settings.extensions.installing: the list
def xrow(stage, name, detail, source, sel=False):
    col = STAGE_COL[stage]
    tint = "rgba(229,112,122,0.12)" if stage == "Failed" else "rgba(236,235,232,0.035)"
    selbg = "rgba(44,62,87,0.85)" if sel else "transparent"
    edge_col = "#6cb8f5" if sel else ("#e5707a" if stage == "Failed" else None)
    edge = f'<span style="position:absolute;left:0;top:0;bottom:0;width:3px;background:{edge_col}"></span>' if edge_col else ""
    word = f'<span style="color:{col};font-size:12px;white-space:nowrap">{stage}</span>' if stage else ""
    sep = '<span style="color:#7a7c85">·</span>' if stage and detail else ""
    return f'''<div style="position:relative;height:32px;display:flex;align-items:center;gap:6px;padding:0 16px;background:linear-gradient({selbg},{selbg}),{tint}">{edge}
  {mark(stage)}<span style="margin-left:6px;width:200px;flex:none;color:#ecebe8;font-size:13px;font-weight:{600 if sel else 500};white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{name}</span>
  {word}{sep}<span style="color:#a5a39e;font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{detail}</span>
  <span style="flex:1"></span><span style="color:#8f8d88;font-size:12px;white-space:nowrap">{source}</span></div>'''


ROWS = [
    ("", "minga_git_extended", "v0.9.1 · running", "git: github.com/getminga/minga-git-extended"),
    ("Compiling", "minga_org", "41 of 118 files", "hex: minga_org"),
    ("Waiting", "minga_tools", "starts after minga_org", "hex: minga_tools ~> 0.3"),
    ("Failed", "minga_knowledge_graph", "could not download from repo.hex.pm", "hex: minga_knowledge_graph"),
    ("Ready", "minga_snippets", "v0.2.0 · loaded", "hex: minga_snippets"),
    ("", "minga_hello", "v0.1.0 · running", "path: ~/code/minga_hello"),
]


def pill(key, label):
    return f'<span style="display:inline-flex;align-items:center;gap:6px;height:24px;padding:0 11px;border-radius:12px;background:rgba(236,235,232,0.08);font-size:12px"><span style="font-family:ui-monospace,\'SF Mono\',Menlo,monospace;font-weight:600;color:#6cb8f5">{H.escape(key)}</span><span style="color:#ecebe8">{H.escape(label)}</span></span>'


def ext_drawer(rows, sel, h=292):
    counts = f'<span style="display:flex;align-items:center;gap:12px;color:#a5a39e;font-size:12px"><span style="display:flex;align-items:center;gap:5px">{orbit(11)}2 installing</span><span style="display:flex;align-items:center;gap:5px">{B.st("Failed",11)}1 failed</span></span>'
    hints = '<div style="display:flex;align-items:center;gap:10px">' + pill("↩", "show output") + pill("⌃.", "actions") + pill("esc", "close") + '</div>'
    query = '<div style="height:32px;display:flex;align-items:center;gap:8px;padding:0 16px;font-size:13px"><span style="color:#6cb8f5">Extensions ›</span><span style="display:inline-block;width:2px;height:16px;background:#6cb8f5"></span><span style="flex:1"></span><span style="color:#8f8d88;font-size:12px">6 extensions</span></div>'
    lst = '<div style="display:flex;flex-direction:column;gap:2px">' + "".join(xrow(*r, sel=(i == sel)) for i, r in enumerate(rows)) + "</div>"
    return f'''<div style="flex:none;height:{h}px;background:#1e1f24;border-top:1px solid #5b9bd5;display:flex;flex-direction:column">
  <div style="height:42px;flex:none;display:flex;align-items:center;gap:14px;padding:0 16px;background:rgba(236,235,232,0.045)">
    <span style="font-size:13px;font-weight:600;color:#ecebe8">Extensions</span>{counts}<span style="flex:1"></span>{hints}</div>
  {query}<div style="flex:1;min-height:0;overflow:hidden">{lst}</div></div>'''


body = headline("Extensions, while some install", "settings.extensions and settings.extensions.installing · SPC h e l, or a click on the chip")
win = macwin(editor_area(code(6, dim=True)) + ext_drawer(ROWS, 1) + ml(ext="Installing 2 extensions"), h=500)
body += f'<div>{lab("macOS · SPC h e l during an install", "rows keep your config order and change in place as each stage moves on; the selection stays on the same extension")}{win}</div>'

STAGES = [
    ("Waiting", "minga_org", "starts after minga_tools", "hex: minga_org"),
    ("Resolving", "minga_org", "finding versions on hex.pm", "hex: minga_org"),
    ("Downloading", "minga_org", "3 of 7 packages", "hex: minga_org"),
    ("Compiling", "minga_org", "41 of 118 files", "hex: minga_org"),
    ("Ready", "minga_org", "v0.4.2 · loaded", "hex: minga_org"),
    ("Failed", "minga_org", "lib/minga_org/parser.ex:88: undefined function tokenize/2", "hex: minga_org"),
]
st_rows = '<div style="width:684px;border-radius:8px;overflow:hidden;border:1px solid #2e3038;background:#1e1f24;display:flex;flex-direction:column;gap:2px;padding:4px 0">' + "".join(xrow(*r) for r in STAGES) + "</div>"
left = f'<div>{lab("One row through its stages", "the mark, the stage word and one line that says what is happening or what it waits for")}{st_rows}</div>'

g = G.Grid(TW, TH)
tcode(g, 6, dim=True)
d = G.Grid(TW, 11, bg=G.SURF)
d.box(0, 0, 11, TW, G.FOCUS, G.SURF, title=[("Extensions", G.TXT, "b")], right=[("◐ 2 installing", G.SUB), ("  ", G.SUB), ("◆ 1 failed", G.RED)],
      bottom=[("↩", G.TXT), (" show output  ", G.DIM), ("⌃.", G.TXT), (" actions  ", G.DIM), ("esc", G.TXT), (" close", G.DIM)])
d.segs(1, 2, [("Extensions › ", G.BLUE), ("▏", G.BLUE)])
d.put(1, TW - 15, "6 extensions", G.DIM)
SEL = "#2c3e57"
for i, (stage, name, detail, source) in enumerate(ROWS):
    r = 2 + i
    sel = i == 1
    bg = SEL if sel else None
    if sel:
        d.bgrow(r, 1, TW - 2, SEL)
        d.put(r, 1, "▌", G.BLUE, SEL)
    elif stage == "Failed":
        d.put(r, 1, "▌", G.RED)
    gl, gc = TGLYPH[stage]
    d.put(r, 3, gl, gc, bg)
    d.put(r, 5, name, G.TXT, bg, "b" if sel else None)
    x = 28
    if stage:
        x = d.put(r, x, stage, G.TXT if sel else TCOL[stage], bg)
        x = d.put(r, x, " · ", G.FAINT, bg)
    d.put(r, x, detail, G.TXT if sel else (G.SUB if stage else G.DIM), bg)
    src = source if len(source) <= 34 else source[:33] + "…"
    d.put(r, TW - 2 - len(src), src, G.SUB if sel else G.DIM, bg)
blit(g, d, 6)
tml_ext(g, 18, "NORMAL", [(" Extensions ", G.TXT, "#30313a", "b")], "Installing 2 extensions", right=" ")
t = tterm(g, "TUI", "the same picker drawer; the glyph, the stage word and the detail in the row's colour")

rl = rules([
    ("Which rows", "Every extension in your config, in config order: installed ones as today (version, status, source) and the ones still installing with their stage. Rows never move while the list is open; a stage change updates its row by identity, so the selection stays put."),
    ("The stages", "Waiting says what it waits for. Resolving, Downloading and Compiling use the orbit in the waiting colour, still under Reduce Motion, with a count when the installer reports one. Ready is the done dot: its commands, keys and panels are loaded. Failed is the failed diamond with a tinted row and one line of the reason; its card has the rest."),
    ("Header", "The title, then the counts in words (2 installing, 1 failed), shown only when non-zero. With every install finished the header is just Extensions, and Ready rows read like installed ones the next time the list opens."),
    ("Keys", "Typing filters as in every picker. ↩ or a click on an installing, ready or failed row shows its install output (settings.extensions.install_output), live while it runs; on an installed row it shows the details as today. ⌃. or right-click opens the act menu: Retry install on a failed row, Show output, Open your config. esc or a click outside closes."),
    ("Empty", "With no extensions configured, the list is settings.extensions.none (Batch4_git_ext_queue_empty), unchanged."),
])
body += f'<div style="display:flex;gap:24px;align-items:flex-start">{t}{rl}</div>'
body += left
write("Batch12_settings_extensions_installing.dc.html", tall_board("Batch 12: extensions, while some install", body, 1290))


# ========== C. errors.extension_install_failed + settings.extensions.install_output
FAIL_TITLE = "minga_knowledge_graph failed to install"
FAIL_BODY = "Could not download it: repo.hex.pm did not answer in 30 seconds. Minga is running without it; nothing else changed."
FAIL_ACTIONS = [("Retry", "SPC h e r"), ("Show output", "SPC h e o"), ("Messages", "SPC b m")]

body = headline("An extension did not install", "errors.extension_install_failed · the error card, its output, and the record in *Messages*")
win = macwin(with_cards(editor_area(code(14)), [mcard(FAIL_TITLE, "Extensions", FAIL_BODY, FAIL_ACTIONS)]) + ml(ext="Installing 1 extension"), h=400)
body += f'<div>{lab("macOS · a failure while another extension still installs", "the card names the extension and offers Retry and Show output; the chip keeps counting the one still installing")}{win}</div>'

OUT_LINES = [
    ("Resolving Hex dependencies...", "#a5a39e", None),
    ("Resolution completed in 0.12s", "#a5a39e", None),
    ("New:", "#a5a39e", None),
    ("  minga_knowledge_graph 0.2.1", "#c9c7c2", None),
    ("  req 0.5.8", "#c9c7c2", None),
    ("* Getting minga_knowledge_graph (Hex package)", "#c9c7c2", None),
    ("** (Mix) httpc request failed with: {:failed_connect, [{:to_address, {~c\"repo.hex.pm\", 443}}, {:inet, [:inet], :timeout}]}", "#ecebe8", "rgba(229,112,122,0.12)"),
]


def out_body(lines):
    rows = ""
    for t_, c_, bg in lines:
        edge = "box-shadow:inset 3px 0 0 #e5707a;" if bg else ""
        b_ = f"background:{bg};" if bg else ""
        rows += f'<div style="min-height:18px;padding:0 16px;{b_}{edge}color:{c_};white-space:pre-wrap;word-break:break-all">{H.escape(t_)}</div>'
    return f'<div style="position:absolute;inset:0;padding-top:6px;font-family:ui-monospace,\'SF Mono\',Menlo,monospace;font-size:12px;line-height:18px">{rows}</div>'


hdr_counts = f'<span style="display:flex;align-items:center;gap:6px;font-size:12px;color:#e5707a">{B.st("Failed",11)}Failed<span style="color:#8f8d88">· 31 s</span></span>'
od = drawer(("*install minga_knowledge_graph*", ""), hdr_counts, f'{hint("r","retry")}{sp()}{hint("q","close")}', out_body(OUT_LINES), h=226)
w_out = macwin(editor_area(code(8, dim=True)) + od + ml(file="*install minga_knowledge_graph*", folder="", ext="Installing 1 extension", filetype=None, pos=None), title="*install minga_knowledge_graph*", path="", w=684, h=470)
left = f'<div>{lab("Show output · SPC h e o, or the card", "a read-only buffer with the installer&#39;s own output, in a bottom drawer; r retries here, q closes")}{w_out}</div>'


def mrow(t_, lvl, sub, msg, sel=False):
    col = {"Info": "#a5a39e", "Error": "#e5707a"}[lvl]
    st_ = "background:#30313a;box-shadow:inset 3px 0 0 #e5707a;" if sel else ""
    return f'<div style="height:24px;display:flex;align-items:center;gap:12px;padding:0 16px;font-size:12px;white-space:nowrap;overflow:hidden;{st_}"><span style="{MONO};font-size:11px;color:#8f8d88">{t_}</span><span style="width:38px;color:{col}">{lvl}</span><span style="width:70px;color:#a5a39e">{sub}</span><span style="color:{"#ecebe8" if sel else "#c9c7c2"};overflow:hidden;text-overflow:ellipsis">{msg}</span></div>'


mrows = (mrow("09:41:02", "Info", "Extensions", "minga_snippets 0.2.0 installed in 12 s.")
         + mrow("09:41:30", "Info", "Extensions", "minga_org 0.4.2 installed in 38 s.")
         + mrow("09:41:33", "Error", "Extensions", "minga_knowledge_graph failed to install: could not download it from repo.hex.pm (timed out).", sel=True))
md = drawer(("*Messages*", "Messages"), "", hint("q", "close"), f'<div style="position:absolute;inset:0;padding-top:4px">{mrows}</div>', h=226)
w_msg = macwin(editor_area(code(8, dim=True)) + md + ml(file="*Messages*", folder="", ext="Installing 1 extension", filetype=None, pos="3/3"), title="*Messages*", path="", w=684, h=470)
right = f'<div>{lab("Messages · SPC b m, or a click on the card", "one Info line per finished install and one Error line per failure, opened on that row")}{w_msg}</div>'
body += f'<div style="display:flex;gap:24px">{left}{right}</div>'

g = G.Grid(TW, TH)
tcode(g, 15, dim=False)
tcard(g, 17, FAIL_TITLE, ["Could not download it: repo.hex.pm did not answer in 30 seconds.", "Minga is running without it; nothing else changed."],
      [[("Retry", "SPC h e r"), ("Show output", "SPC h e o"), ("Messages", "SPC b m")], [("esc", "dismiss")]])
tml_ext(g, 18, "NORMAL", [(" chrome_state.ex ", G.TXT, "#30313a", "b"), ("  main ", G.SUB, "#25262c")], "Installing 1 extension")
t = tterm(g, "TUI", "the same card as a box in the failed colour above the modeline")
rl = rules([
    ("Card", "A failed install is a failure you rely on, so it gets the error card (errors.notice): the extension's name in the title, Extensions as the source, and one or two lines that say what went wrong and that Minga carries on without it. A compile error names the file and line instead (lib/minga_org/parser.ex:88: undefined function tokenize/2)."),
    ("Actions", "Retry SPC h e r, Show output SPC h e o, then Messages SPC b m, as every card ends. The keys act on the newest card, as esc does; a click acts on its own card. Leader keys only, so the card never takes a bare letter from your file."),
    ("Retry", "Re-runs only that extension's install. The card closes, the chip counts it again and its row goes back to Resolving. Success retires the card and the echo line says minga_knowledge_graph installed; another failure brings the card back with ×2."),
    ("Show output", "Opens *install minga_knowledge_graph*, a read-only buffer of the installer's output, in a bottom drawer. The failing line is tinted and the cursor starts on it. It is live while an install runs. r retries a failed install, q closes, and y or a selection copies as in any buffer."),
    ("No interruptions", "The card never takes focus, posts no desktop notification and stays until you dismiss it or a retry succeeds. A successful install shows no card and no echo; it is one Info line in *Messages*."),
])
body += f'<div style="display:flex;gap:24px;align-items:flex-start">{t}{rl}</div>'
write("Batch12_errors_extension_install_failed.dc.html", tall_board("Batch 12: an extension did not install", body, 1480))
