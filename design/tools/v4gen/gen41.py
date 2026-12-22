exec(open('base41.py').read())
MONO="ui-monospace,'SF Mono',Menlo,monospace"

def code41(n=None, you_line=235, minga_line=236, cursor_msg=True):
    out=[]
    rows=CODE if n is None else CODE[:n]
    for num,flag,mark,text,extra in rows:
        sign=''
        # Diagnostics never take the sign column (docs/design/marks.md, Diagnostics).
        cur=''; bg=''
        if num==minga_line:
            cur=f'<span style="display:inline-block;width:2px;height:16px;background:{P};vertical-align:-3px;margin-left:1px"></span><span style="margin-left:6px;padding:0 6px;border-radius:4px;background:{P};color:#fff;font-family:-apple-system,sans-serif;font-size:10.5px;line-height:16px;vertical-align:1px">Minga</span>'
        if num==you_line:
            bg='background:rgba(255,255,255,0.035);'
            cur+=f'<span style="display:inline-block;width:8px;height:17px;background:#6cb8f5;opacity:0.85;vertical-align:-4px;margin-left:1px"></span>'
        numc = "#c9c7c2" if num==you_line else "#7a7c85"
        out.append(f'<div class="ln" style="{bg}"><span class="num" style="color:{numc}">{num}</span><span class="sign">{sign}</span><span class="bar">{mark}</span><span class="code">{text}{cur}</span></div>')
    return "\n".join(out)

def pill(mode="NORMAL", col="#6cb8f5", bg="rgba(26,149,242,0.22)"):
    return f'<span style="margin-left:8px;display:flex;align-items:center;padding:1px 9px;border-radius:9px;background:{bg};color:{col};font-weight:700;font-size:10.5px;letter-spacing:0.04em">{mode}</span>'
def errbar(): return f'<span style="display:inline-block;width:3px;height:11px;border-radius:1.5px;background:{R}"></span>'
def warnbar(): return '<span style="display:inline-block;width:3px;height:11px;border-radius:1.5px;box-shadow:inset 0 0 0 1.2px #d8c08a;box-sizing:border-box"></span>'
def needs(href="V41Tasks.dc.html", compact=False):
    label = "1" if compact else "1 needs you"
    return seg(f'<a href="{href}" style="display:flex;align-items:center;gap:6px;color:{A};font-weight:600">{st("Needs you",13)}<span>{label}</span></a>')
def mline(level=0, mode="NORMAL", file="chrome_state.ex", dirty=True, change=True, pending=None, minga_here=True, minga_segment=True):
    # level 0 full, 1 drop filetype+position, 2 also git + compact agent counts
    parts=[pill(mode)]
    if pending:
        parts.append(seg(f'<span style="font-family:{MONO};color:#ecebe8">{pending}</span><span style="color:#8f8d88">waiting for a key</span>'))
        right=seg('<span>Elixir</span>')+sep()+seg(f'<span style="font-family:{MONO};font-size:11.5px">Ln 235, Col 3</span>','padding-right:14px')
        return f'<div style="height:28px;flex:none;display:flex;align-items:center;background:#25262c;font-size:12px;color:#a5a39e">{"".join(parts)}<span style="flex:1"></span>{right}</div>'
    f=f'<span style="color:#ecebe8;font-weight:600;font-size:13px">{file}</span>'+(f'<span style="color:#6cb8f5">●</span>' if dirty else '')
    parts.append(seg(f)); parts.append(sep())
    if change: parts.append(seg(f'<span style="color:#b98cf0">Minga\'s edit 1 of 2</span>' if level<2 else f'<span style="color:#b98cf0">edit 1 of 2</span>')); parts.append(sep())
    if level<2:
        branch='<svg width="11" height="11" viewBox="0 0 16 16" aria-hidden="true"><circle cx="4" cy="3.5" r="2" fill="none" stroke="#8f8d88" stroke-width="1.5"/><circle cx="4" cy="12.5" r="2" fill="none" stroke="#8f8d88" stroke-width="1.5"/><circle cx="12" cy="5.5" r="2" fill="none" stroke="#8f8d88" stroke-width="1.5"/><path d="M4 5.5 L4 10.5 M12 7.5 C12 10 4 9 4 10.5" fill="none" stroke="#8f8d88" stroke-width="1.5"/></svg>'
        parts.append(seg(f'{branch}<span>main</span>')); parts.append(sep())
        parts.append(needs(compact=False)); parts.append(sep())
        if minga_segment:
            parts.append(seg(f'{st("Working",13)}<span style="color:#b98cf0">1 working</span>')); parts.append(sep())
    else:
        parts.append(needs(compact=True)); parts.append(sep())
        if minga_segment:
            parts.append(seg(f'{st("Working",13)}<span style="color:#b98cf0">1</span>')); parts.append(sep())
    parts.append(seg(f'{errbar()}<span style="color:{R}">1</span><span style="width:6px"></span>{warnbar()}<span style="color:#c9c7c2">1</span>'))
    right=''
    if level==0:
        right=seg('<span>Elixir</span>')+sep()+seg(f'<span style="font-family:{MONO};font-size:11.5px">Ln 235, Col 3</span>','padding-right:14px')
    return f'<div style="height:28px;flex:none;display:flex;align-items:center;background:#25262c;font-size:12px;color:#a5a39e;overflow:hidden">{"".join(parts)}<span style="flex:1"></span>{right}</div>'

NOTE='border:1px dashed rgba(255,255,255,0.22);border-radius:10px;background:rgba(20,21,26,0.92)'

# ---------- V41Edit
ladder = f'''
<div style="position:absolute;left:28px;right:28px;bottom:46px;{NOTE};padding:12px 16px 14px">
  <div style="color:#8f8d88;font-size:11.5px;font-style:italic;margin-bottom:10px">Board note, not UI: the same modeline as the window narrows. Filetype and position go first, then git, then the session-wide Agents cluster words compact to counts (1 needs you → 1, 1 working → 1). Only the surface name uses 13 pt semibold; all agent chips share 12 pt. Mode, needs you, file, change and errors take precedence; More reveals the full facts. Single-agent buffers keep the quiet Minga cursor chip; when two or more agents are active or have pending edits in the same buffer, each agent's cursor chip carries its short goal label (truncated cleanly to free space) in the minga role.</div>
  <div style="display:flex;flex-direction:column;gap:8px">
    <div style="display:flex;align-items:center;gap:12px"><span style="width:70px;color:#8f8d88;font-size:11px;text-align:right">1440 pt</span><div style="width:1180px;border-radius:4px;overflow:hidden">{mline(0)}</div></div>
    <div style="display:flex;align-items:center;gap:12px"><span style="width:70px;color:#8f8d88;font-size:11px;text-align:right">1000 pt</span><div style="width:820px;border-radius:4px;overflow:hidden">{mline(1)}</div></div>
    <div style="display:flex;align-items:center;gap:12px"><span style="width:70px;color:#8f8d88;font-size:11px;text-align:right">700 pt</span><div style="width:560px;border-radius:4px;overflow:hidden">{mline(2)}</div></div>
  </div>
</div>'''
edit = HEAD.format(title="V4.1: editing, the modeline carries state") + titlebar() + f'''
<div style="flex:1;padding-top:16px;font-family:{MONO};font-size:13px;color:#c9c7c2;position:relative">
{code41()}
</div>
{ladder}
''' + mline(0) + TAIL
open(OUT+"V41Edit.dc.html","w").write(edit)

# ---------- V41WhichKey
GRP="#b98cf0"  # which-key group role
W="#ecebe8"; GO="#b98cf0"
WK_CSS='''
.wk-col-title{color:#8f8d88;font-size:11px;font-weight:600;text-transform:uppercase;letter-spacing:0.6px;margin:0 0 6px 0}
.wk{display:flex;align-items:center;gap:8px;height:26px;padding:0 10px;margin-bottom:6px;font-size:13px;border-radius:8px;background:rgba(255,255,255,0.055);border:1px solid rgba(255,255,255,0.10)}
.wk:last-child{margin-bottom:0}
.wk .kc{font-family:ui-monospace,'SF Mono',Menlo,monospace;font-size:11px;font-weight:600;color:#6cb8f5;flex:none}
.wk .ic{width:18px;height:14px;flex:none;display:inline-flex;align-items:center;justify-content:center;font-size:12px}
.wk .l{color:#dcdce2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.wk .g{color:#b98cf0;font-size:10px;font-weight:600;margin-left:-4px}
.wk .dot{width:6px;height:6px;border-radius:3px;background:#f2b544;box-shadow:0 0 0 2px rgba(242,181,68,0.25);display:inline-block;margin-right:4px;vertical-align:1px}
.wk .sp{flex:1;min-width:0}
.wk .n{font-size:12px;white-space:nowrap}
.wk .cmd{font-family:ui-monospace,'SF Mono',Menlo,monospace;font-size:11px;font-weight:500;color:#8f8d88}
.pill{height:24px;padding:0 11px;border-radius:999px;background:rgba(255,255,255,0.09);border:1px solid rgba(255,255,255,0.16);display:inline-flex;align-items:center;gap:4px;font-size:12px}
.pill .pk{font-family:ui-monospace,'SF Mono',Menlo,monospace;font-weight:600;color:#6cb8f5}
.pill .pl{color:#8f8d88}
.crumb{height:24px;padding:0 8px;border-radius:999px;background:rgba(255,255,255,0.09);border:1px solid rgba(255,255,255,0.16);display:inline-flex;align-items:center;gap:4px;font-size:12px}
.crumb.active{background:rgba(108,184,245,0.12);border-color:rgba(108,184,245,0.28)}
.crumb .ck{font-family:ui-monospace,'SF Mono',Menlo,monospace;font-weight:600;color:#6cb8f5}
.crumb .cl{font-size:13px;font-weight:600;color:#ecebe8}
'''
def wk_row(k, icon, ic_col, label, grp=False, note='', note_col='#8f8d88', dot=False, cmd=''):
    chev='<span class="g">›</span>' if grp else ''
    dot_html='<span class="dot"></span>' if dot else ''
    n_html=f'<span class="n" style="color:{note_col}">{dot_html}{note}</span>' if note else ''
    cmd_html=f'<span class="cmd">{cmd}</span>' if cmd else ''
    return f'<div class="wk"><span class="ic" style="color:{ic_col}">{icon}</span><span class="l">{label}</span>{chev}<span class="sp"></span>{n_html}{cmd_html}<span class="kc">{k}</span></div>'
def wk_col(title, rows, divider=True):
    st_div='border-right:1px solid rgba(255,255,255,0.06);padding-right:12px' if divider else ''
    return f'<div style="{st_div}">\n      <div class="wk-col-title">{title}</div>\n      ' + "\n      ".join(rows) + '\n    </div>'
panel=f'''
<!-- Full-width edge-to-edge docked Which-Key tray (flush above 32 pt modeline, 16 pt internal inset) -->
<div style="position:absolute;left:0;right:0;bottom:32px;background:rgba(37,38,44,0.98);border-top:1px solid rgba(255,255,255,0.18);border-radius:8px 8px 0 0;overflow:hidden;box-shadow:0 -4px 14px rgba(0,0,0,0.22)">
  <!-- 40 pt tonal header band -->
  <div style="height:40px;padding:0 16px;background:#25262c;border-bottom:1px solid rgba(255,255,255,0.12);display:flex;align-items:center;gap:6px">
    <span class="crumb"><span class="ck">SPC</span></span>
    <span style="color:#8f8d88;font-size:12px">›</span>
    <span class="crumb active"><span class="ck">a</span><span class="cl">Agent</span></span>
    <span style="color:#f2b544;font-size:12px;font-weight:500;margin-left:4px"><span class="dot"></span>1 needs you</span>
    <span style="flex:1"></span>
    <div style="display:flex;gap:8px">
      <span class="pill"><span class="pk">⌫</span><span class="pl">back</span></span>
      <span class="pill"><span class="pk">esc</span><span class="pl">close</span></span>
    </div>
  </div>
  <!-- 4-column balanced grid with subtle vertical column dividers -->
  <div style="padding:12px 16px 16px;display:grid;grid-template-columns:repeat(4,1fr);gap:24px">
    {wk_col("Agents",[wk_row("l","☰",A,"Agents",note="1 needs you",note_col=A,dot=True),wk_row("t","✦","#8f8d88","New background agent"),wk_row("i","⌕","#8f8d88","Inspect subagent"),wk_row("s","⏹","#8f8d88","Stop",cmd="⌘.")])}
    {wk_col("Agent",[wk_row("n","✦","#8f8d88","New agent"),wk_row("v","◫","#8f8d88","Agent split"),wk_row("?","?","#8f8d88","Ask about this"),wk_row("e","✎","#8f8d88","Rewrite selection"),wk_row("q","▤",GRP,"Queue",grp=True)])}
    {wk_col("Changes",[wk_row("r","✓","#8f8d88","Review agent changes",note="· 2"),wk_row("y","✓","#8f8d88","Keep Minga change"),wk_row("d","⌫","#8f8d88","Reject Minga change"),wk_row("u","⌫","#8f8d88","Reject all…")])}
    {wk_col("More",[wk_row("x","⧉",GRP,"Context",grp=True),wk_row("S","✦",GRP,"Agent",grp=True),wk_row("W","?","#8f8d88","Why this line"),wk_row("A","&lt;/&gt;","#8f8d88","Code autobiography"),wk_row("[","←","#8f8d88","Previous"),wk_row("]","→","#8f8d88","Next")],divider=False)}
  </div>
</div>'''
inset=f'''
<!-- Board note: top-level SPC with balanced 4-column docked tray (5-6 rows per column) -->
<div style="position:absolute;left:0;right:0;top:48px">
  <div style="color:#8f8d88;font-size:11.5px;font-style:italic;margin:0 0 6px 16px">Board note: top-level SPC docked edge-to-edge (4 balanced columns, 5-6 rows each). Git (SPC g) appears only with GitExtended.</div>
  <div style="border-top:1px dashed rgba(255,255,255,0.22);border-radius:8px 8px 0 0;background:rgba(20,21,26,0.94);overflow:hidden">
    <div style="height:40px;padding:0 16px;background:#25262c;border-bottom:1px solid rgba(255,255,255,0.12);display:flex;align-items:center;gap:6px">
      <span class="crumb active"><span class="ck">SPC</span><span class="cl">Leader</span></span>
      <span style="flex:1"></span>
      <div style="display:flex;gap:8px">
        <span class="pill"><span class="pk">⌫</span><span class="pl">back</span></span>
        <span class="pill"><span class="pk">esc</span><span class="pl">close</span></span>
      </div>
    </div>
    <div style="padding:12px 16px 16px;display:grid;grid-template-columns:repeat(4,1fr);gap:24px">
      {wk_col("Core",[wk_row("a","✦",A,"Agent",grp=True,note="1 needs you",note_col=A,dot=True),wk_row("s","⌕",GRP,"Search",grp=True),wk_row("c","&lt;/&gt;",GRP,"Code",grp=True,note="· 1 error",note_col=R),wk_row("f","📄",GRP,"Files",grp=True),wk_row("p","📄",GRP,"Project",grp=True)])}
      {wk_col("Workspace",[wk_row("b","❐",GRP,"Buffers",grp=True),wk_row("w","◫",GRP,"Windows",grp=True),wk_row("o","◧",GRP,"Open",grp=True),wk_row("t","⇄",GRP,"Toggles",grp=True),wk_row("m","&lt;/&gt;",GRP,"Filetype",grp=True)])}
      {wk_col("Often",[wk_row("SPC","📄","#8f8d88","Find file in project"),wk_row(",","❐","#8f8d88","Switch file"),wk_row("/","⌕","#8f8d88","Search project"),wk_row(":","›_","#8f8d88","Execute command"),wk_row(";","✦","#8f8d88","Eval expression")])}
      {wk_col("Pinned &amp; App",[wk_row("1..4","📌","#8f8d88","Pinned 1..4"),wk_row("h","?",GRP,"Help",grp=True),wk_row("q","⏻",GRP,"Quit",grp=True)],divider=False)}
    </div>
  </div>
</div>'''
wk_head = HEAD.format(title="V4.1: SPC a, which-key docked tray").replace("</style>", WK_CSS + "</style>")
wk_modeline = f'''<!-- 32 pt modeline with 16 pt side inset -->
<div style="height:32px;flex:none;display:flex;align-items:center;padding:0 16px;background:#25262c;font-size:12px;color:#a5a39e"><span style="display:flex;align-items:center;padding:2px 6px;border-radius:4px;background:rgba(26,149,242,0.22);color:#6cb8f5;font-weight:600;font-size:12px">NORMAL</span><span style="display:flex;align-items:center;gap:6px;margin-left:8px;height:100%"><span style="font-family:{MONO};color:#ecebe8">SPC a</span><span style="color:#8f8d88">waiting for a key</span></span><span style="flex:1"></span><span style="display:flex;align-items:center;gap:6px;height:100%"><span>Elixir</span></span><span style="margin-left:8px;display:flex;align-items:center;height:100%"><span style="font-family:{MONO};font-size:12px">Ln 235, Col 3</span></span></div>'''
wk = wk_head + titlebar() + f'''
<div style="flex:1;padding-top:16px;font-family:{MONO};font-size:13px;color:#c9c7c2;position:relative;opacity:0.55">
{code41()}
</div>
{panel}
{inset}
''' + wk_modeline + TAIL
open(OUT+"V41WhichKey.dc.html","w").write(wk)

# ---------- V41Tasks
def act(k,label,kc=W,lc="#c9c7c2"):
    return f'<span class="act"><span class="k" style="color:{kc}">{k}</span><span style="color:{lc}">{label}</span></span>'
def row(state,goal,words,wcol,age,actions):
    return f'''<div style="display:flex;align-items:center;gap:12px;height:30px;padding:0 24px">
  {st(state,14)}<span style="color:#ecebe8;font-weight:600;min-width:400px">{goal}</span>
  <span style="color:{wcol};min-width:300px">{words}</span>
  <span style="flex:1"></span>{actions}<span style="color:#8f8d88;width:44px;text-align:right">{age}</span></div>'''
hint=lambda k,l: f'<span><span style="font-family:{MONO};color:#c9c7c2">{k}</span> {l}</span>'
drawer=f'''
<div style="height:356px;flex:none;background:#222329;border-top:1px solid rgba(255,255,255,0.14);display:flex;flex-direction:column;font-size:13px">
  <div style="display:flex;align-items:center;gap:12px;height:36px;padding:0 24px;border-bottom:1px solid rgba(255,255,255,0.06)">
    <span style="font-weight:700">Agents</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:{A}">{st("Needs you",12)}1</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:#b98cf0">{st("Working",12)}1</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:{G}">{st("Waiting",12)}1 Waiting</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:{G}">{st("Stopped",12)}1 Stopped</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:{R}">{st("Failed",12)}1</span>
    <span style="display:inline-flex;align-items:center;gap:5px;color:{D}">{st("Done",12)}1</span>
    <span style="flex:1"></span>
    <span style="display:flex;gap:14px;color:#8f8d88;font-size:11.5px">{hint("j k","move")}{hint("/","filter")}{hint("↩","open")}{hint("x","stop task")}{hint("q","close")}</span>
  </div>
  <div style="padding:6px 0;flex:1">
    <div style="background:rgba(26,149,242,0.12);box-shadow:inset 2px 0 0 #1a95f2;padding:2px 0 12px">
      <div style="display:flex;align-items:center;gap:12px;height:30px;padding:0 24px">
        {st("Needs you",14)}<span style="color:#ecebe8;font-weight:600;min-width:400px">Add tests for the usage-limit classifier</span>
        <span style="color:{A};min-width:300px">Needs you · wants to create a file</span><span style="flex:1"></span><span style="color:#8f8d88;width:44px;text-align:right">2m</span>
      </div>
      <div style="margin-left:50px;color:#c9c7c2;line-height:20px">Create <span style="font-family:{MONO};font-size:12.5px;color:#ecebe8">test/minga_agent/usage_limit_test.exs</span> <span style="color:{D}">+86</span></div>
      <div style="margin:10px 0 0 50px">{act("y","Approve once","#6cb8f5","#ecebe8")}{act("a","Always for this session")}{act("t","This turn")}{act("n","Deny",R)}{act("=","Show diff")}{act("↩","Open agent")}</div>
    </div>
    {row("Working","Show the plan limit instead of “rate limited”","Editing chrome_state.ex · step 2 of 3","#b98cf0","4m",act("i","Inspect",W,"#8f8d88")+act("↩","Open",W,"#8f8d88"))}
    {row("Waiting","Refactor the picker sources","Waiting · rate limited, retry in 40 s",G,"9m",act("r","Retry now",W,"#8f8d88"))}
    {row("Stopped","Rename the queue buffer","Stopped",G,"now",act("r","Continue",W,"#8f8d88"))}
    {row("Failed","Run the session test suite","Failed · test run crashed",R,"11m",act("o","Output",W,"#8f8d88")+act("r","Retry",W,"#8f8d88"))}
    {row("Done","Update the agent docs for the Spine","Done · 2 files to review",D,"12m",act("↩","Review",W,"#8f8d88"))}
  </div>
</div>'''
tasks = HEAD.format(title="V4.1: Agents drawer") + titlebar() + f'''
<div style="flex:1;padding-top:16px;font-family:{MONO};font-size:13px;color:#c9c7c2;position:relative;overflow:hidden;opacity:0.7">
{code41(n=15, you_line=None, minga_line=236)}
</div>
{drawer}
''' + mline(0, file="*minga-tasks*", dirty=False, change=False, minga_here=False, minga_segment=False) + TAIL
open(OUT+"V41Tasks.dc.html","w").write(tasks)

# ---------- V41Keys
TAG={"kept":("#7fbf7a","rgba(127,191,122,0.14)"),"changed":(A,"rgba(242,181,68,0.14)"),"new":("#6cb8f5","rgba(26,149,242,0.16)")}
def tag(t):
    c,b=TAG[t]; return f'<span style="padding:0 7px;border-radius:8px;background:{b};color:{c};font-size:10.5px;font-weight:600">{t}</span>'
def table(title, rows, sub=""):
    trs=[]
    for k,a,t,ln in rows:
        lnh=f'<span style="color:#6f7078;font-family:{MONO};font-size:11px">defaults.ex:{ln}</span>' if ln else ''
        tg=tag(t) if t else ''
        trs.append(f'<div style="display:flex;align-items:center;gap:10px;height:22px"><span style="font-family:{MONO};color:#ecebe8;width:122px;flex:none;font-size:12px;white-space:nowrap">{k}</span><span style="color:#c9c7c2;flex:1;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">{a}</span>{tg}{lnh}</div>')
    s=f'<div style="color:#8f8d88;font-size:11px;margin:-4px 0 6px">{sub}</div>' if sub else ''
    return f'<div style="background:#24252b;border:1px solid rgba(255,255,255,0.06);border-radius:10px;padding:12px 14px"><div style="font-weight:700;font-size:13px;margin-bottom:8px">{title}</div>{s}{"".join(trs)}</div>'
leader=table("Leader SPC",[("SPC SPC","Find file in project","kept",122),(":","Commands, ⌘K","kept",39),("SPC ,","Switch buffer, file switcher","new",""),("SPC g g","Git status (GitExtended)","new",""),("SPC g B","Blame (GitExtended)","new",""),("SPC s u","Edit timeline (undo history)","new",""),("SPC c x","Diagnostics list","changed",""),("SPC c d","Go to definition","changed","")])
leadera=table("Leader SPC a  (Agent)",[("SPC a l","Agents drawer","changed",138),("SPC a v","Agent split","kept",140),("SPC a r","Review agent changes","kept",158),("SPC a y  d","Keep / reject change at cursor","new",""),("SPC a s","Stop, ⌘.","kept",141),("SPC a i","Inspect subagent","kept",""),("SPC a u","Reject all, asks first","changed",166),("SPC a q","Queue ›  (q open, f follow-up)","changed",""),("SPC a x","Context ›  (b, f, d, l)","new",""),("SPC a S","Agent ›  (h, R, m, t, l, H, k)","new","")],"Watch Minga is planned, not an active binding.")
infile=table("In a file",[("]h  [h","Next / previous Minga change","new",""),("ih  ah","Text object: one Minga change","new",""),("vah SPC a y","Keep every change in the selection","new",""),(".","Repeat keep or reject","new",""),(":'<,'>Minga keep","Keep a range (or reject)","new",""),("]e  [e","Next / previous diagnostic","changed",""),("]d  [d","Next / previous git hunk","",""),("g.","Act on this (⌃. in prompts)","changed",""),("⌃O  ⌃I","Back / forward","",""),("K","Hover: diagnostic or docs","","")],"y n = Y q stay Vim here")
review=table("*minga-review*",[("y  n","Keep / reject change","",""),("=","Toggle inline diff","",""),("Y","Keep all, asks y/n first","",""),("]h  [h","Next / previous change","",""),("↩","Jump to the change in its file","",""),("q","Close","","")])
tasksk=table("*minga-tasks*",[("y a t n","Approve once, always, turn, deny","",""),("c","New background agent","",""),("r","Retry (waiting and failed rows)","",""),("o","Output","",""),("i","Inspect","",""),("x","Stop agent, asks first","",""),("↩","Open agent or review","",""),("j k  /  q","Move, filter, close","","")])
switch=table("File switcher  SPC ,",[("↩","Open","",""),("⌃V","Open in split","",""),("⌃T","Pin or unpin","",""),("⌃J  ⌃K","Move","",""),("esc","Close","","")],"you type into the prompt, so actions use ⌃")
comp=table("Composer",[("↩","Newline (Insert)","",""),("↩  ⌘↩","Send or steer (Normal / any mode)","",""),("⌥↩","Queue next message","",""),("⌘.","Stop","","")])
rules=f'''<div style="display:flex;flex-direction:column;gap:10px">
<div style="border:1px solid rgba(164,99,230,0.45);border-radius:10px;padding:12px 14px;background:rgba(164,99,230,0.07)"><div style="font-weight:700;margin-bottom:4px">Undo is yours; Reject is for Minga</div><div style="color:#c9c7c2;line-height:18px">u and ⌘Z undo only your own edits. Minga's edits leave only through Reject, one Minga step at a time.</div></div>
<div style="border:1px solid rgba(26,149,242,0.45);border-radius:10px;padding:12px 14px;background:rgba(26,149,242,0.07)"><div style="font-weight:700;margin-bottom:4px">In a file, y n = Y q are always Vim</div><div style="color:#c9c7c2;line-height:18px">Bare letters act on Minga only in its own buffers, the way magit and fugitive do.</div></div>
<div style="color:#8f8d88;font-size:11.5px;line-height:17px;padding:0 4px">Notation: Mac glyphs for modifiers (⌃ ⌥ ⌘), leader sequences as SPC a l. Tags compare with lib/minga/keymap/defaults.ex today.</div>
</div>'''
keys = HEAD.format(title="V4.1: keys") + titlebar("Keys","V4.1 reference") + f'''
<div style="flex:1;padding:18px 24px;display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:14px;align-content:start;font-size:12.5px">
  <div style="display:flex;flex-direction:column;gap:14px">{leader}{infile}</div>
  <div style="display:flex;flex-direction:column;gap:14px">{leadera}{switch}</div>
  <div style="display:flex;flex-direction:column;gap:14px">{review}{tasksk}{comp}{rules}</div>
</div>
''' + TAIL
open(OUT+"V41Keys.dc.html","w").write(keys)
print("ok")
