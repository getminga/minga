import os as _os
TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
BOARDS = _os.environ.get("BOARDS_DIR", _os.path.join(TOOLS, "..", "boards"))  # committed boards, read only
OUT_DIR = _os.environ.get("OUT_DIR", _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "out"))
_os.makedirs(OUT_DIR, exist_ok=True)
import os, subprocess
S = TOOLS
os.environ.setdefault("OUT_DIR",S+"/batch4/out")
b3=open(S+"/batch3/b3.py").read()
exec(b3[:b3.index("# ===== 1. errors.crash_reconnect")])
OUT=os.environ["OUT_DIR"]; os.makedirs(OUT,exist_ok=True)

def center(lines):
    inner="".join(lines)
    return f'<div style="position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:7px;text-align:center;padding:0 20px">{inner}</div>'
def big(t): return f'<div style="font-size:14px;color:#dcdce2">{t}</div>'
def small(t): return f'<div style="font-size:12px;color:#8f8d88">{t}</div>'
def acts(*pairs): return '<div style="margin-top:8px;font-size:12.5px">'+"".join(k(a,b) for a,b in pairs)+'</div>'
# ---- Empty-state anatomy: title, one muted description, a gap, then an action list.
# Keys sit in a fixed-width accent column; the most likely action is preselected (↩ runs it).
def es_title(text, glyph=None):
    g=f'{B.st(glyph,14)}' if glyph else ''
    return f'<div style="display:flex;align-items:center;gap:8px;font-size:14px;font-weight:600;color:#dcdce2">{g}<span>{text}</span></div>'
def es_row(key,label,state=None):
    if state=="sel":
        bg="background:#2c3e57;box-shadow:inset 2px 0 0 #6cb8f5;"; kc="#6cb8f5"; lc="#ecebe8"
    elif state=="hover":
        bg="background:rgba(255,255,255,0.07);"; kc="#b98cf0"; lc="#dcdce2"
    else:
        bg=""; kc="#b98cf0"; lc="#dcdce2"
    return f'<div style="height:26px;display:flex;align-items:center;border-radius:5px;padding:0 10px;{bg}"><span style="width:84px;flex:none;font-family:ui-monospace,\'SF Mono\',Menlo,monospace;font-size:12px;font-weight:700;color:{kc}">{key}</span><span style="font-size:12.5px;color:{lc}">{label}</span></div>'
def es(title, desc=None, actions=(), hover=None, glyph=None):
    rows="".join(es_row(k_,l_, "sel" if i==0 else ("hover" if hover==i else None)) for i,(k_,l_) in enumerate(actions))
    d=f'<div style="margin-top:4px;font-size:12px;color:#8f8d88">{desc}</div>' if desc else ''
    al=f'<div style="margin-top:16px;width:300px;display:flex;flex-direction:column;gap:2px">{rows}</div>' if actions else ''
    return f'<div style="position:absolute;inset:0;padding:18px 22px;overflow:hidden">{es_title(text=title,glyph=glyph)}{d}{al}</div>'
# TUI: left-aligned block inside the box; selected row = full-width bar with the key as a reverse chip.
def es_tree():
    rows=es_row("a","New file","sel")+es_row("A","New folder")
    return f'<div style="position:absolute;inset:0;padding:14px 12px"><div style="font-size:13px;font-weight:600;color:#dcdce2">new_project/ is empty.</div><div style="margin-top:14px;display:flex;flex-direction:column;gap:2px">{rows}</div></div>'
def tes(d, title, desc=None, actions=(), tcol=None, glyph=None, r=2):
    x=3
    if glyph: d.put(r,x,glyph[0],glyph[1]); x+=2
    d.put(r,x,title,tcol or G.TXT,None,"b")
    if desc: d.put(r+1,3,desc,G.DIM)
    ar=r+3 if desc else r+2
    kw=max([len(a[0]) for a in actions]+[1])+4
    for i,(k_,l_) in enumerate(actions):
        rr=ar+i
        if i==0:
            d.bgrow(rr,1,d.w-2,"#2c3e57")
            d.put(rr,3,f" {k_} ","#14151a",G.BLUE,"b"); d.put(rr,3+kw,l_,G.TXT,"#2c3e57")
        else:
            d.put(rr,4,k_,G.PURPLE,None,"b"); d.put(rr,3+kw,l_,G.CODE)
def minimac(inner,title,path,w=452,h=290): return macwin(inner,title=title,path=path,w=w,h=h)
def mini_ml(file,right=None,pos="1:1",minga=None): return modeline(file=file,minga=minga,right=right,pos=pos)
def tgrid(w,h): return G.Grid(w,h)
def tbox(g,r,h,w,title,bottom,c=0,focus=True):
    d=G.Grid(w,h,bg=SURF); d.box(0,0,h,w,G.FOCUS if focus else G.BORDER,SURF,title=title,bottom=bottom); return d
def tcenter(d,r,text,col):
    d.put(r,max(1,(d.w-len(text))//2),text,col)
def tml(g,r,mode,parts,right=""):
    g.fill(r,0,g.w,"#25262c")
    pill={"NORMAL":("#12304a",G.BLUE),"INSERT":("#12301a",G.GREEN)}[mode]
    x=g.segs(r,0,[(f" {mode} ",pill[0],pill[1],"b"),(" ",None,"#25262c")])
    for p in parts: x=g.segs(r,x,[p,(" ",None,"#25262c")])
    if right: g.segs(r,g.w-len(right),[(right,G.TXT,"#30313a")])
def row3(*items): return '<div style="display:flex;gap:18px">'+"".join(items)+'</div>'
def labeled(lab,sub,html): return f'<div><div class="lab"><b>{lab}</b>  {sub}</div>{html}</div>'
def tterms(*gs): return '<div style="display:flex;gap:12px">'+"".join(G.term(g.html(),l,s) for g,l,s in gs)+'</div>'


# Live prompts own every typed key, so next steps are result rows you move to (⌃J ⌃K or ↓ ↑, ↩, click),
# never chords that collide with text editing (⌃A, ⌃E, ⌃H, ⌃W, ⌃U, ⌃K as kill).
def prow(label,note,sel=False):
    bg="background:#2c3e57;box-shadow:inset 2px 0 0 #6cb8f5;" if sel else ""
    lc="#ecebe8" if sel else "#dcdce2"
    nc="#c9d6ea" if sel else "#8f8d88"
    return f'<div style="height:24px;display:flex;align-items:center;border-radius:5px;padding:0 10px;{bg}"><span style="font-size:12.5px;color:{lc}">{label}</span><span style="flex:1"></span><span style="font-family:ui-monospace,monospace;font-size:11.5px;color:{nc}">{note}</span></div>'
def pres(title, desc, rows):
    r="".join(prow(l_,n_,i==0) for i,(l_,n_) in enumerate(rows))
    d=f'<div style="margin-top:4px;font-size:12px;color:#8f8d88">{desc}</div>' if desc else ''
    return f'<div style="position:absolute;inset:0;padding:14px 22px;overflow:hidden"><div style="font-size:14px;font-weight:600;color:#dcdce2">{title}</div>{d}<div style="margin-top:12px;width:420px;display:flex;flex-direction:column;gap:2px">{r}</div></div>'
def tpres(d, title, desc, rows, r=1):
    d.put(r,3,title,G.TXT,None,"b")
    if desc: d.put(r+1,3,desc,G.DIM)
    ar=r+3 if desc else r+2
    for i,(l_,n_) in enumerate(rows):
        rr=ar+i
        if i==0:
            d.bgrow(rr,1,d.w-2,"#2c3e57"); d.put(rr,2,"▌",G.BLUE,"#2c3e57"); d.put(rr,4,l_,G.TXT,"#2c3e57"); d.put(rr,d.w-3-len(n_),n_,G.SUB,"#2c3e57")
        else:
            d.put(rr,4,l_,G.CODE); d.put(rr,d.w-3-len(n_),n_,G.DIM)
PHELP=lambda: f'{hint("⌃J ⌃K","move")}{sp()}{hint("↩","run")}{sp()}{hint("esc","close")}'
TPHELP=[("⌃J ⌃K",G.TXT),(" move  ",G.DIM),("↩",G.TXT),(" run  ",G.DIM),("esc",G.TXT),(" close",G.DIM)]

# ===== 1. windows.narrow
def narrow_ml(needs=True):
    pill=mode_pill("NORMAL")
    ny=f'<span style="display:flex;align-items:center;gap:6px;padding:0 10px;color:#f2b544;font-weight:600">{B.st("Needs you",12)}1</span>' if needs else ""
    return f'''<div style="height:26px;flex:none;display:flex;align-items:center;background:#25262c;font-size:12px;color:#a5a39e;white-space:nowrap">
{pill}{seg('<span style="color:#ecebe8;font-weight:600;font-size:13px">chrome_state.ex</span>')}{seg('<span style="color:#b98cf0">edit 1 of 2</span>')}{ny}{seg(B.st("Working",12)+'<span style="color:#b98cf0">1</span>')}{seg('<span style="color:#e5707a;font-weight:700">E 1</span>')}<span style="flex:1"></span></div>'''
rows='''<div style="padding:4px 0;font-size:12.5px">
<div style="height:24px;display:flex;align-items:center;gap:10px;padding:0 14px;background:rgba(242,181,68,0.10)">%s<span style="color:#ecebe8;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">Add tests for the usage-limit…</span><span style="flex:1"></span><span style="color:#f2b544;white-space:nowrap">Needs you</span></div>
<div style="height:24px;display:flex;align-items:center;gap:10px;padding:0 14px">%s<span style="color:#dcdce2;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">Show the plan limit instead of…</span><span style="flex:1"></span><span style="color:#8f8d88;white-space:nowrap">2/3 · 4m</span></div>
<div style="height:24px;display:flex;align-items:center;gap:10px;padding:0 14px">%s<span style="color:#dcdce2">Update the agent docs</span><span style="flex:1"></span><span style="color:#8f8d88">Done</span></div></div>'''%(B.st("Needs you",12),B.st("Working",12),B.st("Done",12))
dr=drawer(("*minga-tasks*","Agents"),'',f'{hint("↩","open")}{sp()}{hint("q","close")}',rows,h=118)
macn=macwin(editor_area(code(6))+dr+narrow_ml(),title="chrome_state.ex",path="…/session",w=1060,h=380)
mac=f'<div style="display:flex;gap:22px;align-items:flex-start">{macn}<div class="ex" style="width:300px;padding-top:4px"><h4>Dropped, in order</h4><div>1. filetype (Elixir)</div><div>2. position (Ln 240, Col 31)</div><div>3. git (main)</div><div>4. Agents cluster words: "1 needs you" and "1 working" become glyph + count</div><div style="margin-top:10px">Mode, needs-you, file identity, change and errors take precedence. If even the compact facts cannot fit, mode and needs-you survive ahead of overflowing names and More opens the focused modeline document. The title path shortens from the left with an ellipsis. Drawer rows truncate the goal, never the state word.</div></div></div>'
g=tgrid(80,20); tcode(g,9,dim=False,width=80)
d=tbox(g,0,6,80,[("*minga-tasks*",G.SUB),("  Agents",G.TXT,"b")],[("↩",G.TXT),(" open  ",G.DIM),("q",G.TXT),(" close",G.DIM)])
d.bgrow(1,1,78,"#3a3120"); d.segs(1,2,[("◉ ",G.AMBER,"#3a3120"),("Add tests for the usage-limit…",G.TXT,"#3a3120","b")]); d.put(1,68,"Needs you",G.AMBER,"#3a3120")
d.segs(2,2,[("◐ ",G.PURPLED),("Show the plan limit instead of…",G.CODE)]); d.put(2,70,"2/3 · 4m",G.DIM)
d.segs(3,2,[("● ",G.GREEN),("Update the agent docs",G.CODE)]); d.put(3,74,"Done",G.DIM)
blit(g,d,11)
tml(g,18,"NORMAL",[(" chrome_state.ex ",G.TXT,"#30313a","b"),(" edit 1 of 2 ",G.PURPLE,"#2e2840"),(" ◉ 1 ",G.AMBER,"#3a3120","b"),(" ◐ 1 ",G.PURPLE,"#25262c"),(" E 1 ",G.RED,"#3a2328","b")])
g.fill(19,0,80,"#1e1f24")
tiny=tgrid(32,10); tcode(tiny,9,dim=False,width=32)
tml(tiny,9,"NORMAL",[("◉ 1",G.AMBER,"#25262c","b")],right="More ›")
details=tgrid(32,10); tcode(details,9,dim=False,width=32)
tml(details,9,"NORMAL",[("◉ 1",G.AMBER,"#25262c","b")],right="More ›")
details.bgrow(1,0,32,SURF); details.put(1,0,"j/k scroll · q close",G.TXT,SURF,"b")
for row,line in enumerate(["Modeline","Tab selects · Enter activates","Normal mode · SPC","1 agent needs you · SPC a l","project_search_retry_timeout_","policy.ex  search, unsaved ·"],2):
    details.bgrow(row,0,32,SURF); details.put(row,0,line,G.CODE,SURF,"bu" if row >= 6 else "u" if row >= 4 else None)
overflow_example=tterms((g,"TUI 80 × 20","same ladder at 80 columns"),(tiny,"TUI 32 × 10","whole chips and More"),(details,"Inspect modeline","the existing focused document scrolls every continuation"))
write("Batch4_windows_narrow.dc.html",board("Batch 4: a narrow window",("1280 pt window (drawn at 1060 px)","the modeline drops segments in the fixed order; the drawer truncates goals, not states"),mac,"",overflow_example,
 [("(any key)","unchanged: narrowing changes presentation only"),("SPC h m or More ›","read complete modeline facts and keys; Tab selects an underlined fact, Enter or click acts; j/k scroll, q/esc return"),("SPC a l, SPC ,, SPC o t","the same drawers, at full window width")],
 "Breakpoints follow measured width, not device. If even compact essentials exceed the row, keep whole chips and use the existing focused hover, without changing the original selection. At 20 columns, the control reads More. The same inline actions and keyboard and pointer routes work on macOS."))

# ===== 2. search empties
noticebar=f'<div style="height:26px;flex:none;display:flex;align-items:center;background:#25262c;font-size:12px;color:#dcdce2;white-space:nowrap">{mode_pill()}{seg("project_search.ex")}<span style="margin-left:16px">No matches for “limit_lable” in this buffer · <span style="color:#b98cf0;font-family:ui-monospace,monospace">SPC s p</span> search the project</span><span style="flex:1"></span></div>'
left=macwin(editor_area(code(9))+noticebar,title="project_search.ex",w=684,h=300)
SROWS=[("Search ignored files too","-- -u"),("Search hidden files too","--hidden"),("Search all files","-- -uu")]
pbody=pres("No results in 1,204 files for “limit_lable”.","Ignored and hidden files were skipped.<br>Keep typing to change the query.<br>Root: ~/code/minga",SROWS)
pcard='<div style="position:absolute;top:14px;left:20px;right:20px;height:216px;background:#25262c;border:1px solid #42434a;border-radius:8px"><div style="height:30px;display:flex;align-items:center;gap:12px;padding:0 16px;border-bottom:1px solid #42434a"><span style="color:#6cb8f5">Search project ›</span><span style="color:#dcdce2;font-family:monospace">limit_lable</span><span style="flex:1"></span>'+PHELP()+'</div><div style="position:absolute;top:30px;bottom:0;left:0;right:0">'+pbody+'</div></div>'
right=macwin('<div style="flex:1;position:relative;overflow:hidden">'+editor_area(code(9,dim=True))+pcard+'</div>'+modeline(right=None),w=684,h=300)
mac=f'<div style="display:flex;gap:24px">{labeled("/ in a buffer","the closed prompt leaves an echo answer and the wider search",left)}{labeled("SPC s p","an editable picker that says what was searched and skipped",right)}</div>'
g1=tgrid(80,TH); tcode(g1,18,dim=False,width=80)
tml(g1,18,"NORMAL",[("project_search.ex",G.TXT,"#25262c","b"),(" No matches for “lim…able” in this buffer",G.TXT,"#25262c"),("·",G.DIM,"#25262c"),("SPC s p",G.PURPLE,"#25262c","b")])
g2=tgrid(62,TH); tcode(g2,15,dim=True,width=62)
d=tbox(g2,0,11,58,[("Search project › ",G.SUB),("limit_lable",G.TXT,"b")],TPHELP)
d.put(1,3,"No results in 1,204 files for “limit_lable”.",G.TXT,None,"b")
d.put(2,3,"Ignored and hidden files were skipped.",G.DIM)
d.put(3,3,"Keep typing to change the query.",G.DIM)
d.put(4,3,"Root: ~/code/minga",G.DIM)
for i,(label,note) in enumerate(SROWS):
    rr=6+i
    if i==0: d.bgrow(rr,1,d.w-2,"#2c3e57"); d.put(rr,2,"▌",G.BLUE,"#2c3e57")
    d.put(rr,4,label,G.TXT); d.put(rr,d.w-3-len(note),note,G.SUB)
blit(g2,d,4,2); tml(g2,18,"NORMAL",[(" chrome_state.ex ",G.TXT,"#30313a","b")])
write("Batch4_search_empty.dc.html",board("Batch 4: search with nothing found",("Search empty states","say what was searched and what was skipped, then offer the next wider search"),mac,"",tterms((g1,"TUI","/ in a buffer"),(g2,"","SPC s p")),
 [("buffer: SPC s p or click the offered key","search.project (same query)"),("buffer: ordinary editor keys","edit.plain; the prompt is already closed"),("project: ↩ / ⌃J / ↓ then ↩ (or click)","search.project (rerun with the selected row's flag: ignored, hidden, or all files)"),("project: typing","search.project (keeps editing the query; flags after -- work as in Doom)"),("project: match","same picker with editable query and file:line results; ↩ or click opens a match"),("project: esc","edit.plain")],
 "The failed buffer search returns to Normal mode and answers in the existing modeline echo lane, separated from file identity. At wide widths the action reads SPC s p search the project; at narrow widths the complete key or Actions… remains, and clicking the answer shows its full text. Only the live project-search picker owns typed keys, so its next steps are result rows you move to, never chords: ⌃A and ⌃H edit text in a prompt. Each row shows the ripgrep flag it adds, so the menu teaches the Doom syntax (limit_lable -- -uu)."))

# ===== 3. code empties
unchecked=("This file is not checked.","No language server checks this file.",[("","Install a language server"),("","Show what ran")])
checked=("No problems reported.","expert reported no problems in project_search.ex.",[("r","Restart language server"),("","Show what ran")])
def diagnostics_win(state):
    return macwin(editor_area(code(4,dim=True))+drawer(("","Diagnostics"),'',f'{hint("j/k","move")}{sp()}{hint("↩","open")}{sp()}{hint("q","close")}',es(*state),h=174)+modeline(file="project_search.ex",right=None),title="project_search.ex",path="lib/ledger/search",w=452,h=300)
e1=macwin(editor_area(code(3))+echo(f'<span style="color:#dcdce2">No code actions at 240:31.</span><span style="flex:1"></span>{hint("SPC a ?","ask Minga")}')+modeline(right=None),w=452,h=138)
e2=macwin(editor_area(code(3))+echo(f'<span style="color:#dcdce2">No references to <span style="font-family:ui-monospace,monospace;font-size:12px">limit_label/1</span>.</span><span style="flex:1"></span>{hint("SPC c d","go to definition")}')+modeline(right=None),w=452,h=138)
mac=f'<div style="display:flex;gap:12px">{labeled("SPC c x","No server applies",diagnostics_win(unchecked))}{labeled("SPC c x","The current file has an empty report",diagnostics_win(checked))}<div style="display:flex;flex-direction:column;gap:10px"><div class="lab"><b>SPC c a  ·  SPC c D</b>  a one-line answer in the echo area</div>{e1}{e2}</div></div>'
def diagnostics_grid(state):
    g=tgrid(62,TH); tcode(g,8,dim=True,width=62)
    d=tbox(g,0,9,62,[("Diagnostics",G.TXT,"b")],[("j/k",G.TXT),(" move   ",G.DIM),("↩",G.TXT),(" open   ",G.DIM),("q",G.TXT),(" close",G.DIM)])
    tes(d,*state,r=1); d.put(4,1,"▌",G.TXT,"#2c3e57")
    blit(g,d,9); tml(g,18,"NORMAL",[(" project_search.ex ",G.TXT,"#30313a","b")])
    return g
g1=diagnostics_grid(unchecked); gclean=diagnostics_grid(checked)
g2=tgrid(62,7); tcode(g2,2,dim=False,width=62)
g2.fill(2,0,62,"#1b1c21"); g2.segs(2,1,[("No code actions at 240:31.",G.TXT,"#1b1c21"),("   SPC a ?",G.TXT,"#1b1c21"),(" ask Minga",G.DIM,"#1b1c21")])
g2.fill(4,0,62,"#1b1c21"); g2.segs(4,1,[("No references to limit_label/1.",G.TXT,"#1b1c21"),("   SPC c d",G.TXT,"#1b1c21"),(" definition",G.DIM,"#1b1c21")])
tml(g2,6,"NORMAL",[(" chrome_state.ex ",G.TXT,"#30313a","b")])
tui=f'<div style="display:flex;flex-direction:column;gap:12px">{tterms((g1,"TUI","unchecked file"),(gclean,"TUI","empty report"))}{G.term(g2.html(),"TUI","SPC c a, then SPC c D (two separate moments)")}</div>'
write("Batch4_code_empty.dc.html",board("Batch 4: code intelligence with nothing to show",("Code empty states","Diagnostics distinguishes no checker from an actual report; other empty answers stay in the echo area"),mac,"",tui,
 [("diagnostics: ↩ or first row click","Install a language server or Restart language server, as offered"),("diagnostics: r (when offered)","Restart language server"),("diagnostics: j/k or arrows, ↩ / row click","Show what ran"),("diagnostics: q / esc / click editor","edit.plain (same file and caret)"),("actions: SPC a ?","minga.inline_ask (ask Minga about the line)"),("references: SPC c d","edit.plain (at the definition)")],
 "An empty report is not the same as no report. Diagnostics describes the current file and its checker, not a project-wide count. The first applicable remedy has a selected row; move to another row, then press Return or click it. Empty actions and references stay in the echo area."))

# ===== 4a. files empties
FROWS=[("Create lib/…/chrome_stat_test","new file"),("Search the project for chrome_stat_test","SPC s p"),("Search ignored files too","rescan")]
sw=pres("Nothing matches “chrome_stat_test”.","Searched 1,204 files in this project. Ignored files were skipped.<br>Root: ~/code/minga",FROWS)
swd=drawer(("*find-file*","Find file"),'<span style="color:#6cb8f5">chrome_stat_test</span>',f'{hint("↩","run")}{sp()}{hint("esc","close")}',sw,h=196)
m1=minimac(editor_area(code(3,dim=True))+swd+mini_ml("*find-file*"),"chrome_state.ex","…/session")
tr=f'<div style="display:flex;flex:1;min-height:0"><div style="width:236px;background:#23242a;border-right:1px solid rgba(255,255,255,0.07);position:relative">{es_tree()}</div><div style="flex:1"></div></div>'
m2=minimac(tr+mini_ml("*file-tree*"),"new_project","~/code")
pj=es("No projects yet.","Minga remembers folders you open.",[("SPC p a","Add a folder"),("SPC f f","Open a file")])
m3=minimac(editor_area("")+drawer(("*projects*","Switch Project"),'',f'{hint("esc","close")}',pj,h=170)+mini_ml("*projects*"),"*scratch*","")
mac=row3(labeled("SPC ,","no match",m1),labeled("SPC o p","an empty folder",m2),labeled("SPC p p","no known projects",m3))
def mini_t(title,head,desc,actions,bottom,glyph=None,tcol=None):
    g=tgrid(42,14); d=tbox(g,0,9,42,title,bottom)
    tes(d,head,desc,actions,tcol=tcol,glyph=glyph,r=1)
    blit(g,d,3); tml(g,13,"NORMAL",[(f" {title[0][0]} ",G.TXT,"#30313a","b")]); return g
t1=tgrid(42,14); _d=tbox(t1,0,9,42,[("*find-file*",G.SUB),("  chrome_stat_test",G.BLUE)],[("⌃J ⌃K",G.TXT),(" move  ",G.DIM),("↩",G.TXT),(" run",G.DIM)])
tpres(_d,"Nothing matches.","Searched 1,204 files.",[("Create the file","new"),("Search the project","SPC s p"),("Search ignored too","rescan")],r=1)
blit(t1,_d,3); tml(t1,13,"NORMAL",[(" *find-file* ",G.TXT,"#30313a","b")])
t2=mini_t([("*file-tree*",G.SUB),("  new_project/",G.TXT,"b")],"new_project/ is empty.",None,[("a","New file"),("A","New folder")],[("q",G.TXT),(" close",G.DIM)])
t3=mini_t([("*projects*",G.SUB),("  Switch Project",G.TXT,"b")],"No projects yet.","Minga remembers folders you open.",[("SPC p a","Add a folder"),("SPC f f","Open a file")],[("esc",G.TXT),(" close",G.DIM)])
write("Batch4_files_empty.dc.html",board("Batch 4: files with nothing in them",("File empty states","each one names the single thing you probably wanted to do next"),mac,"",tterms((t1,"TUI","SPC ,"),(t2,"","SPC o p"),(t3,"","SPC p p")),
 [("switcher: ↩ on Create","edit.plain (a new file at the typed path, in the project's best-guess folder)"),("switcher: ↩ on Search the project","search.project (same text)"),("switcher: ↩ on Search ignored","files.switcher (searches ignored files too)"),("switcher: esc","edit.plain"),("tree: a / A","files.tree (new file / folder prompt)"),("tree: q","edit.plain"),("projects: ↩ on Add a folder (or click)","start.project_switcher (after the folder prompt adds one; esc there returns home)"),("projects: j ↩ on Open a file (or click)","files.project_find"),("projects: esc","start.empty (the home it opened from)")],
 "The switcher prompt owns typed letters, so its next steps are rows you move to with ⌃J ⌃K and run with ↩, never chords. Its why line names what it searched: the project's files under their root, with or without ignored files, or only the open buffers when there is no project; Create names the exact path, and the rescan row appears only when ignored files were skipped. The tree is a special buffer, so a and A are bare keys there, like dired."))

# ===== 4b. git, extensions, queue
def git_sidebar(desc, actions):
    body = es("Nothing to commit on main.", desc, actions, glyph="Done")
    panel = f'<div style="position:relative;width:250px;flex:none;background:#292c3c;border-right:1px solid #737994"><div style="height:30px;padding:0 12px;display:flex;align-items:center;justify-content:space-between;color:#c6d0f5"><b>Git Status · main</b>{hint("q","close")}</div><div style="position:absolute;inset:30px 0 0">{body.replace("width:300px","width:100%").replace("width:84px","width:24px")}</div></div>'
    return minimac(f'<div style="display:flex;flex:1;min-height:0">{panel}{editor_area(code(3,dim=True))}</div>'+mini_ml("chrome_state.ex"),"chrome_state.ex","…/session")

def git_terminal(desc, actions):
    import textwrap
    g=tgrid(42,14)
    g.bgrow(0,0,24,SURF)
    g.put(0,1,"git main",G.TXT,None,"b")
    g.put(0,17,"q close",G.DIM)
    for r in range(13):
        g.put(r,24,"│",G.BORDER)
    g.put(2,1,"● Nothing to commit",G.GREEN)
    g.put(3,3,"on main.",G.TXT)
    lines=textwrap.wrap(desc,22)
    for i,line in enumerate(lines):
        g.put(4+i,1,line,G.DIM)
    for i,(key,label) in enumerate(actions):
        r=5+len(lines)+i
        if i==0:
            g.bgrow(r,0,24,"#2c3e57")
        g.put(r,1,key,G.BLUE,None,"b")
        g.put(r,3,label,G.TXT)
    g.put(2,26,"1  def run do",G.CODE)
    g.put(3,26,"2    :ok",G.CODE)
    g.put(4,26,"3  end",G.CODE)
    tml(g,13,"NORMAL",[(" chrome_state.ex ",G.TXT,"#30313a","b")])
    return g

git_variants=[
    ("synchronized, inspection available","Up to date with its upstream.",[("L","Show log"),("B","Blame line")]),
    ("synchronized, inspection unavailable","Up to date with its upstream. Local history unavailable.",[("e","Edit config")]),
    ("clean, ahead","2 commits to push.",[("P","Push to remote"),("l","Pull updates"),("f","Fetch updates")]),
]
ex=pres("No extensions installed.","Extensions add languages, tools and commands.",[("Browse documented extensions","↩"),("Open your config","SPC f p")])
n2=minimac(editor_area("")+drawer(("*extensions*","Extensions"),'',f'{hint("esc","close")}',ex,h=170)+mini_ml("*extensions*"),"*scratch*","")
qu=es("Nothing queued.","Messages you queue while Minga works wait here.",[("↩","Back to the composer")])
convo='<div style="flex:1;min-height:0;padding:10px 16px;font-size:12.5px;color:#c9c7c2"><div style="color:#b98cf0;font-size:11px;font-weight:600">Minga</div><div>Plan limit now shows in the modeline.</div></div>'
n3=minimac(convo+drawer(("*minga-queue*","Queue"),'',f'{hint("q","close")}',qu,h=150,focus=True)+mini_ml("*minga-queue*"),"Show the plan limit…","conversation")
mac=row3(*(labeled("SPC g g",title,git_sidebar(desc,actions)) for title,desc,actions in git_variants))+row3(labeled("SPC h e l","no extensions",n2),labeled("SPC a q q","an empty queue",n3))
git_terms=tterms(*((git_terminal(desc,actions),"TUI",title) for title,desc,actions in git_variants))
u2=tgrid(42,14); ebox=tbox(u2,0,9,42,[("*extensions*",G.SUB),("  Extensions",G.TXT,"b")],[("esc",G.TXT),(" close",G.DIM)])
tpres(ebox,"No extensions installed.","Add languages, tools, commands.",[("Browse documented extensions","↩"),("Open your config","SPC f p")],r=1)
blit(u2,ebox,3); tml(u2,13,"NORMAL",[(" *extensions* ",G.TXT,"#30313a","b")])
u3=mini_t([("*minga-queue*",G.SUB),("  Queue",G.TXT,"b")],"Nothing queued.","Queued messages wait here.",[("↩","Back to the composer")],[("q",G.TXT),(" close",G.DIM)])
write("Batch4_git_ext_queue_empty.dc.html",board("Batch 4: git, extensions and the queue, empty",("Status empty states","calm, specific, and one key away from the obvious next step"),mac,"",git_terms+tterms((u2,"","SPC h e l"),(u3,"","SPC a q q")),
 [("git: L","git.log (when registered)"),("git: B","git.blame (when registered and a source is available)"),("git: e","edit.plain (config, when inspection is unavailable)"),("git: q","edit.plain"),("extensions: ↩ on Browse (or click)","settings.extensions.discovery (offline Help)"),("extensions: ↩ on Open your config (or click)","edit.plain (your config)"),("extensions: q / esc","edit.plain"),("queue: ↩ (preselected) or q","minga.conversation (focus back to the composer)")],
 "A clean tree uses the Done shape because it is a finished, good state; nothing here uses amber or red. Git Status stays in the shared leading sidebar. Only the ahead variant offers remote actions. The queue's empty state teaches the one key that fills it."))

# ===== 5. search.quickfix
def qrow(sel,file,line,txt,minga=False):
    bg="background:rgba(26,149,242,0.85);color:#fff;" if sel else ""
    # Every row here is one of Minga's changes, so a per-row mark would carry no information.
    return f'<div style="height:24px;display:flex;align-items:center;gap:10px;padding:0 14px;{bg}font-family:ui-monospace,monospace;font-size:12px"><span style="color:{"#fff" if sel else "#8fc7ff"};text-decoration:underline">{file}:{line}</span><span style="color:{"#e6eefc" if sel else "#c9c7c2"}">{txt}</span></div>'
qbody=('<div style="padding:4px 0">'+qrow(True,"lib/minga_editor/session/chrome_state.ex","234","replaced 1 line with 3",True)+qrow(False,"lib/minga_editor/session/chrome_state.ex","239","added 2 lines",True)+qrow(False,"lib/minga_agent/usage_limit.ex","1","new file, 31 lines",True)+qrow(False,"test/minga_agent/usage_limit_test.exs","12","new file, 86 lines",True)+'</div>')
qd=drawer(("*quickfix*","Quickfix"),'<span style="color:#8f8d88">4 · from :Minga review</span>',f'{hint("↩","jump")}{sp()}{hint("]q [q","next / prev")}{sp()}{hint("q","close")}',qbody,h=140)
mac=macwin(editor_area(code(7))+qd+modeline(file="*quickfix*",right=None,pos="1:1"))
g=G.Grid(TW,TH); tcode(g,9,dim=True)
d=tbox(g,0,8,TW,[("*quickfix*",G.SUB),("  Quickfix",G.TXT,"b"),("  4 · from :Minga review",G.DIM)],[("↩",G.TXT),(" jump  ",G.DIM),("]q [q",G.TXT),(" next / prev  ",G.DIM),("q",G.TXT),(" close",G.DIM)])
items=[("lib/minga_editor/session/chrome_state.ex:234","replaced 1 line with 3"),("lib/minga_editor/session/chrome_state.ex:239","added 2 lines"),("lib/minga_agent/usage_limit.ex:1","new file, 31 lines"),("test/minga_agent/usage_limit_test.exs:12","new file, 86 lines")]
SEL="#2c3e57"
for i,(f,t) in enumerate(items):
    r=1+i
    if i==0: d.bgrow(r,1,TW-2,SEL); d.put(r,1,"▌",G.BLUE,SEL)
    bg=SEL if i==0 else None
    d.put(r,3,f,G.BLUE,bg,"u"); d.put(r,3+len(f)+2,t,G.CODE,bg)
blit(g,d,10); tml(g,18,"NORMAL",[(" *quickfix* ",G.TXT,"#30313a","b"),(" 1 of 4 ",G.SUB,"#25262c")])
write("Batch4_search_quickfix.dc.html",board("Batch 4: the quickfix list",(":Minga review  ·  ⌃Q from project search","Vim's quickfix, filled by Minga's changes or a search, in the drawer style"),mac,"",tterm(g,"TUI","bubbles/list rows, local location labels, the selection bar"),
 [("↩ or click row","edit.plain (the exact file and line; the drawer stays)"),("]q / [q","edit.plain (next / previous item, from anywhere)"),(":cdo / :cfdo","edit.plain (run a command over every item; listed in which-key under SPC s q, not on screen)"),("q / esc","edit.plain (closes the drawer; the list remains for ]q)")],
 "No per-row marks: every item here is one of Minga's changes and the header says so. A list that mixes sources would show a thin authorship strand per row instead. Row activation already uses the BEAM's typed location, whether or not the terminal supports OSC 8. ]q keeps working after the drawer closes, as in Vim."))

# ===== 5a. search.command_findings
notes = ["note", "# Intro", "# Notes", "# 雪 TODO", "# More notes", "# Last section", "# 雪 TODO"]
document = "".join(f'<div class="ln"><span class="num" style="color:#7a7c85">{i}</span><span class="sign"></span><span class="bar"></span><span class="code">{line}</span></div>' for i,line in enumerate(notes,1))
finding_rows = '<div style="padding:4px 0">'+qrow(True,"review.ex","4","TODO")+qrow(False,"review.ex","7","TODO")+'</div>'
checked = "Unfinished comments · review.ex · revision 5"
findings_drawer = drawer(("","Quickfix"),f'<span style="color:#8f8d88">2 · from {checked}</span>',f'{hint("↩","jump")}{sp()}{hint("]q [q","next / prev")}{sp()}{hint("q","close")}',finding_rows,h=96)
mac = macwin(editor_area(document)+findings_drawer+modeline(file="review.ex",pos="1:4"), title="review.ex", path="project")
g = G.Grid(TW,TH)
for row,line in enumerate(notes): g.put(row,1,f"{row+1:>3}  {line}",G.CODE)
d = tbox(g,0,7,TW,[("Quickfix",G.TXT,"b"),(f"  2 · from {checked}",G.DIM)],[("↩",G.TXT),(" jump  ",G.DIM),("q",G.TXT),(" close",G.DIM)])
d.bgrow(1,1,TW-2,SEL); d.put(1,1,"▌",G.BLUE,SEL); d.put(1,3,"review.ex:4  TODO",G.TXT,SEL)
d.put(2,3,"review.ex:7  TODO",G.CODE)
blit(g,d,11); tml(g,18,"NORMAL",[(" review.ex ",G.TXT,"#30313a","b")])
write("Batch4_search_command_findings.dc.html",board("Quickfix: command findings",("Unfinished comments","a config command checks unsaved text"),mac,"",tterm(g,"TUI","the same title, revision and locations"),
 [("↩ or click row","visit the exact checked revision"),("]q / [q","next / previous finding"),("q / esc","close Quickfix")],
 "The echo area names the check and its revision when it finds zero locations. A failed check explains the failure and keeps the previous drawer and its title. An obsolete row leaves the caret and selection in place and shows why."))

# ===== 6. git.blame
# Each entry is one contiguous group of real source lines, including any blanks.
BLAME_GROUPS = [
    (2, "JS", "2 h", "#c9c7c2"),
    (3, "JS", "3 d", "#c9c7c2"),
    (4, "Minga", "4 m", "#b98cf0"),
    (2, "AK", "2 w", "#c9c7c2"),
    (1, "You", "now", "#6cb8f5"),
    (1, "Unavailable", "", "#a5a39e"),
]
BLAME_WIDTH = 128
BLAME_RAIL_HEIGHT = 32  # chrome_metrics.pane_header.height

def blame_column_row(author, age, color, first, hovered):
    label = f'<span>{author}</span><span style="color:#a5a39e">{age}</span>' if first else ""
    rule = "box-shadow:inset 0 1px 0 rgba(255,255,255,0.12);" if first else ""
    tint = "#30323b" if hovered else "#25262c"
    return (f'<span style="width:{BLAME_WIDTH}px;box-sizing:border-box;flex:none;align-self:stretch;display:flex;'
            f'align-items:center;justify-content:space-between;padding:0 10px;font-size:11.5px;color:{color};background:{tint};{rule}">{label}</span>')

def blame_editor(hovered, detail):
    columns = [
        blame_column_row(author, age, color, row == 0, group == hovered)
        for group, (count, author, age, color) in enumerate(BLAME_GROUPS)
        for row in range(count)
    ]
    rows = "\n".join(
        line.replace('<div class="ln" style="">', '<div class="ln" style="">' + column, 1)
        for line, column in zip(code(len(columns), minga="on").splitlines(), columns, strict=True)
    )
    head = (f'<div class="blame-pane-rail" style="box-sizing:border-box;height:{BLAME_RAIL_HEIGHT}px;flex:none;display:flex;'
            'background:#25262c;border-bottom:1px solid rgba(255,255,255,0.12);font-size:12px">'
            f'<div style="box-sizing:border-box;width:{BLAME_WIDTH}px;flex:none;display:flex;align-items:center;'
            'justify-content:space-between;padding:0 10px">'
            '<b>Blame</b><button type="button" aria-label="Close blame" style="box-sizing:border-box;flex:none;'
            'height:24px;min-width:24px;padding:0 8px;border:1px solid rgba(255,255,255,0.12);'
            'border-radius:6px;background:#30323b;color:inherit;font:inherit">Close</button></div></div>')
    # Anchor the detail below the group's first source line, clear of that line and the gutter.
    top = 6 + 18 * (1 + sum(count for count, *_ in BLAME_GROUPS[:hovered]))
    pop = (f'<div style="position:absolute;left:215px;top:{top}px;width:max-content;max-width:400px;'
           'border-radius:8px;border:1px solid rgba(255,255,255,0.12);background:#2a2b32;'
           'box-shadow:0 8px 24px rgba(0,0,0,0.45);padding:9px 12px;font-size:12px;line-height:18px">'
           f'{detail}</div>')
    editor = f'<div style="position:relative;flex:1;min-height:0;display:flex;flex-direction:column">{editor_area(rows)}{pop}</div>'
    return head + editor + modeline(right=None, minga='<span style="color:#8f8d88">blame</span>')

def blame_gtk_window(inner, title, path):
    # GNOME's header bar, as on Linux_WindowFrame: title, wordmark and only the system Close.
    header = (
        '<div style="height:38px;flex:none;display:flex;align-items:center;justify-content:flex-end;padding:0 7px;'
        'background:#222329;border-bottom:1px solid rgba(255,255,255,0.06);position:relative;font-size:12.5px">'
        '<span style="position:absolute;left:14px;font-family:\'Instrument Serif\',serif;font-style:italic;'
        'font-size:15px;color:#8f8d88">minga</span>'
        f'<div style="position:absolute;left:0;right:0;text-align:center;pointer-events:none"><b>{title}</b> '
        f'<span style="color:#8f8d88">{path}</span></div>'
        '<span aria-label="Close window" style="width:24px;height:24px;border-radius:12px;background:rgba(255,255,255,0.10);'
        'display:flex;align-items:center;justify-content:center">×</span></div>'
    )
    return macwin(inner, title=title, path=path, w=944, h=351).replace(B.titlebar(title, path), header, 1)

task_detail = ('<b style="color:#b98cf0">Minga · 4 minutes ago</b>'
               '<div>Task: Show the plan limit instead of “rate limited”</div>'
               '<div style="color:#a5a39e">Unreviewed · change 1 of 2 · <kbd>↩</kbd> open the conversation</div>')
commit_detail = ('<b>Jamie Smith · 2 hours ago</b>'
                 '<div><code>3e190f2</code> · Show workspace status and usage limit</div>'
                 '<div style="color:#a5a39e"><kbd>↩</kbd> open this commit</div>')
mac = macwin(blame_editor(2, task_detail), h=342)
gtk = blame_gtk_window(blame_editor(0, commit_detail), "chrome_state.ex", "lib/minga_editor/session")
write("Batch4_git_blame.dc.html", board(
    "Batch 4: Blame",
    ("macOS", "Open with SPC g B or mode pill › Git › Blame. Hover a Minga group to see its task and review state."),
    mac, "", labeled("GTK4", "Same editor with a Linux frame and no menu bar. Hover a commit group to see its details.", gtk),
    [
        ("K or hover a group", "git.blame (details for that group)"),
        ("↩ or click a Minga group", "minga.conversation (its exact writing task)"),
        ("↩ or click a commit group", "git.log (its exact commit)"),
        ("SPC g B or mode pill › Git › Blame", "edit.plain (toggle closed)"),
        ("q with blame focus, or click Close", "edit.plain (same source text)"),
    ],
    "The existing 32 pt pane rail holds Blame and Close above the source, with a 24 pt Close target. Real blank lines belong to their groups. The column stays aligned through scrolling, wrapping, folds and edits, leaving the existing gutter marks in place. Known uncommitted human lines read You · now. Unavailable attribution never looks human, and mixed, missing or stale evidence never opens a substitute. In the plain file, q still records a macro."
))

