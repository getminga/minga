"""Batch 10: remote hosts drawer, empty/confirm lifecycle, and remote task attribution (#5334).

Writes three paired macOS + TUI boards:
  - Batch10_minga_hosts.dc.html: *minga-hosts* drawer (SPC a h) showing one explicit action per destination.
  - Batch10_minga_hosts_empty.dc.html: empty state with setup guidance and refresh action.
  - Batch10_minga_hosts_tasks.dc.html: *minga-tasks* with quiet remote host attribution, mixed Linux/macOS subagents, optional update notice, and calm resting modeline.
"""
import os as _os
TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
import os
S = TOOLS
src = open(S + "/batch1/b1.py").read()
head = src[:src.index("# ===== 1.")]
os.environ.setdefault("OUT_DIR", S + "/batch10/out")
exec(head)
OUT = os.environ["OUT_DIR"]; os.makedirs(OUT, exist_ok=True)


def st_host(kind, size=14):
    if kind == "Online":
        body = f'<circle cx="8" cy="8" r="3.6" fill="{DN}"/>'
    elif kind == "Offline":
        body = '<circle cx="8" cy="8" r="3" fill="none" stroke="#6d6f78" stroke-width="1.6"/>'
    else:
        return B.st(kind, size)
    return f'<svg width="{size}" height="{size}" viewBox="0 0 16 16" aria-label="{kind}" style="flex:none">{body}</svg>'


def modeline_hosts(mode="NORMAL", file="chrome_state.ex", minga=None, problem=None, right="Elixir", pos="240:31"):
    branch = '<span style="color:#8f8d88">main</span><span style="color:#8f8d88">+11</span>'
    m = seg(minga) if minga else ""
    p = seg(problem) if problem else ""
    f = seg(f'<span style="color:#ecebe8;font-weight:600">{file}</span>') if file else ""
    return f'''<div style="height:26px;flex:none;display:flex;align-items:center;background:#25262c;border-top:1px solid rgba(255,255,255,0.07);font-size:12px;color:#a5a39e">
{mode_pill(mode)}{f}{seg(branch)}{m}{p}<span style="flex:1"></span>{seg(right) if right else ""}{seg(f'<span style="font-family:ui-monospace,monospace;font-size:11.5px">{pos}</span>',"padding-right:14px")}</div>'''


# ===== 1. Batch10_minga_hosts: *minga-hosts* drawer (SPC a h)
def hosts_panel(body, height, *, empty=False, typing=False):
    groups = ""
    actions = '<span>Refresh <kbd>R</kbd></span><span>× close <kbd>q</kbd></span>'
    if typing:
        groups = ('<span style="color:#6cb8f5;border:1px solid #6cb8f5">All (4)</span>'
                  '<span>Upgrade Required (0)</span><span>Connected (1)</span>')
        actions = '<span>Refresh</span><span>× close</span><kbd>↩</kbd> finish <kbd>esc</kbd> clear'
    elif empty:
        groups = '0 hosts'
    else:
        actions = '<span>Filter <kbd>/</kbd></span>' + actions + '<kbd>j/k</kbd> move <kbd>c</kbd> Connect'
    return f'''<div style="flex:none;height:{height}px;background:#23242a;border-top:1px solid #5b9bd5;display:flex;flex-direction:column">
<style>.hosts-head{{height:42px;display:flex;align-items:center;gap:10px;padding:0 16px;font-size:12px;color:#c9c7c2;border-bottom:1px solid #414559}}
.hosts-head b{{color:#ecebe8;font-size:13px}}.hosts-head span{{border-radius:6px;padding:5px 8px;background:#30323b}}.hosts-head kbd{{font:11px ui-monospace,monospace}}.hosts-head span kbd{{color:#6cb8f5}}</style>
<div class="hosts-head"><b>Remote Hosts</b>{groups}<div style="flex:1"></div>{actions}</div>
<div style="flex:1;min-height:0;position:relative">{body}</div></div>'''


def host_row(name, mark, status, *actions, selected=False):
    edge = f"box-shadow:inset 2px 0 {R}" if mark == "Failed" else ""
    if selected:
        edge = "box-shadow:inset 2px 0 #6cb8f5;background:rgba(108,184,245,0.12)"
    controls = "".join(f'<span style="color:#c9c7c2">{action}</span>' for action in actions)
    return (f'<div style="display:flex;align-items:center;padding:9px 16px;gap:14px;{edge}">'
            f'{st_host(mark)}<b style="width:160px">{name}</b>'
            f'<span style="flex:1;color:#a5a39e">minga@{name}.example</span>'
            f'<span style="color:{R if mark == "Failed" else GR}">{status}</span>{controls}</div>')


def gen_hosts_drawer():
    hosts = [
        ("build", "Offline", "c", "Connect"),
        ("notebook", "Connecting", "p", "Cancel"),
        ("studio", "Online", "d", "Disconnect"),
        ("basement", "Failed · Check the address and retry.", "r", "Retry"),
    ]
    rows = "".join([
        host_row("studio", "Online", "Online · Status unavailable", "d Disconnect", "m Messages", "s Start Agent"),
        host_row("basement", "Failed", "Failed · Check the address, server and cookie.", "r Retry"),
        host_row("build", "Offline", "Offline", "c Connect", selected=True),
        host_row("notebook", "Working", "Connecting", "p Cancel"),
    ])
    panel = hosts_panel(rows, 205)
    mac = macwin(editor_area(code(3, minga="none", dim=True)) + panel + modeline_hosts(), h=320)
    variants = (f'<span style="float:right;display:flex;align-items:center;gap:8px">'
                f'{st_host("Working")} Online · Checking status…　　 {st_host("Online")} Online · Last known status</span>')
    query = ('<div style="color:#ecebe8;margin:5px 16px;padding:4px 8px;background:#141519;'
             'border:1px solid #6cb8f5;border-radius:6px;font-size:13px"><span style="float:right">×</span>book</div>')
    mac += ('<div class="lab" style="margin-top:12px"><b>Filter active · /</b>　Return keeps the filter and moves to the results. '
            'Esc clears the query. While typing, letters go to the field, not to host actions.</div>')
    mac += hosts_panel(query + host_row("notebook", "Working", "Connecting", "Cancel"), 118, typing=True)
    g = G.Grid(128, 20)
    tcode(g, 19, minga="none", dim=True)
    d = G.Grid(118, 12, bg=G.SURF)
    d.box(0, 0, 12, 118, G.FOCUS, G.SURF, title=[("Remote Hosts", G.TXT, "b")],
          bottom=[("/", G.TXT), (" Filter  ", G.DIM), ("R", G.TXT), (" Refresh  ", G.DIM), ("q", G.TXT), (" close", G.DIM)])
    for n, (name, status, key, action) in enumerate(hosts):
        endpoint = "minga@" + name + ".example"
        d.segs(2+n*2, 4, [(f"{name:<18} {endpoint:<32} {status:<40}", G.TXT), (f"{key} {action}", G.BLUE)])
    g.blit(d, 4, 5); g.shadow(4, 5, 12, 118)
    tmode(g, 19, "NORMAL", [(" Remote Hosts ", G.TXT, "#30313a", "b")], right=" 1:1 ")
    tui = tterm(g, "TUI: Remote Hosts drawer", "same selected host and keys")

    write("Batch10_minga_hosts.dc.html", board(
        "Batch 10: *minga-hosts* drawer",
        ("macOS and GTK · SPC a h", variants + "Remote Hosts: select a destination, then connect. Closing the drawer never connects."),
        mac,
        ("TUI · SPC a h", "same layout on a cell grid"),
        tui,
        [("/", "Filter"), ("R", "Refresh"), ("c", "Connect"), ("p", "Cancel"), ("r", "Retry"),
         ("d", "Disconnect"), ("m", "Messages"), ("s", "Start Agent"), ("q / esc", "Close")],
        "Disconnect leaves work running on the server.",
    ))


# ===== 2. Batch10_minga_hosts_empty: empty state and setup guidance
def gen_hosts_empty():
    es = es_body(
        "No remote hosts configured.",
        "Run minga remote setup user@host in a terminal, then refresh.",
        [("r", "Retry")],
    )
    drw = hosts_panel(es, 176, empty=True)

    ml = modeline_hosts(file="chrome_state.ex", minga=None, problem=None)
    mac = macwin(editor_area(code(7, minga="none", dim=True)) + drw + ml, h=398)

    g = G.Grid(128, 20)
    tcode(g, 19, minga="none", dim=True)
    d = G.Grid(118, 12, bg=G.SURF)
    d.box(0, 0, 12, 118, G.FOCUS, G.SURF,
          title=[("*minga-hosts*", G.SUB), ("  Remote Hosts", G.TXT, "b")],
          right=[("0 hosts", G.DIM)],
          bottom=[("R", G.TXT), (" refresh  ", G.DIM), ("q", G.TXT), (" close", G.DIM)],
          bottom_right=[("SPC a h", G.FAINT)])
    d.segs(2, 4, [("No remote hosts configured.", G.TXT, None, "b")])
    d.segs(3, 4, [("Run minga remote setup user@host in a terminal, then refresh.", G.SUB)])
    d.bgrow(5, 4, 42, "#2c3e57")
    d.segs(5, 5, [("r", "#12304a", G.BLUE, "b"), ("   Retry", G.TXT, "#2c3e57")])
    g.blit(d, 4, 5); g.shadow(4, 5, 12, 118)
    tmode(g, 19, "NORMAL", [(" *minga-hosts* ", G.TXT, "#30313a", "b")], right=" 1:1 ")
    tui = tterm(g, "TUI: empty state", "same setup guidance")
    write("Batch10_minga_hosts_empty.dc.html", board(
        "Batch 10: Remote Hosts empty state",
        ("macOS and GTK · Empty state", "Set up a host in a terminal, then refresh."), mac,
        ("TUI · Empty state", "same setup guidance"), tui,
        [("r / ↩", "Read the registry again"), ("q / esc", "Close")],
        "A registry error gives recovery steps instead of claiming the list is empty.",
    ))


# ===== 3. Batch10_minga_hosts_tasks: remote task attribution + quiet modeline
def gen_hosts_tasks():
    t1 = f'''<div style="padding:8px 16px 8px 14px;border-bottom:1px solid rgba(255,255,255,0.04);display:flex;align-items:center;gap:10px">
      {B.st("Done", 14)}
      <span style="color:#ecebe8;width:360px">Add tests for the usage-limit classifier</span>
      <span style="color:{DN};font-size:12px">Done · 2 files to review</span>
      <span style="flex:1"></span>
      <span style="font-size:12px;margin-right:18px"><span style="font-family:ui-monospace,monospace;font-weight:700;color:#c9c7c2">↩</span> <span style="color:#8f8d88">Review</span></span>
      <span style="color:#7a7c85;font-size:11.5px;width:30px;text-align:right">4m</span>
    </div>'''

    t2 = f'''<div style="background:#282a33;box-shadow:inset 2.5px 0 0 {P};padding:8px 16px 8px 14px;border-bottom:1px solid rgba(255,255,255,0.04)">
      <div style="display:flex;align-items:center;gap:10px">
        {B.st("Working", 14)}
        <span style="font-weight:600;color:#ecebe8;width:360px">Implement SSH remote bootstrapper (#5328)</span>
        <span style="color:{P};font-size:12px">Running mix test · step 2 of 3</span>
        <span style="color:#8f8d88;font-size:12px">· on basement</span>
        <span style="flex:1"></span>
        <span style="font-size:12px;margin-right:18px"><span style="font-family:ui-monospace,monospace;font-weight:700;color:#c9c7c2">i</span> <span style="color:#8f8d88">Inspect</span></span>
        <span style="color:#7a7c85;font-size:11.5px;width:30px;text-align:right">2m</span>
      </div>
      <div style="margin-top:6px;padding-left:20px;display:flex;flex-direction:column;gap:5px;font-size:12px">
        <div style="display:flex;align-items:center;gap:8px">
          <span style="color:#5f616a;font-family:ui-monospace,monospace">├─</span>
          {B.st("Working", 13)}
          <span style="color:#dcdce2;width:326px">Run Elixir + Go + Zig verification suite</span>
          <span style="color:{P}">Working · 142 tests</span>
          <span style="color:#8f8d88">· basement</span>
        </div>
        <div style="display:flex;align-items:center;gap:8px">
          <span style="color:#5f616a;font-family:ui-monospace,monospace">└─</span>
          {B.st("Done", 13)}
          <span style="color:#c9c7c2;width:326px">Verify macOS Swift build &amp; Storyboard</span>
          <span style="color:{DN}">Done · 0 warnings</span>
          <span style="color:#7a7c85">· local</span>
        </div>
      </div>
    </div>'''

    toast = '''<div style="position:absolute;right:16px;top:12px;width:380px;background:#262830;border:1px solid rgba(255,255,255,0.1);border-radius:8px;padding:10px 14px;box-shadow:0 8px 24px rgba(0,0,0,0.4);font-size:12px">
      <div style="display:flex;align-items:center;gap:8px">
        <span style="font-weight:600;color:#ecebe8">basement is one version behind</span>
        <span style="flex:1"></span>
        <span style="color:#7a7c85;font-size:11px">esc</span>
      </div>
      <div style="color:#a5a39e;margin-top:3px">Running 0.1.0-dev.142 (local is 0.1.0-dev.143).</div>
      <div style="margin-top:8px;display:flex;gap:14px">
        <span style="color:#6cb8f5;font-weight:600">Upgrade when idle</span>
        <span style="color:#a5a39e">Open Hosts (SPC a h)</span>
      </div>
    </div>'''

    counts = f'<span style="color:{P};font-size:11.5px">◐ 1 working</span><span style="color:{DN};font-size:11.5px">● 1 done</span>'
    hints = " &nbsp; ".join([hint("j/k", "move"), hint("i", "inspect"), hint("x", "stop"), hint("q", "close")])
    drw = drawer(("*minga-tasks*", "Agents"), counts, hints, t1 + t2, h=188, focus=True)

    ml = modeline_hosts(
        minga=f'{B.st("Working", 13)}<span style="color:#b98cf0">Minga</span><span style="color:#c9c7c2">working on basement</span><span style="color:#8f8d88">2/3</span>',
        problem=None,
    )
    ed = f'<div style="flex:1;min-height:0;overflow:hidden;padding-top:6px;font-family:ui-monospace,\'SF Mono\',Menlo,monospace;font-size:13px;color:#c9c7c2;position:relative">{code(9, minga="pending", dim=True)}{toast}</div>'
    mac = macwin(ed + drw + ml, h=398)

    g = G.Grid(128, 20)
    tcode(g, 19, minga="pending", dim=True)
    d = G.Grid(118, 12, bg=G.SURF)
    d.box(0, 0, 12, 118, G.FOCUS, G.SURF,
          title=[("*minga-tasks*", G.SUB), ("  Agents", G.TXT, "b")],
          right=[("◐ 1 working", G.PURPLE), ("  ", G.SUB), ("● 1 done", G.GREEN)],
          bottom=[("j/k", G.TXT), (" move  ", G.DIM), ("i", G.TXT), (" inspect  ", G.DIM), ("x", G.TXT), (" stop  ", G.DIM), ("q", G.TXT), (" close", G.DIM)],
          bottom_right=[("SPC a l", G.FAINT)])
    d.segs(2, 3, [("● ", G.GREEN), ("Add tests for the usage-limit classifier        ", G.TXT), ("Done · 2 files to review", G.GREEN)])
    d.put(2, 112, "4m", G.DIM)
    d.put(3, 3, "─" * 112, "#2c2d34")
    SEL = "#282a33"
    for y in (4, 5, 6):
        d.bgrow(y, 1, 116, SEL)
        d.put(y, 1, "▌", G.PURPLE, SEL)
    d.segs(4, 3, [("◐ ", G.PURPLE), ("Implement SSH remote bootstrapper (#5328)       ", G.TXT, None, "b"), ("Running mix test · 2/3 ", G.PURPLE), ("· on basement", G.DIM)])
    d.put(4, 112, "2m", G.DIM, SEL)
    d.segs(5, 5, [("├─ ", G.FAINT), ("◐ ", G.PURPLE), ("Run Elixir + Go + Zig verification suite    ", G.TXT), ("Working · 142 tests ", G.PURPLE), ("· basement", G.DIM)])
    d.segs(6, 5, [("└─ ", G.FAINT), ("● ", G.GREEN), ("Verify macOS Swift build & Storyboard       ", G.SUB), ("Done · 0 warnings ", G.GREEN), ("· local", G.FAINT)])
    g.blit(d, 6, 5); g.shadow(6, 5, 12, 118)
    tmode(g, 19, "NORMAL", [
        (" *minga-tasks* ", G.TXT, "#30313a", "b"),
        (" ◐ 1 working ", G.PURPLE, "#25262c"),
    ], right=" 2:1 ")
    tui = tterm(g, "TUI: tasks with remote host attribution", "local tasks show no host tag; remote tasks append muted '· basement'")

    write("Batch10_minga_hosts_tasks.dc.html", board(
        "Batch 10: Remote tasks & quiet modeline",
        ("macOS · *minga-tasks* + Optional update notice", "Quiet muted host suffix on remote tasks; calm resting modeline with no green connected pill"),
        mac,
        ("TUI · *minga-tasks*", "mixed Linux remote and macOS local subagents in one tree"),
        tui,
        [("i / ↩", "minga.subagent_peek"), ("SPC a h", "minga.hosts.list"), ("esc", "Dismiss optional update notice")],
        "Local-only tasks carry zero host clutter. Optional version drift uses one dismissible notification, never a permanent modeline slot.",
    ))


gen_hosts_drawer()
gen_hosts_empty()
gen_hosts_tasks()
