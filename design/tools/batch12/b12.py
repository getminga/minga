"""Batch 12: extensions that install in the background (#5792). macOS only.

Writes three boards in the Chrome_Chat_Complete style: frames cropped to the component, a short heading per frame and at most one caption line.
  - Batch12_edit_extensions_installing.dc.html: the modeline chip (edit.modeline.extensions_installing).
  - Batch12_settings_extensions_installing.dc.html: SPC h e l with installing rows (settings.extensions, settings.extensions.installing).
  - Batch12_errors_extension_install_failed.dc.html: the failed-install card and its output (errors.extension_install_failed, settings.extensions.install_output).

Colours are the dark generator palette; rebuild_boards.sh maps them onto Frappé by role, so each grey below is chosen to land on the Frappé value Chrome_Chat_Complete uses.
"""
import os
import html as H

OUT = os.environ.get("OUT_DIR", os.path.join(os.path.dirname(os.path.abspath(__file__)), "out"))
os.makedirs(OUT, exist_ok=True)

PAGE = "#141519"      # board background
FRAME = "#3a3b44"     # frame fill
FRAME_BD = "#4f5059"  # frame border
PANEL = "#2a2b32"     # raised panel
PANEL_BD = "#62656f"  # raised panel border and footer rule
BAR = "#25262c"       # modeline (surface_bar)
EDITOR = "#1e1f24"    # editor surface
TEXT = "#e6e4df"
SEC = "#c0beb9"       # secondary text
MUTED = "#9c9a96"     # muted text
ACCENT = "#6cb8f5"
FAIL = "#e5707a"
DONE = "#7fbf7a"
SEL = "rgba(140,170,238,.16)"
MONO = "font-family:ui-monospace,'SF Mono',Menlo,monospace"


def page(name, title, sub, cols):
    body = "".join(f'<div style="width:{w}px">{c}</div>' for w, c in cols)
    html = f'''<!doctype html><html><head><meta charset="utf-8"><title>{H.escape(title)}</title><script src="./support.js"></script></head><body style="margin:0;background:#141519"><x-dc>
<div style="padding:24px;background:{PAGE};color:{TEXT};font:13px/1.45 -apple-system,'SF Pro Text',system-ui,sans-serif;width:1368px">
<h1 style="font-size:17px;margin:0 0 4px">{title}</h1><p style="color:{SEC};margin:0 0 20px">{sub}</p>
<div style="display:flex;gap:24px;align-items:flex-start">{body}</div></div>
</x-dc><script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":1416,"height":900}}}}'>class Component extends DCLogic {{ renderVals() {{ return {{}}; }} }}</script></body></html>'''
    open(os.path.join(OUT, name), "w").write(html)
    print(name)


def frame(heading, inner, caption=None):
    cap = f'<div style="font-size:12px;color:{MUTED};margin-top:8px;line-height:17px">{caption}</div>' if caption else ""
    return (f'<div style="margin-bottom:22px"><div style="font-weight:600;font-size:13px;margin-bottom:8px">{heading}</div>'
            f'<div style="background:{FRAME};border:1px solid {FRAME_BD};border-radius:10px;padding:12px">{inner}</div>{cap}</div>')


def key(k, word):
    return f'<span style="white-space:nowrap"><b style="{MONO};color:{ACCENT};font-weight:600">{H.escape(k)}</b> {word}</span>'


def footer(keys, left=""):
    return (f'<div style="display:flex;gap:14px;border-top:1px solid {PANEL_BD};padding:7px 12px;font-size:12px;color:{SEC}">'
            f'<span style="flex:1;color:{MUTED}">{left}</span>{"".join(key(k, w) for k, w in keys)}</div>')


def panel(inner):
    return f'<div style="background:{PANEL};border:1px solid {PANEL_BD};border-radius:10px;overflow:hidden">{inner}</div>'


# ---- Marks: existing state shapes only. Installing stages use the orbit in the waiting colour.
def svg(body, size=12, label=""):
    return f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" aria-label="{label}" style="flex:none">{body}</svg>'


def mark(stage, size=12):
    if stage in ("Resolving", "Downloading", "Compiling"):
        return svg(f'<circle cx="8" cy="8" r="5.5" fill="none" stroke="{MUTED}" stroke-opacity="0.35" stroke-width="1.6"/><path d="M8 2.5 A5.5 5.5 0 0 1 13.5 8" fill="none" stroke="{MUTED}" stroke-width="1.6" stroke-linecap="round"/><circle cx="13.5" cy="8" r="2.1" fill="{MUTED}"/>', size, "Installing")
    if stage == "Waiting":
        return svg(f'<circle cx="8" cy="8" r="3.2" fill="none" stroke="{MUTED}" stroke-width="1.6"/>', size, "Waiting")
    if stage == "Ready":
        return svg(f'<circle cx="8" cy="8" r="3.6" fill="{DONE}"/>', size, "Done")
    if stage == "Failed":
        return svg(f'<rect x="4.4" y="4.4" width="7.2" height="7.2" rx="1.2" fill="{FAIL}" transform="rotate(45 8 8)"/>', size, "Failed")
    return ""


def slot(content):
    """The fixed 18 x 14 pt icon slot from the style guide, so every label starts on one axis."""
    return f'<span style="width:18px;height:14px;flex:none;display:inline-flex;align-items:center;justify-content:center">{content}</span>'


def ext_icon():
    return svg(f'<path d="M2.5 5 L8 2.5 L13.5 5 V11 L8 13.5 L2.5 11 Z M2.5 5 L8 7.5 L13.5 5 M8 7.5 V13.5" fill="none" stroke="{MUTED}" stroke-width="1.4" stroke-linejoin="round"/>')


# ========== A. The modeline chip
def chip(text, hover=False):
    wash = "background:rgba(255,255,255,0.08);" if hover else ""
    return f'<span style="display:inline-flex;align-items:center;gap:6px;height:24px;padding:0 8px;border-radius:12px;{wash}color:{SEC};white-space:nowrap">{ext_icon()}{text}</span>'


def modeline(ext=None, hover=False, narrow=False, tip=None, radius="8px"):
    pill = f'<span style="display:inline-flex;align-items:center;height:20px;padding:0 6px;border-radius:4px;background:rgba(26,149,242,0.22);color:{ACCENT};font-weight:600;font-size:12px">NORMAL</span>'
    fl = f'<span style="color:{TEXT};font-weight:600;font-size:13px">retry.ex</span>' + ("" if narrow else f'<span style="color:{MUTED}">lib/minga_agent</span>')
    right = (chip(ext, hover) if ext else "") + ("" if narrow else f'<span style="color:{SEC}">Elixir</span>') + f'<span style="color:{SEC}">Ln 240, Col 31</span>'
    t = ""
    if tip:
        t = (f'<div style="position:absolute;right:{tip[1]}px;bottom:40px;padding:4px 10px;border-radius:6px;background:{PANEL};border:1px solid {PANEL_BD};'
             f'box-shadow:0 8px 24px rgba(0,0,0,.35);color:{TEXT};font-size:12px;white-space:nowrap">{tip[0]}</div>')
    return (f'<div style="position:relative">{t}<div style="height:32px;display:flex;align-items:center;gap:8px;padding:0 16px;'
            f'background:{BAR};border-radius:{radius};font-size:12px;white-space:nowrap">{pill}{fl}<span style="flex:1"></span>{right}</div></div>')


hover_tip = (f'minga_org, minga_tools, minga_knowledge_graph <span style="{MONO};color:{MUTED}">· SPC h e l</span>', 150)
col1 = (frame("Installing 3 extensions", modeline("Installing 3 extensions"), "The first frame after you add extensions.")
        + frame("Installing 1 extension", modeline("Installing 1 extension"))
        + frame("Done", modeline(), "The chip goes away; *Messages* has one line per install."))
col2 = (frame("Hover", f'<div style="padding-top:40px">{modeline("Installing 3 extensions", hover=True, tip=hover_tip)}</div>', "A click opens the extensions list.")
        + frame("Narrow window", f'<div style="width:400px">{modeline("Installing 3", narrow=True)}</div>'))
page("Batch12_edit_extensions_installing.dc.html", "Extensions installing: the modeline", "edit.modeline.extensions_installing · macOS", [(660, col1), (660, col2)])


# ========== B. The extensions list
def bar(frac):
    return (f'<span style="width:64px;height:3px;border-radius:2px;background:rgba(255,255,255,0.10);flex:none;overflow:hidden;display:inline-block">'
            f'<span style="display:block;height:3px;width:{int(frac * 64)}px;background:{SEC}"></span></span>')


def row(name, stage=None, value=None, frac=None, sel=False):
    bg = f"background:{SEL};" if sel else ""
    if stage:
        col = {"Ready": DONE, "Failed": FAIL}.get(stage, SEC)
        sec = f'<span style="font-size:12px;color:{col}">{stage}</span>'
    else:
        sec = f'<span style="font-size:12px;color:{SEC}">{value}</span>'
    right = bar(frac) if frac is not None else ""
    return (f'<div style="display:flex;align-items:center;gap:6px;height:28px;padding:0 12px;{bg}">{slot(mark(stage) if stage else "")}'
            f'<span style="width:190px;flex:none;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-size:13px;color:{TEXT}">{name}</span>'
            f'{sec}<span style="flex:1"></span>{right}</div>')


def header(title, counts=()):
    c = "".join(f'<span style="display:inline-flex;align-items:center;gap:4px;color:{SEC}">{slot(mark(s))}{t}</span>' for s, t in counts)
    return f'<div style="height:40px;display:flex;align-items:center;gap:12px;padding:0 12px;border-bottom:1px solid {PANEL_BD}"><span style="font-size:13px;font-weight:600">{title}</span><span style="display:flex;gap:10px;font-size:12px">{c}</span></div>'


def rows(*rs):
    return '<div style="padding:4px 0">' + "".join(rs) + "</div>"


LIST = (header("Extensions", [("Compiling", "2 installing"), ("Failed", "1 failed")])
        + rows(row("minga_git_extended", value="v0.9.1"), row("minga_org", "Compiling", frac=0.35, sel=True), row("minga_tools", "Waiting"),
               row("minga_knowledge_graph", "Failed"), row("minga_snippets", "Ready"), row("minga_hello", value="v0.1.0"))
        + footer([("↑↓", "choose"), ("↩", "output"), ("⌃.", "actions"), ("esc", "close")], "type to filter"))
col1 = frame("SPC h e l during an install", panel(LIST), "Rows keep config order and change in place, so the selection never moves.")
STAGES = rows(row("minga_org", "Waiting"), row("minga_org", "Resolving"), row("minga_org", "Downloading", frac=0.45),
              row("minga_org", "Compiling", frac=0.35), row("minga_org", "Ready"), row("minga_org", "Failed"))
col2 = frame("One row through its stages", panel(STAGES), "The bar appears once the installer reports a count.")
col2 += frame("Nothing installing", panel(header("Extensions") + rows(row("minga_git_extended", value="v0.9.1"), row("minga_org", value="v0.4.2"), row("minga_hello", value="v0.1.0"))
                                           + footer([("↑↓", "choose"), ("↩", "details"), ("esc", "close")], "type to filter")))
page("Batch12_settings_extensions_installing.dc.html", "Extensions installing: the list", "settings.extensions and settings.extensions.installing · macOS", [(660, col1), (660, col2)])


# ========== C. The failed-install card and its output
def card_btn(label, k):
    """An error card action: an accent-tinted button chip with its key in a recessed keycap (anatomy.md, Error card)."""
    cap = f'<span style="display:inline-flex;align-items:center;height:16px;padding:0 3px;border-radius:3px;background:{BAR};{MONO};font-size:10px;letter-spacing:-0.3px;color:{MUTED}">{H.escape(k)}</span>'
    return (f'<span style="display:inline-flex;align-items:center;gap:4px;height:24px;padding:0 3px 0 6px;border-radius:4px;background:rgba(108,184,245,0.14);'
            f'color:{ACCENT};font-size:11px;font-weight:500;white-space:nowrap">{label}{cap}</span>')


def card(title="minga_knowledge_graph failed to install", reason="repo.hex.pm did not answer.", actions=(("Retry", "SPC ! r"), ("Show output", "SPC ! o"))):
    acts = f'<div style="display:flex;justify-content:flex-end;gap:6px;border-top:1px solid {PANEL_BD};padding:8px 12px">{"".join(card_btn(l, k) for l, k in actions)}</div>'
    head = (f'<div style="padding:12px 12px 8px;display:flex;flex-direction:column;gap:2px">'
            f'<div style="display:flex;align-items:center;gap:6px">{slot(mark("Failed"))}<span style="font-size:13px;font-weight:600">{title}</span><span style="flex:1"></span><span style="color:{MUTED};font-size:11px">✕</span></div>'
            f'<div style="padding-left:24px;font-size:12px;color:{SEC}">{reason}</div></div>')
    return f'<div style="width:360px;box-sizing:border-box;background:{PANEL};border:1px solid rgba(229,112,122,0.58);border-radius:8px;overflow:hidden">{head}{acts}</div>'


scene = (f'<div style="position:relative;height:140px;background:{EDITOR};border-radius:8px 8px 0 0">'
         f'<div style="position:absolute;right:16px;bottom:8px">{card()}</div></div>'
         + modeline("Installing 1 extension", radius="0 0 8px 8px"))
col1 = frame("A failed install", scene, "It stays until you dismiss it or Retry succeeds. A click opens *Messages*.")

OUT_LINES = [
    ("Resolving Hex dependencies...", SEC, False),
    ("Resolution completed in 0.12s", SEC, False),
    ("* Getting minga_knowledge_graph (Hex package)", SEC, False),
    ("** (Mix) httpc request failed: {:failed_connect, repo.hex.pm:443, :timeout}", TEXT, True),
]
lines = "".join(
    f'<div style="padding:0 12px;{"background:rgba(229,112,122,0.12);box-shadow:inset 3px 0 0 " + FAIL + ";" if f else ""}color:{c};white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{H.escape(t)}</div>'
    for t, c, f in OUT_LINES)
drawer = (f'<div style="height:40px;display:flex;align-items:center;gap:12px;padding:0 12px;border-bottom:1px solid {PANEL_BD}"><span style="font-size:13px;font-weight:600">minga_knowledge_graph</span>'
          f'<span style="display:inline-flex;align-items:center;gap:4px;font-size:12px;color:{FAIL}">{slot(mark("Failed"))}Failed</span></div>'
          f'<div style="padding:6px 0;{MONO};font-size:12px;line-height:18px">{lines}</div>'
          + footer([("r", "retry"), ("q", "close")], "install output"))
col2 = frame("Show output", panel(drawer), "The installer's own output, read-only and live while it runs.")
page("Batch12_errors_extension_install_failed.dc.html", "Extensions installing: a failure", "errors.extension_install_failed and settings.extensions.install_output · macOS", [(660, col1), (660, col2)])
