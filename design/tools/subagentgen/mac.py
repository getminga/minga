import os as _os
TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
BOARDS = _os.environ.get("BOARDS_DIR", _os.path.join(TOOLS, "..", "boards"))  # committed boards, read only
OUT_DIR = _os.environ.get("OUT_DIR", _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), "out"))
_os.makedirs(OUT_DIR, exist_ok=True)
W='<svg width="13" height="13" viewBox="0 0 16 16" aria-label="Working" style="flex:none;vertical-align:-2px"><circle cx="8" cy="8" r="5.5" fill="none" stroke="#a463e6" stroke-opacity="0.28" stroke-width="1.5"/><path d="M8 2.5 A5.5 5.5 0 0 1 13.5 8" fill="none" stroke="#a463e6" stroke-width="1.5" stroke-linecap="round"/><circle cx="13.5" cy="8" r="2.1" fill="#a463e6"/></svg>'
D='<svg width="13" height="13" viewBox="0 0 16 16" aria-label="Done" style="flex:none;vertical-align:-2px"><circle cx="8" cy="8" r="3.4" fill="#7fbf7a"/></svg>'
def g(s,size):
    return s.replace('width="13" height="13"',f'width="{size}" height="{size}"')
def step(glyph,text,right=""):
    return f'<div style="display:flex;align-items:center;gap:8px;font-size:12.5px;color:#a5a39e">{glyph}<span>{text}</span><span style="flex:1"></span><span>{right}</span></div>'
# The task summary yields before the subagent label or state.
def subagent_call(role,summary,glyph,state,progress=""):
    return f'<div style="display:flex;align-items:center;gap:6px;font-size:12px;color:#a5a39e;min-height:26px;padding:0 6px;border-radius:6px"><span style="font-size:11px;font-weight:600;flex:none">{role}</span><span style="color:#ecebe8;font-weight:500;flex:1;min-width:0;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">{summary}</span><span style="display:flex;align-items:center;gap:4px;flex:none;font-weight:500;color:#ecebe8">{glyph}{state}</span><span style="font-size:11px">{progress}</span><span aria-label="Inspect" style="color:#a5a39e">›</span></div>'
left=f'''<div style="flex:1;min-width:0;display:flex;flex-direction:column;background:#1e1f24">
  <div class="mono" style="height:28px;flex:none;display:flex;align-items:center;gap:8px;padding:0 22px;border-bottom:1px solid rgba(255,255,255,0.06);font-size:12px;color:#a5a39e">{g(W,12)}<span style="color:#ecebe8;font-family:-apple-system,sans-serif">Review the marketing site for unfair claims</span><span style="flex:1"></span><span>8 min · GPT-6.2 Sol</span></div>
  <div style="flex:1;padding:18px 16px 0"><div style="max-width:760px;margin:0 auto;display:flex;flex-direction:column;gap:14px;font-size:13.5px;line-height:21.5px">
    <div style="padding:9px 14px 11px;border-radius:10px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.10);color:#ecebe8">Read the five site pages as a skeptical senior engineer coming from Hacker News. Any unfair claims about other editors? Any jargon that does not land?</div>
    <div style="color:rgba(236,235,232,0.85)">I will split this four ways: facts, fairness, jargon, and how skeptics react to change. Then I will put the hardest hits in one list.</div>
    <div style="display:flex;flex-direction:column;gap:2px">
      {step(D,"Read index.html","0.2 s")}
      {subagent_call("Scout","Review the remote-host indicator at a narrow chat width.",W,"Working")}
      {subagent_call("","4 subagents",W,"Working","1 of 4 reports in")}
    </div>
    <div style="color:rgba(236,235,232,0.85)">1 of 4 reports in, from the Editorial and Jargon Roaster. Waiting on the other three before I put the findings together.</div>
    {step(W,'<span style="color:#b98cf0">3 subagents working</span>')}
  </div></div>
  <div style="margin:0 22px 12px;border:1px dashed rgba(255,255,255,0.16);border-radius:8px;padding:10px 12px 10px">
    <div style="font-size:11px;color:#8f8d88;margin-bottom:6px">Board note: the subagent activity row opens the first subagent its <span class="mono" style="color:#b98cf0">task</span> call started; in the peek, <span class="mono" style="color:#6cb8f5">]]</span> and <span class="mono" style="color:#6cb8f5">[[</span> step through that call's 4 subagents</div>
    <div style="font-size:11px;color:#8f8d88;margin-bottom:6px">Board note: <span class="mono" style="color:#b98cf0">SPC a l</span> shows the same agent as a tree in the agents drawer</div>
    <div class="mono" style="font-size:12px;line-height:17px;color:#c9c7c2">
      <div style="display:flex;align-items:center;gap:8px">{W}<span style="color:#ecebe8;font-weight:600;font-family:-apple-system,sans-serif">Review the marketing site for unfair claims</span><span style="flex:1"></span><span style="color:#a5a39e">1 of 4 reports in</span><span style="color:#7a7c85;width:30px;text-align:right">8m</span></div>
      <div style="display:flex;align-items:center;gap:8px"><span style="color:#62656f">├─</span>{W}<span style="width:270px">Fact-Check Auditor</span><span style="color:#a5a39e">reading compare.html</span><span style="flex:1"></span><span style="color:#7a7c85;width:30px;text-align:right">3m</span></div>
      <div style="display:flex;align-items:center;gap:8px"><span style="color:#62656f">├─</span>{W}<span style="width:270px">Competitive Fairness Critic</span><span style="color:#a5a39e">checking 9 claims</span><span style="flex:1"></span><span style="color:#7a7c85;width:30px;text-align:right">3m</span></div>
      <div style="display:flex;align-items:center;gap:8px;background:rgba(108,184,245,0.12);margin:0 -6px;padding:0 6px;border-radius:4px"><span style="color:#62656f">├─</span>{D}<span style="width:270px">Editorial and Jargon Roaster</span><span style="color:#7fbf7a">Done · sent to parent</span><span style="flex:1"></span><span style="color:#7a7c85;width:30px;text-align:right">3m</span></div>
      <div style="display:flex;align-items:center;gap:8px"><span style="color:#62656f">└─</span>{W}<span style="width:270px">Driving Technical Change Skeptics</span><span style="color:#a5a39e">persona 4 of 7</span><span style="flex:1"></span><span style="color:#7a7c85;width:30px;text-align:right">3m</span></div>
    </div>
  </div>
  <div class="mono" style="margin:0 22px 14px;padding:10px 12px;border-radius:8px;background:#23242a;border:1px solid rgba(255,255,255,0.08);min-height:44px;box-sizing:border-box;font-size:13px;color:#7a7c85">Tell Minga what to change next</div>
</div>'''
def strip():
    items=[(D,True),(W,False),(W,False),(W,False)]
    out=""
    for gl,sel in items:
        st="padding:5px;border:1px solid #6cb8f5;border-radius:6px;background:rgba(108,184,245,0.10);" if sel else "padding:5px;border:1px solid transparent;"
        out+=f'<span style="display:inline-flex;{st}">{g(gl,12)}</span>'
    return out
right=f'''<div style="width:620px;flex:none;display:flex;flex-direction:column;background:#222329;border-left:1px solid rgba(108,184,245,0.55)">
  <div style="flex:none;padding:12px 16px 8px;background:#282a31;border-bottom:1px solid rgba(255,255,255,0.09)">
    <div style="display:flex;align-items:center;gap:8px;font-size:12px;color:#a5a39e"><span style="flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis">Review the marketing site for unfair claims ›</span><span style="background:rgba(255,255,255,0.08);border-radius:6px;padding:5px 8px;color:#ecebe8">Close <span class="mono" style="color:#6cb8f5">q</span></span></div>
    <div style="margin-top:4px;color:#ecebe8;font-size:14px;font-weight:600">Editorial and Jargon Roaster</div>
    <div style="display:flex;align-items:center;gap:6px;margin-top:6px;font-size:12px;color:#a5a39e">{g(D,12)}<span style="color:#ecebe8;font-weight:500">Done</span><span>· 3m</span></div>
    <div style="display:flex;align-items:center;gap:6px;margin-top:8px;font-size:11px;color:#a5a39e"><span style="display:inline-flex;align-items:center;gap:4px">{strip()}</span><span class="mono">1 of 4</span><span style="flex:1"></span><span>‹ <span class="mono" style="color:#6cb8f5">[[</span></span><span>› <span class="mono" style="color:#6cb8f5">]]</span></span></div>
  </div>
  <div style="flex:1;overflow:hidden;padding:12px 16px 0;display:flex;flex-direction:column;gap:12px;font-size:13px;line-height:17px">
    <div>
      <div style="display:flex;align-items:center;gap:6px;font-size:13px;color:#a5a39e;padding:6px 8px;background:#282a31;border-radius:6px"><span>▸</span><span style="color:#ecebe8;font-weight:600;flex:1">Brief</span><span class="mono" style="color:#6cb8f5;font-size:11px">za</span></div>
    </div>
    <div>
      <div style="display:flex;align-items:center;gap:8px;font-size:12px;color:#a5a39e;margin-bottom:6px"><span style="color:#dcdce2;font-weight:600">Result</span><span>sent to parent · 2 min ago</span></div>
      <div style="padding:10px 12px;background:#282a31;border:1px solid rgba(255,255,255,0.09);border-radius:8px;color:#ecebe8;font-size:13px;line-height:20px;display:flex;flex-direction:column;gap:7px">
        <div>1. “BEAM-powered” appears six times before it is explained. Lead with what it does for the reader.</div>
        <div>2. “Supervision tree” on the home page is jargon for a Hacker News reader. Move it below the fold.</div>
        <div>3. The VS Code comparison calls it “bloated”. That reads as a cheap shot; show startup numbers instead.</div>
        <div style="color:#a5a39e">11 more findings in the full report.</div>
      </div>
    </div>
    <div>
      <div style="display:flex;align-items:center;gap:8px;font-size:12px;color:#a5a39e;margin-bottom:6px"><span style="color:#dcdce2;font-weight:600">So far</span></div>
      <div style="display:flex;flex-direction:column;gap:6px;margin-left:16px">
        {step(D,'Read <span style="color:#dcdce2">3 files</span>')}
        {step(D,'Flagged 14 phrases that only make sense to Elixir insiders')}
        {step(D,'Checked every comparison against its linked source')}
      </div>
    </div>
  </div>
  <div style="display:flex;align-items:center;margin:10px 16px 12px;padding:8px 12px;border-radius:12px;background:#282a31;border:1px solid rgba(255,255,255,0.09);min-height:40px;box-sizing:border-box;font-size:13px;color:#ecebe8"><span style="flex:1">Message this subagent</span><span class="mono" style="color:#6cb8f5;font-size:11px">i</span></div>
</div>'''
head=open(BOARDS+'/V41Talk.dc.html').read()
pre=head[:head.index('</div><div style="flex:1;display:flex;min-height:0">')]
pre=pre.replace("<title>V4.1: talking to Minga</title>","<title>V4.1: peeking at a subagent</title>")
pre+='  <div style="position:absolute;left:0;right:0;text-align:center;pointer-events:none"><span style="font-weight:600">Review the marketing site for unfair claims</span>  <span style="color:#8f8d88">with Editorial and Jargon Roaster · main</span></div>\n'
mode=f'''<div style="height:28px;flex:none;display:flex;align-items:center;gap:16px;padding:0 12px;background:#24252b;font-size:12px;color:#a5a39e">
  <span style="padding:1px 8px;border-radius:5px;background:rgba(108,184,245,0.22);color:#6cb8f5;font-weight:700;font-size:11px" class="mono">NORMAL</span>
  <span style="color:#ecebe8">*minga: Editorial and Jargon Roaster*</span>
  <span>main +11</span>
  <span style="display:flex;align-items:center;gap:6px;color:#b98cf0">{W}Minga 3 subagents working</span>
  <span style="flex:1"></span>
  <span class="mono">12:1</span>
</div>'''
tail='''</div>
</x-dc>
<script type="text/x-dc" data-dc-script data-props='{"$preview":{"width":1440,"height":900}}'>
class Component extends DCLogic {
  renderVals() {
    return {};
  }
}
</script>
</body>
</html>'''
out=pre+'</div><div style="flex:1;display:flex;min-height:0">'+left+right+'</div>'+mode+tail
open(OUT_DIR+"/V41SubagentMac.dc.html","w").write(out)
