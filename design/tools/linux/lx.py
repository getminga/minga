# Linux (GTK4): the boards where Linux differs from macOS. Every other surface follows its macOS board; see docs/design/linux.md.
#   Linux_WindowFrame: who draws the frame on GNOME, KDE and a tiling window manager, and that Minga adds no menu.
#   Linux_FocusLost:   windows.focus_lost on Linux (the macOS half is Batch8_windows_focus_lost).
#   Linux_NeedsYou:    the background notice on Linux (the macOS half is V3NeedsYou).
#   Linux_Keys:        where each macOS ⌘ alias goes on Linux.
# The window contents reuse the batch 7 building blocks, so code rows, the modeline and the metrics match the macOS boards.
import os as _os
TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
import os
S = TOOLS
os.environ.setdefault("OUT_DIR", S + "/linux/out")
_out = os.environ["OUT_DIR"]
os.environ["OUT_DIR"] = _out + "/_b7"  # batch 7 writes its own boards while it loads; keep them out of this set
b7 = open(S + "/batch7/b7.py").read()
exec(b7[:b7.index("# ===== 2. hover on Minga lines and chrome")])
OUT = _out
os.makedirs(OUT, exist_ok=True)

UI = "Cantarell,'Noto Sans','Inter',system-ui,sans-serif"
ACCENT = "#8fc7ff"

def _caption(title, path, dim=False):
    t = "#8f8d88" if dim else "#ecebe8"
    p = "#6a6c74" if dim else "#8f8d88"
    return f'<span style="font-weight:{400 if dim else 700};color:{t}">{title}</span>  <span style="color:{p}">{path}</span>'

def headerbar(title, path, focused=True):
    """GNOME default: Minga's GTK header bar. Title and path only, and the close button GNOME shows by default."""
    bg = "#222329" if focused else "#1c1d22"
    close = (f'<span style="width:24px;height:24px;border-radius:12px;background:{"rgba(255,255,255,0.10)" if focused else "rgba(255,255,255,0.05)"};'
             f'display:flex;align-items:center;justify-content:center;color:{"#ecebe8" if focused else "#7a7c85"};font-size:13px">×</span>')
    return (f'<div style="height:38px;flex:none;display:flex;align-items:center;justify-content:flex-end;padding:0 7px;background:{bg};'
            f'border-bottom:1px solid rgba(255,255,255,0.06);position:relative;font-family:{UI};font-size:12.5px">'
            f'<span style="position:absolute;left:14px;font-family:\'Instrument Serif\',serif;font-style:italic;font-size:15px;color:#8f8d88">minga</span>'
            f'<div style="position:absolute;left:0;right:0;text-align:center;pointer-events:none">{_caption(title, path, not focused)}</div>{close}</div>')

import base64
# KWin shows the app icon from the .desktop file at the left of the title bar; it is Minga's mark on KDE, where the wordmark cannot go.
APP_ICON = "data:image/svg+xml;base64," + base64.b64encode(open(_os.path.join(TOOLS, "..", "..", "assets", "minga_dark.svg"), "rb").read()).decode()

def kwinbar(title, path, focused=True):
    """KDE Plasma: KWin draws the frame (server-side decoration), in the user's window decoration theme."""
    bg = "#31363b" if focused else "#2a2e32"
    btn = lambda g: f'<span style="width:20px;text-align:center;color:{"#dfe1e3" if focused else "#7f8489"};font-size:12px">{g}</span>'
    return (f'<div style="height:30px;flex:none;display:flex;align-items:center;gap:6px;padding:0 8px;background:{bg};position:relative;font-family:\'Noto Sans\',system-ui,sans-serif;font-size:12.5px">'
            f'<img src="{APP_ICON}" width="16" height="16" alt="Minga" style="border-radius:3px">'
            f'<div style="position:absolute;left:0;right:0;text-align:center;pointer-events:none">{_caption(title, path, not focused)}</div>'
            f'<span style="flex:1"></span>{btn("⌄")}{btn("⌃")}{btn("×")}</div>')

def body(focused=True):
    rows = "".join(mrow(n, t, bg=("rgba(255,255,255,0.03)" if focused and n == 239 else ""), numcol=("#ecebe8" if focused and n == 239 else "#7a7c85")) for n, t in R_CODE)
    cursor = (f'<div style="position:absolute;left:96px;top:42px;width:8px;height:16px;background:{ACCENT}"></div>' if focused
              else f'<div style="position:absolute;left:96px;top:42px;width:8px;height:16px;box-sizing:border-box;border:1px solid {ACCENT}"></div>')
    return f'<div style="position:relative;flex:1;min-height:0;{"" if focused else "opacity:0.78"}">{area(rows)}{cursor}</div>' + modeline(file="retry.ex", right="Elixir", pos="239:32")

def gtkwin(kind, focused=True, w=440, h=300, title="retry.ex", path="lib/minga_agent"):
    """kind: gnome (Minga's header bar, client-side), kde (KWin's frame, server-side) or tiled (no frame; the window manager draws a border)."""
    shell = f"width:{w}px;height:{h}px;flex:none;overflow:hidden;display:flex;flex-direction:column;background:#1e1f24;color:#ecebe8;font-family:{UI};font-size:13px"
    if kind == "gnome":
        return f'<div style="{shell};border-radius:12px;border:1px solid #2e3038;box-shadow:0 10px 30px rgba(0,0,0,{0.45 if focused else 0.25})">{headerbar(title, path, focused)}{body(focused)}</div>'
    if kind == "kde":
        return f'<div style="{shell};border-radius:6px 6px 0 0;border:1px solid {"#3daee9" if focused else "#2e3038"};box-shadow:0 10px 30px rgba(0,0,0,0.45)">{kwinbar(title, path, focused)}{body(focused)}</div>'
    return f'<div style="{shell};border:2px solid {ACCENT if focused else "#3a3c44"};border-radius:0">{body(focused)}</div>'

def note(head, text, w=None):
    ww = f"width:{w}px;" if w else ""
    return f'<div class="ex" style="{ww}"><h4>{head}</h4>{text}</div>'

def page(title, label, sections, notes):
    secs = "".join(f'<div><div class="lab"><b>{a}</b>  {b}</div>{h}</div>' for a, b, h in sections)
    body_ = f'''<div style="width:1440px;height:900px;box-sizing:border-box;background:#141519;color:#e6e4df;font-family:-apple-system,system-ui,sans-serif;border-radius:12px;overflow:hidden;padding:18px 24px;display:flex;flex-direction:column;gap:16px">
<div class="lab" style="font-size:13px"><b>{label[0]}</b>  {label[1]}</div>
{secs}
<div style="display:flex;gap:28px;align-items:flex-start">{notes}</div>
</div>'''
    return f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>{H.escape(title)}</title><script src="./support.js"></script></head><body><x-dc>
<helmet><link rel="preconnect" href="https://fonts.googleapis.com"><link href="https://fonts.googleapis.com/css2?family=Instrument+Serif:ital@0;1&display=swap" rel="stylesheet"><style>body{{margin:0}}{CSSX}</style></helmet>
{body_}
</x-dc><script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":1440,"height":900}}}}'>class Component extends DCLogic {{ renderVals() {{ return {{}}; }} }}</script></body></html>'''

def row3(*items): return '<div style="display:flex;gap:24px;align-items:flex-start">' + "".join(labeled(a, b, h) for a, b, h in items) + "</div>"

# ===== 1. Linux_WindowFrame
def headerbar_v2(focused=True):
    """GNOME client-side header bar (has_header_bar = true): clickable minga ⌄, Radius.md Project+Agents control, Nodes, 3 pane toggles + close divider."""
    bg = "#222329" if focused else "#1c1d22"
    dim = "opacity:0.65;" if not focused else ""
    close = (f'<span style="width:24px;height:24px;border-radius:12px;background:{"rgba(255,255,255,0.10)" if focused else "rgba(255,255,255,0.05)"};'
             f'display:flex;align-items:center;justify-content:center;color:{"#ecebe8" if focused else "#7a7c85"};font-size:13px;flex:none">×</span>')
    tog = lambda g, on=False: (f'<span style="width:24px;height:24px;border-radius:6px;display:inline-flex;align-items:center;justify-content:center;'
                               f'font-size:11px;{"background:rgba(255,255,255,0.10);color:#ecebe8" if on else "color:#8f8d88"}">{g}</span>')
    divider = '<span style="width:1px;height:14px;background:rgba(255,255,255,0.22);margin:0 8px;flex:none"></span>'
    return (f'<div style="height:38px;flex:none;display:flex;align-items:center;justify-content:space-between;padding:0 7px 0 12px;background:{bg};'
            f'border-bottom:1px solid rgba(255,255,255,0.06);font-family:{UI};font-size:12px;{dim}">'
            f'<span style="height:24px;padding:0 6px;border-radius:6px;display:inline-flex;align-items:center;gap:4px;font-family:\'Instrument Serif\',serif;font-style:italic;font-size:15px;color:#8f8d88">minga<span style="font-family:{UI};font-style:normal;font-size:10px">⌄</span></span>'
            f'<span style="height:24px;border-radius:6px;border:1px solid rgba(255,255,255,0.16);background:rgba(255,255,255,0.04);display:inline-flex;align-items:center;overflow:hidden">'
            f'<span style="padding:0 8px;font-weight:600;color:#ecebe8">minga</span>'
            f'<span style="width:1px;height:14px;background:rgba(255,255,255,0.14)"></span>'
            f'<span style="padding:0 8px;display:inline-flex;align-items:center;gap:5px;color:#ecebe8"><span style="width:6px;height:6px;border-radius:50%;background:#ef9f76"></span><b>1</b></span></span>'
            f'<span style="display:inline-flex;align-items:center;gap:4px">'
            f'<span style="height:24px;padding:0 6px;border-radius:6px;display:inline-flex;align-items:center;gap:4px;color:#ecebe8;font-size:11.5px">▤ 2</span>'
            f'{tog("◧", True)}{tog("⬓")}{tog("◨")}{divider}{close}</span></div>')

def kwinbar_plain(title="retry.ex", focused=True):
    """KDE Plasma: KWin draws the frame (server-side decoration); has_header_bar = false."""
    bg = "#31363b" if focused else "#2a2e32"
    btn = lambda g: f'<span style="width:20px;text-align:center;color:{"#dfe1e3" if focused else "#7f8489"};font-size:12px">{g}</span>'
    return (f'<div style="height:30px;flex:none;display:flex;align-items:center;gap:6px;padding:0 8px;background:{bg};position:relative;font-family:\'Noto Sans\',system-ui,sans-serif;font-size:12px">'
            f'<img src="{APP_ICON}" width="16" height="16" alt="Minga" style="border-radius:3px">'
            f'<div style="position:absolute;left:0;right:0;text-align:center;pointer-events:none;color:{"#dfe1e3" if focused else "#7f8489"}">minga - {title}</div>'
            f'<span style="flex:1"></span>{btn("⌄")}{btn("⌃")}{btn("×")}</div>')

def jumpbar_v2(path="lib › minga_agent › ", leaf="retry.ex"):
    return (f'<div style="height:32px;flex:none;padding:0 16px;background:#262832;border-bottom:1px solid rgba(255,255,255,0.08);'
            f'display:flex;align-items:center;gap:4px;font-family:{UI};font-size:12px;position:relative">'
            f'<span style="color:#8f8d88">{path}</span><span style="color:#ecebe8;font-weight:600;font-size:13px">{leaf}</span>'
            f'<span style="position:absolute;left:0;right:0;bottom:0;height:2px;background:{ACCENT}"></span></div>')

def body_v2(has_header_bar):
    rows = "".join(mrow(n, t, bg=("rgba(255,255,255,0.03)" if n == 239 else ""), numcol=("#ecebe8" if n == 239 else "#7a7c85")) for n, t in R_CODE)
    cursor = f'<div style="position:absolute;left:96px;top:42px;width:8px;height:16px;background:{ACCENT}"></div>'
    mcp_plug = '<span title="MCP server on" style="display:inline-flex;align-items:center;justify-content:center;width:24px;height:24px"><svg width="12" height="12" viewBox="0 0 16 16" fill="none" stroke="#a6d189" stroke-width="1.5" stroke-linecap="round"><path d="M6 2v3.5M10 2v3.5M4.5 5.5h7v2.3a3.5 3.5 0 0 1-7 0zM8 11.3V14"/></svg></span>'
    if has_header_bar:
        ml = (f'<div style="height:32px;flex:none;padding:0 16px;background:#222329;display:flex;align-items:center;gap:8px;font-size:12px">'
              f'<span style="padding:2px 6px;border-radius:4px;background:#8caaee;color:#1e1f24;font-weight:600">NORMAL</span>'
              f'<span style="color:#8f8d88">main</span><span style="flex:1"></span>'
              f'{mcp_plug}<span style="color:#8f8d88">elixir</span><span style="color:#8f8d88">239:32</span></div>')
    else:
        ml = (f'<div style="height:32px;flex:none;padding:0 16px;background:#222329;display:flex;align-items:center;gap:8px;font-size:12px">'
              f'<span style="padding:2px 6px;border-radius:4px;background:#8caaee;color:#1e1f24;font-weight:600">NORMAL</span>'
              f'<span style="color:#ecebe8;font-weight:600">minga</span>'
              f'<span style="color:#8f8d88">main</span>'
              f'<span style="display:inline-flex;align-items:center;gap:4px;color:#ecebe8;font-weight:600"><span style="width:6px;height:6px;border-radius:50%;background:#ef9f76"></span>1</span>'
              f'<span style="flex:1"></span>'
              f'<span style="color:#8f8d88">▤ 2</span>{mcp_plug}<span style="color:#8f8d88">elixir</span><span style="color:#8f8d88">239:32</span></div>')
    return jumpbar_v2() + f'<div style="position:relative;flex:1;min-height:0">{area(rows)}{cursor}</div>' + ml

def gtkwin_v2(kind, w=440, h=300):
    shell = f"width:{w}px;height:{h}px;flex:none;overflow:hidden;display:flex;flex-direction:column;background:#1e1f24;color:#ecebe8;font-family:{UI};font-size:13px"
    if kind == "gnome":
        return f'<div style="{shell};border-radius:12px;border:1px solid #2e3038;box-shadow:0 10px 30px rgba(0,0,0,0.45)">{headerbar_v2(True)}{body_v2(True)}</div>'
    if kind == "kde":
        return f'<div style="{shell};border-radius:6px 6px 0 0;border:1px solid #3daee9;box-shadow:0 10px 30px rgba(0,0,0,0.45)">{kwinbar_plain()}{body_v2(False)}</div>'
    return f'<div style="{shell};border:2px solid {ACCENT};border-radius:0">{body_v2(False)}</div>'

frames = row3(
    ("GNOME (Frame::HeaderBar)", "has_header_bar = true: clickable minga ⌄, Radius.md Project+Agents control, Nodes, 3 pane toggles + close divider; persistent 32 px Jump Bar; decluttered modeline", gtkwin_v2("gnome")),
    ("KDE Plasma (Frame::Desktop)", "has_header_bar = false: KWin draws the frame; persistent 32 px Jump Bar stays; modeline automatically carries Project, Agents, and Nodes fallback", gtkwin_v2("kde")),
    ("Tiled (Frame::Desktop)", "has_header_bar = false: no title bar at all; 32 px Jump Bar meets compositor border; modeline carries Project, Agents, and Nodes fallback", gtkwin_v2("tiled")))
write("Linux_WindowFrame.dc.html", page(
    "Linux: the window frame", ("The window frame on Linux", "has_header_bar switches window-scoped chrome between GtkHeaderBar and the modeline fallback"),
    [("Three desktops", "every desktop keeps the persistent 32 px Jump Bar; only the window frame and fallback modeline change", frames)],
    note("Frame::HeaderBar (has_header_bar = true)", "GNOME and other client-side desktops render the 38 px GtkHeaderBar with clickable <code>minga ⌄</code> (toggles root which-key), the centered 24 px <code>Radius.md</code> Project and Agents segmented control, <code>[server] N</code> Connected Nodes popover trigger, and three 24×24 px Cairo-vector pane toggles separated from native close by a 1 px × 14 px divider with 8 px padding each side. Project, Agents, and Nodes are omitted from the modeline so nothing repeats.", 430)
    + note("Frame::Desktop (has_header_bar = false)", "KDE Plasma (KWin), X11, and tiling compositors (Hyprland, Sway, i3) draw no app header bar. Every pane still shows the persistent 32 px Jump Bar, and the modeline automatically restores Project, Agents, and Connected Nodes (when N &gt; 0 or degraded). Mode pill stays the mouse front door to which-key.", 430)
    + note("Focus &amp; Orca", "All header-bar buttons set <code>focus_on_click(false)</code> and <code>can_focus(false)</code> so editor and IME focus are never stolen. A window-level Orca announcer owns <code>needs_you</code> speech regardless of header bar vs modeline placement. Icons use Cairo vectors, never desktop symbolic icon themes.", 380)))

# ===== 2. Linux_FocusLost
fl = row3(
    ("GNOME, focused", "solid cursor, live chrome, header bar title at full weight", gtkwin("gnome", True)),
    ("GNOME, focus lost", "hollow cursor, chrome at rest; GTK dims the header bar itself", gtkwin("gnome", False)),
    ("Tiled, focus lost", "hollow cursor; the window manager's border loses its accent", gtkwin("tiled", False)))
write("Linux_FocusLost.dc.html", page(
    "Linux: the app lost focus", ("Focus lost on Linux", "a state, not a place: the window shows where you were and waits"),
    [("windows.focus_lost", "the same rule as Batch8_windows_focus_lost; only the frame differs", fl)],
    note("What Minga draws", "The hollow cursor and the resting chrome, exactly as on macOS. The frame's unfocused look belongs to whoever draws the frame: GTK's backdrop state for the header bar, KWin's inactive decoration on KDE, the window manager's inactive border when tiled. Minga never draws its own focus border.", 520)
    + note("Exits", '<div><code>focus returns</code> &nbsp;→&nbsp; <span class="t">the scenario you were in, unchanged</span></div><div style="margin-top:8px">A needs-you notice while focus is away becomes a desktop notification; see <code>Linux_NeedsYou</code>.</div>', 420)))

# ===== 3. Linux_NeedsYou
def gnome_banner():
    return (f'<div style="width:400px;padding:12px 14px;border-radius:14px;background:#2b2c33;border:1px solid rgba(255,255,255,0.08);box-shadow:0 10px 30px rgba(0,0,0,0.5);font-family:{UI};display:flex;gap:12px;align-items:flex-start">'
            f'<span style="width:32px;height:32px;border-radius:8px;background:#3a3c44;flex:none"></span>'
            f'<div><div style="font-size:12px;color:#8f8d88">Minga · now</div><div style="font-weight:700;font-size:13.5px;margin-top:2px">Minga needs you</div>'
            f'<div style="font-size:12.5px;color:#c9c7c2;margin-top:2px">A task is waiting for your answer.</div></div></div>')
def corner_popup():
    return (f'<div style="width:320px;padding:10px 12px;border-radius:6px;background:#22232a;border:2px solid #4a4c55;font-family:{UI};font-size:12.5px">'
            f'<div style="font-weight:700">Minga needs you</div><div style="color:#c9c7c2;margin-top:2px">An agent is waiting for your answer.</div></div>')
def taskbar():
    seg = lambda t, on=False: f'<span style="padding:0 10px;height:100%;display:flex;align-items:center;{"background:#33343c;color:#ecebe8" if on else "color:#8f8d88"}">{t}</span>'
    return (f'<div style="width:520px;height:26px;display:flex;align-items:center;background:#15161a;border:1px solid #2e3038;font-family:{UI};font-size:12px">'
            f'{seg("1")}{seg("2", True)}{seg("3")}<span style="flex:1"></span><span style="padding:0 12px;color:#c9c7c2">Minga needs you · retry.ex</span></div>')
ny = row3(
    ("GNOME", "the portal notification: no buttons; clicking it raises Minga and opens Agents", gnome_banner()),
    ("mako, dunst, swaync", "the same two lines; these daemons hide action buttons by default, so the design never needs one", corner_popup()),
    ("Window title", "while a task needs you, the title leads with it, so taskbars and tiling bars show it", taskbar()))
write("Linux_NeedsYou.dc.html", page(
    "Linux: Minga needs you", ("Minga needs you, on Linux", "the same words as macOS, and nothing to answer outside Minga"),
    [("In the background", "only needs-you escalates, and nothing steals focus", ny)],
    note("Same rule as macOS", "The notification says “Minga needs you” and “An agent is waiting for your answer.” with no project, task, tool or path. Approve and Deny exist only inside Minga, so a notification daemon that drops buttons loses nothing. Answering withdraws the notification. Agent completion posts nothing.", 440)
    + note("Instead of the Dock", "Linux has no Dock badge or bounce. The title prefix (“Minga needs you · retry.ex”) is the badge: GNOME's window list, KDE's task manager, Waybar and i3bar all show it. It goes away when nothing needs you. Clicking the notification asks the desktop to raise Minga; GNOME may show “Minga is ready” instead, which is the desktop's call.", 440)
    + note("No hold-to-reveal", "macOS reveals shortcuts while you hold ⌘. Linux has no equivalent: Vim users hold Ctrl constantly, and the desktop owns Super. Which-key and the transient surfaces already show every key.", 380)))

# ===== 4. Linux_Keys
def ktable(title, rows, w=440, mac=True):
    first = lambda a: f'<td style="padding:4px 10px 4px 0;font-family:{MONO};color:#8f8d88;white-space:nowrap">{a}</td>' if mac else ''
    tr = "".join(f'<tr>{first(a)}<td style="padding:4px 10px 4px 0;font-family:{MONO};color:#b98cf0;font-weight:700;white-space:nowrap">{b}</td>'
                 f'<td style="padding:4px 0;color:#c9c7c2">{c}</td></tr>' for a, b, c in rows)
    head = '<tr><td style="color:#6a6c74;font-size:11px;padding-bottom:4px">macOS</td><td style="color:#6a6c74;font-size:11px;padding-bottom:4px">Linux</td><td></td></tr>' if mac else ''
    return (f'<div style="width:{w}px;border:1px solid rgba(255,255,255,0.08);border-radius:10px;padding:10px 14px;background:#1a1b20;font-size:12.5px">'
            f'<div style="font-weight:700;margin-bottom:6px">{title}</div><table style="border-collapse:collapse">{head}{tr}</table></div>')
vim = ktable("Default profile: the binding the ⌘ alias points at", [
    ("⌘K", ":", "Run a command by name"),
    ("⌘S", "⌃S  SPC f s", "Save"),
    ("⌘Z", "u", "Undo your own edits"),
    ("⌘W", "SPC w d  :q", "Close the window"),
    ("⌘Q", "SPC q q", "Quit Minga"),
    ("⌘.", "SPC a s", "Stop Minga; ⌃C in the composer also stops a running turn"),
    ("⌘1 to ⌘4", "SPC 1 to SPC 4", "Pinned files"),
    ("⌘[  ⌘]", "⌃O  ⌃I", "Back and forward"),
    ("⌘↩", "↩", "Send (composer Normal mode, Submit on a question card)"),
    ("⌥↩", "⌥↩", "Queue the next message; SPC a q f from Normal"),
])
cua = ktable("CUA profile and Diff Review: the ⌃ twins in ADR-0007", [
    ("⌘C  ⌘X  ⌘V", "⌃C  ⌃X  ⌃V", "Copy, cut, paste"),
    ("⌘Z  ⇧⌘Z", "⌃Z  ⌃Y", "Undo, redo"),
    ("⌘A", "⌃A", "Select all"),
    ("⌘P", "⌃P", "Find a file"),
    ("⇧⌘P", "⌃⇧P", "Command palette"),
    ("⌘N  ⇧⌘N", "⌃N  ⌃⇧N", "New buffer, new project"),
    ("⌘B", "⌃B", "Toggle File Tree"),
    ("⇧⌘R", "⌃⇧R", "Review Minga's edits"),
    ("⌘O", "—", "Open… (macOS only)"),
    ("⌘↩  ⌘⌫", "⌃↩  ⌃⌫", "Keep or reject the hunk"),
    ("⇧⌘↩  ⇧⌘⌫", "⌃⇧↩  ⌃⇧⌫", "Keep or reject every hunk"),
])
clip = ktable("Every profile, every mode: the Linux clipboard", [
    ("", "⌃⇧C  ⌃⇧V", "Copy and paste, as in every Linux terminal; handled by the frontend before the keymap"),
    ("", "select, middle-click", "The primary selection"),
], w=440, mac=False)
never = ktable("Never on Linux", [
    ("", "Super", "The desktop owns it. Super still works as ⌘ where the desktop passes it through, but nothing depends on it"),
    ("", "⌃⇧ + punctuation", "Layout-dependent: ⌃⇧. is ⌃> on a US keyboard and ⌃: on a German one"),
    ("", "⌃⇧Z", "Redo everywhere else on Linux; Minga gives it no meaning"),
    ("", "⌃⇧U  ⌃⇧E  ⌃Space", "Input methods (IBus Unicode entry and emoji, Fcitx5)"),
], w=440, mac=False)
write("Linux_Keys.dc.html", page(
    "Linux: keys", ("Keys on Linux", "the terminal's keys: no ⌘ alias, so each action uses the binding the alias points at"),
    [("Where each ⌘ alias goes", "the macOS column is the alias; the Linux column is the key every frontend already has",
      f'<div style="display:flex;gap:20px;align-items:flex-start">{vim}<div style="display:flex;flex-direction:column;gap:16px">{cua}{clip}</div>{never}</div>')],
    note("Why", "Key grammar rule 5 makes every ⌘ key an alias of a binding that needs no modifier, and ADR-0007 already gives each CUA ⌘ chord its ⌃ twin for the terminal. So Linux needs no third set of keys: someone on Linux types the same keys in the GTK window as in the TUI. The only Linux additions are the terminal clipboard chords.", 620)
    + note("Omarchy, Toshy, Kinto", "These remap Super+C and Super+V to ⌃C and ⌃V, which in Vim Normal mode are not copy and paste. Listing Minga's window class, <code>dev.mingacode.Minga</code>, with the terminals makes them send ⌃⇧C and ⌃⇧V instead.", 520)))
