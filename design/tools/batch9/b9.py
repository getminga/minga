"""Batch 9: the question card (minga.question).

Minga asks you something (the ask_user tool): one to four questions, each with two to four options of a label and a description, optionally multi-select, and always a typed answer. The card sits in the conversation pane, between the transcript and the composer, where today's "Answer question" strip sits. It never floats over the file.

Writes four boards: the macOS card at rest, the macOS states (multi-select, four questions with one answered, the typed answer focused, a narrow pane), and the TUI at 120x40 and at 80x24.
"""
import os as _os
TOOLS = _os.path.dirname(_os.path.dirname(_os.path.abspath(__file__)))
import os, textwrap
S = TOOLS
src = open(S + "/batch1/b1.py").read()
head = src[:src.index("# ===== 1.")]
os.environ.setdefault("OUT_DIR", S + "/batch9/out")
exec(head)
OUT = os.environ["OUT_DIR"]; os.makedirs(OUT, exist_ok=True)

AMB = "#f2b544"          # needs-you role
SEL = "#2c3e57"          # list selection fill
ACC = "#6cb8f5"          # accent (focus, selected key)
KEY = "#b98cf0"          # key glyphs in transient surfaces
MONO = "ui-monospace,'SF Mono',Menlo,monospace"

# ---------------------------------------------------------------- content
# One ask with four questions. The single-question frames reuse question 1 or 2 on its own.
Q = [
    dict(head="Reset time", multi=False,
         text="When the plan limit is reached, how should the modeline say when it resets? The provider sends both a reset timestamp and a retry-after window, and they can disagree by a few minutes.",
         opts=[("Clock time", "“Resets 14:30”. Uses the provider’s reset timestamp in your time zone, so it stays right if you leave Minga open."),
               ("Countdown", "“Resets in 40 min”. Uses retry-after and updates every minute, so the modeline changes while you work."),
               ("Both, clock first", "“Resets 14:30 · 40 min”. The most precise, but the segment is wider and drops sooner in a narrow window.")]),
    dict(head="Where", multi=True,
         text="Where else should the limit show, besides the modeline? Choose any.",
         opts=[("Tasks drawer row", "“Waiting · plan limit, resets 14:30” on the waiting task’s row."),
               ("Conversation", "A one-line notice under the last step, with Retry once the limit resets."),
               ("Desktop notification", "Only while Minga is in the background and a task was waiting on the limit."),
               ("Echo area", "One line when the limit is first hit, then it clears.")]),
    dict(head="Retry", multi=False,
         text="Should Minga retry on its own once the limit resets?",
         opts=[("Retry automatically", "The waiting task continues at the reset time without asking."),
               ("Ask me first", "The task stays Waiting and the row offers r Retry when the limit resets.")]),
    dict(head="Tests", multi=False,
         text="Add a test for the 429 classifier now, or leave it for the test task?",
         opts=[("Add it now", "One test in usage_limit_test.exs for the usage_limit_reached body."),
               ("Leave it", "The “Add tests for the usage-limit classifier” task covers it.")]),
]

# ---------------------------------------------------------------- macOS parts
def checkbox(on, focus=False):
    if on:
        return f'<span style="width:14px;height:14px;flex:none;border-radius:4px;background:{ACC};display:inline-flex;align-items:center;justify-content:center;color:#1e1f24;font-size:11px;font-weight:800;line-height:1">✓</span>'
    return f'<span style="width:12px;height:12px;flex:none;border-radius:4px;border:1.5px solid {"#c9c7c2" if focus else "#7a7c85"}"></span>'

def m_option(n, label, desc, sel=False, multi=False, checked=False, chosen=False, keyw=22):
    bg = f"background:{SEL};box-shadow:inset 3px 0 0 {ACC};" if sel else ""
    kc = ACC if sel else KEY
    box = f'<span style="width:22px;flex:none;display:flex;align-items:center;height:18px">{checkbox(checked, sel)}</span>' if multi else ""
    tick = f'<span style="color:#7fbf7a;font-size:12px;margin-left:8px">✓ chosen</span>' if chosen else ""
    return f'''<div style="display:flex;align-items:flex-start;border-radius:5px;padding:3px 10px 4px 10px;min-height:18px;{bg}">
<span style="width:{keyw}px;flex:none;font-family:{MONO};font-size:12px;font-weight:700;color:{kc};line-height:18px">{n}</span>{box}
<span style="flex:1;min-width:0"><span style="display:block;font-size:13px;font-weight:600;color:#ecebe8;line-height:18px">{label}{tick}</span><span style="display:block;font-size:12px;color:#a5a39e;line-height:17px">{desc}</span></span></div>'''

def m_field(n, text=None, focus=False, keyw=22, multi=False):
    bc = "#5b9bd5" if focus else "#3a3b43"
    caret = f'<span style="display:inline-block;width:2px;height:15px;background:{ACC};vertical-align:-3px;margin-left:1px"></span>' if focus else ""
    body = f'<span style="color:#ecebe8">{text}</span>{caret}' if text else f'<span style="color:#7a7c85">Type an answer…</span>{caret}'
    pad = f'<span style="width:22px;flex:none"></span>' if multi else ""
    bg = f"background:{SEL};box-shadow:inset 3px 0 0 {ACC};" if focus else ""
    return f'''<div style="display:flex;align-items:flex-start;border-radius:5px;padding:4px 10px;{bg}">
<span style="width:{keyw}px;flex:none;font-family:{MONO};font-size:12px;font-weight:700;color:{ACC if focus else KEY};line-height:26px">{n}</span>{pad}
<span style="flex:1;min-width:0;min-height:18px;padding:4px 8px;border-radius:6px;border:1px solid {bc};background:#1b1c21;font-size:13px;line-height:18px">{body}</span></div>'''

def chip(label, state):
    if state == "done":
        return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;color:#7fbf7a;font-size:11.5px"><span>✓</span><span style="color:#c9c7c2">{label}</span></span>'
    if state == "cur":
        return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;background:{SEL};color:#ecebe8;font-weight:600;font-size:11.5px;box-shadow:inset 0 -2px 0 {ACC}">{label}</span>'
    return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;color:#8f8d88;font-size:11.5px"><span>○</span><span>{label}</span></span>'

def mhint(k_, l_): return f'<span style="display:inline-flex;gap:4px;white-space:nowrap"><span style="font-family:{MONO};color:#c9c7c2">{k_}</span><span style="color:#7a7c85">{l_}</span></span>'

def button(label, primary=False, focus=False):
    if primary:
        st = f"background:{ACC};color:#1e1f24;font-weight:600;"
    else:
        st = "background:#30313a;color:#dcdce2;"
    ring = f"box-shadow:0 0 0 2px #1e1f24,0 0 0 4px {ACC};" if focus else ""
    return f'<span style="display:inline-flex;align-items:center;height:22px;padding:0 10px;border-radius:6px;font-size:12px;white-space:nowrap;{st}{ring}">{label}</span>'

def m_card(qi, steps=None, hl=0, checked=(), chosen=None, field=None, field_focus=False, hints=None, submit=None, single_text=None):
    """One card. steps: list of 'done'/'cur'/'todo' for a multi-question ask, None for one question."""
    q = Q[qi]
    n_opts = len(q["opts"])
    rows = []
    for i, (lab, desc) in enumerate(q["opts"]):
        rows.append(m_option(i + 1, lab, desc, sel=(hl == i and not field_focus), multi=q["multi"], checked=(i in checked), chosen=(chosen == i)))
    rows.append(m_field(n_opts + 1, field, field_focus, multi=q["multi"]))
    right = ""
    strip = ""
    if steps:
        cur = steps.index("cur") + 1
        done = steps.count("done")
        right = f'<span style="color:#a5a39e;font-size:12px;white-space:nowrap">{cur} of {len(steps)}</span>'
        strip = '<div style="display:flex;flex-wrap:wrap;gap:4px;margin:6px 0 0 -8px">' + "".join(chip(Q[i]["head"], s) for i, s in enumerate(steps)) + "</div>"
    head = f'''<div style="display:flex;align-items:center;gap:6px;height:20px">{B.st("Needs you",13)}<span style="font-size:12px;font-weight:600;color:{AMB}">Minga asks</span><span style="color:#8f8d88;font-size:12px">· {q["head"]}</span><span style="flex:1"></span>{right}</div>'''
    hints = hints or []
    hint_html = "".join(mhint(k_, l_) for k_, l_ in hints)
    sub = submit or ""
    return f'''<div style="flex:none;margin:0 14px 10px;border:1px solid {AMB};border-radius:8px;background:#23242a;padding:12px 12px 10px">
{head}{strip}
<div style="margin:10px 0 10px;font-size:13px;line-height:19px;font-weight:600;color:#ecebe8">{q["text"]}</div>
<div style="display:flex;flex-direction:column;gap:2px;margin:0 -6px">{"".join(rows)}</div>
<div style="margin-top:10px;padding-top:8px;border-top:1px solid #33343c;display:flex;align-items:center;flex-wrap:wrap;gap:6px 14px;font-size:11.5px">{hint_html}<span style="flex:1"></span>{sub}</div></div>'''

def m_composer(text=None, focus=False):
    bc = "#5b9bd5" if focus else "#3a3b43"
    t = f'<span style="color:#ecebe8">{text}</span>' if text else '<span style="color:#7a7c85">Message Minga</span>'
    return f'<div style="flex:none;margin:0 14px 12px;border:1px solid {bc};border-radius:8px;padding:8px 10px;font-size:13px;line-height:19px">{t}</div>'

def m_transcript(short=False):
    lines = [f'<div style="color:#6cb8f5;font-size:11px;font-weight:600">You</div><div>Show the plan limit and when it resets instead of “rate limited”.</div>',
             f'<div style="display:flex;gap:8px;color:#a5a39e">{B.st("Done",13)}Read native.ex and found where 429s are classified</div>',
             f'<div style="display:flex;gap:8px;color:#a5a39e">{B.st("Done",13)}Edited retry.ex so a usage limit is not retried <span style="color:#7fbf7a">+12</span> <span style="color:#e5707a">−3</span></div>',
             f'<div style="color:#b98cf0;font-size:11px;font-weight:600;margin-top:4px">Minga</div><div style="color:#dcdce2">The 429 body carries both a reset time and a retry-after window. Before I change the modeline I need a decision on how to show it.</div>',
             f'<div style="display:flex;gap:8px;color:#c9c7c2">{B.st("Needs you",13)}Asked you a question · waiting for your answer</div>']
    if short:
        lines = lines[3:]
    return f'<div style="flex:1;min-height:0;overflow:hidden;padding:12px 18px;display:flex;flex-direction:column;justify-content:flex-end;gap:7px;font-size:13px;line-height:19px">{"".join(lines)}</div>'

def m_pane(card, width=None, short=False, composer_focus=False, border=True):
    w = f"width:{width}px;flex:1;" if width else "flex:1;min-width:0;"
    bl = "border-left:1px solid rgba(255,255,255,0.08);" if border else ""
    hdr = f'<div style="height:30px;flex:none;display:flex;align-items:center;gap:8px;padding:0 16px;border-bottom:1px solid rgba(255,255,255,0.06);font-size:12px;white-space:nowrap;overflow:hidden">{B.st("Needs you",12)}<span style="font-weight:600;overflow:hidden;text-overflow:ellipsis">Show the plan limit instead of “rate limited”</span><span style="color:#8f8d88">4 min</span></div>'
    return f'<div style="{w}display:flex;flex-direction:column;{bl}background:#1e1f24;min-height:0">{hdr}{m_transcript(short)}{card}{m_composer(focus=composer_focus)}</div>'

def needs_modeline(file=None, pos="12:1"):
    m = f'<span style="display:flex;align-items:center;gap:6px;color:{AMB}">{B.st("Needs you",12)}Needs you</span>'
    minga = f'{B.st("Needs you",13)}<span style="color:#b98cf0">Minga</span><span style="color:#8f8d88">2/3</span>'
    return modeline(mode="NORMAL", file=file, minga=f'{m}<span style="width:14px"></span>{minga}', right=None, pos=pos)

CARD_HINTS_ONE = [("1–3", "choose"), ("j k", "move"), ("i", "type"), ("n", "don’t answer"), ("esc", "later")]

# ---------------------------------------------------------------- page
def page(title, body, h=900):
    return f'''<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>{H.escape(title)}</title><script src="./support.js"></script></head><body><x-dc>
<helmet><link rel="preconnect" href="https://fonts.googleapis.com"><link href="https://fonts.googleapis.com/css2?family=Instrument+Serif:ital@0;1&display=swap" rel="stylesheet"><style>body{{margin:0}}{CSSX}
.nt{{font-family:-apple-system,system-ui,sans-serif;font-size:11.5px;line-height:17px;color:#a5a39e}}.nt h4{{margin:0 0 6px;font-size:12px;color:#e6e4df;font-weight:600}}.nt p{{margin:0 0 7px}}.nt code{{font-family:'SF Mono',Menlo,monospace;font-size:11px;color:#c9c7c2}}.nt .t{{color:#b98cf0;font-family:'SF Mono',Menlo,monospace;font-size:10.5px}}
.kt{{display:grid;grid-template-columns:max-content 1fr;gap:3px 12px}}.kt code{{color:#b98cf0;font-weight:700}}</style></helmet>
<div style="width:1440px;height:{h}px;box-sizing:border-box;background:#141519;color:#e6e4df;font-family:-apple-system,system-ui,sans-serif;border-radius:12px;overflow:hidden;padding:18px 24px;display:flex;flex-direction:column;gap:14px">
{body}
</div>
</x-dc><script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":1440,"height":{h}}}}}'>class Component extends DCLogic {{ renderVals() {{ return {{}}; }} }}</script></body></html>'''

def label(a, b): return f'<div class="lab"><b>{a}</b>  {b}</div>'
def keytable(rows): return '<div class="kt">' + "".join(f'<code>{H.escape(k_)}</code><span>{v}</span>' for k_, v in rows) + '</div>'
def exits(rows): return "".join(f'<div><code>{H.escape(a)}</code> &nbsp;→&nbsp; <span class="t">{t}</span></div>' for a, t in rows)

KEYS = [("1–9", "Choose that option. With one question, choosing sends. With several, it records the answer and moves to the next unanswered question. In a multi-select question it toggles."),
        ("j k  ↓ ↑", "Move the highlight. The typed answer is the last row."),
        ("↩", "Choose the highlighted option; in a multi-select question, confirm the ticks and move on; on Submit, send."),
        ("space", "Tick or untick the highlighted option (multi-select)."),
        ("i", "Type an answer: focus the field. Its number does the same."),
        ("Tab  ⇧Tab", "Next / previous question, then Submit (several questions only)."),
        ("⌘↩", "Send every answer from anywhere in the card (macOS; ↩ on Submit in the terminal)."),
        ("n", "Don’t answer. Minga is told you declined and carries on."),
        ("esc", "Later: focus goes to the composer; the question stays in Needs you and Tasks.")]
FIELD_KEYS = [("typing", "Edits the answer; the readline keys work as in every prompt."),
              ("↩", "Keep the answer (and send it, with one question)."),
              ("esc", "Back to the options; the text is kept."),
              ("Tab  ⇧Tab", "Next / previous question, keeping the text.")]
MOUSE = [("click a row", "Choose it (tick it in a multi-select question)."),
         ("click the field", "Type an answer."),
         ("click a step", "Go to that question."),
         ("Submit · Send", "Send the answers."),
         ("click a footer hint", "Run it: Don’t answer, Later, Type. Every hint is a click."),
         ("click the composer", "Later: the question stays pending.")]

# ================================================================ board 1: macOS, one question at rest
card1 = m_card(0, hl=0, hints=CARD_HINTS_ONE)
left = f'<div style="width:600px;flex:none;overflow:hidden;padding-top:6px;font-family:{MONO};font-size:13px;color:#c9c7c2">{code(13, minga="unreviewed")}</div>'
mac = macwin(f'<div style="flex:1;min-height:0;display:flex">{left}{m_pane(card1)}</div>' + needs_modeline(), title="", path="", h=620)
notes = f'''<div style="display:flex;gap:28px">
<div class="nt" style="width:520px"><h4>Keys while the card has focus</h4>{keytable(KEYS)}</div>
<div class="nt" style="width:330px"><h4>In the typed answer</h4>{keytable(FIELD_KEYS)}<h4 style="margin-top:12px">Mouse</h4>{keytable(MOUSE)}</div>
<div class="nt" style="flex:1"><h4>Exits</h4>{exits([("1–3 or ↩, or click a row", "minga.conversation (answer sent; Minga continues)"), ("i then ↩, or click the field", "minga.conversation (typed answer sent)"), ("n / Don’t answer", "minga.conversation (declined)"), ("esc / click the composer", "minga.conversation (later; still Needs you)")])}
<p style="margin-top:10px">The card takes keys whenever the conversation has focus and the composer does not, as the approval card does. It never takes focus from the composer while you type: <code>esc esc</code> from Insert lands on it. Single-key answers are ignored for 300 ms after the card appears.</p></div></div>'''
write("Batch9_minga_question.dc.html", page("Batch 9: Minga asks a question", label("Minga asks one question", "an inline card above the composer, the whole question and every description shown; 1–3 choose and send") + mac + notes, h=1040))

# ================================================================ board 2: macOS states
PH = 700
# a. multi-select, one question
card_multi = m_card(1, hl=2, checked=(0, 2), hints=[("1–4", "tick"), ("space", "tick"), ("i", "type"), ("esc", "later")], submit=button("Send 2 ↩", primary=True))
fa = m_pane(card_multi, width=440, border=False)
# b. four questions, one answered, on question 3 (question 2 skipped with Tab)
card_steps = m_card(2, steps=["done", "todo", "cur", "todo"], hl=0, hints=[("1–2", "choose"), ("Tab ⇧Tab", "question"), ("i", "type"), ("esc", "later")], submit=button("Submit · 1 of 4 answered"))
fb = m_pane(card_steps, width=440, border=False)
# c. typed answer focused, last question, three answered
card_typed = m_card(3, steps=["done", "done", "done", "cur"], field="Add it now, and also cover a 429 without a body", field_focus=True, hints=[("↩", "keep"), ("esc", "options"), ("⌘↩", "submit")], submit=button("Submit · 3 of 4 answered"))
fc = m_pane(card_typed, width=440, border=False)
def frame(lab, sub, inner, w=440, h=PH):
    return f'<div style="flex:none;width:{w}px"><div class="lab"><b>{lab}</b>  {sub}</div><div style="width:{w}px;height:{h}px;border-radius:10px;overflow:hidden;border:1px solid #2e3038;display:flex;flex-direction:column;background:#1e1f24;color:#ecebe8;font-size:13px">{inner}</div></div>'
row1 = f'''<div style="display:flex;gap:24px">{frame("Multi-select", "space or the number ticks; Send names the count", fa)}{frame("Four questions, one answered", "question 2 skipped with Tab, still ○", fb)}{frame("Typing an answer", "↩ keeps it, esc goes back to the options", fc)}</div>'''
write("Batch9_minga_question_states.dc.html", page("Batch 9: question card states (macOS)", row1 + f'''<div class="nt" style="display:flex;gap:28px"><div style="width:440px"><h4>Multi-select</h4><p>A checkbox sits between the number and the label. The number or space ticks; ↩ (or Send) sends with one question and moves to the next question with several. Send names how many are ticked. A typed answer is sent with the ticks.</p></div>
<div style="width:440px"><h4>Several questions</h4><p>One card. The step strip names each question by its short header: ✓ answered, ○ not yet, the current one highlighted; click a step to go there. “3 of 4” is the position, Submit counts the answers. Submit always sends; a question left unanswered is sent as not answered, so Minga can ask again.</p></div>
<div style="flex:1"><h4>The typed answer</h4><p>Always the last row, numbered after the options. In a single-choice question a typed answer replaces the chosen option. The field grows with its text and never scrolls sideways.</p></div></div>''', h=900))

# ================================================================ board 3: macOS narrow pane
card_narrow = m_card(0, hl=1, hints=CARD_HINTS_ONE)
narrow = f'<div style="width:340px;flex:none;display:flex;flex-direction:column;border-left:1px solid rgba(255,255,255,0.08);min-height:0">{m_pane(card_narrow, border=False)}</div>'
leftn = f'<div style="flex:1;overflow:hidden;padding-top:6px;font-family:{MONO};font-size:13px;color:#c9c7c2">{code(13, minga="unreviewed")}</div>'
macn = macwin(f'<div style="flex:1;min-height:0;display:flex">{leftn}{narrow}</div>' + needs_modeline(), title="", path="", w=1100, h=860)
write("Batch9_minga_question_narrow.dc.html", page("Batch 9: question card in a narrow pane (macOS)", f'<div style="display:flex;gap:24px;align-items:flex-start"><div>{label("A 340 pt conversation pane", "the question and descriptions wrap; nothing truncates; the footer hints wrap to a second line")}{macn}</div><div class="nt" style="flex:1;padding-top:24px"><h4>Narrow widths</h4><p>The card is as wide as the pane minus its insets. The question and every description wrap; they are never cut to one line, which is the failure of today’s picker.</p><p>The footer hints keep their order and wrap onto a second line rather than drop, because a transient surface shows every action with its key.</p><p>When the card is taller than the space between the header and the composer, the transcript yields first, then the card scrolls inside itself. The composer stays visible.</p><p>The editor keeps its width rule: the pane shrinks before code does, so the card wraps rather than the code.</p></div></div>', h=920))

# ================================================================ TUI helpers
def wrap(t, w): return textwrap.wrap(t, w)
TSEL = "#24303d"; FIELD = "#2a2b32"

def t_card(W, qi, steps=None, hl=0, checked=(), field=None, field_focus=False, bottom=None, submit=None, decline=True):
    """Return a Grid for the card, sized to fit its content at width W."""
    q = Q[qi]; inner = W - 4; keyc = 4
    multi = q["multi"]; boxw = 4 if multi else 0
    lines = []  # list of (kind, payload)
    if steps:
        lines.append(("steps", None))
        lines.append(("blank", None))
    for l_ in wrap(q["text"], inner): lines.append(("q", l_))
    lines.append(("blank", None))
    for i, (lab, desc) in enumerate(q["opts"]):
        lines.append(("opt", (i, lab)))
        for d_ in wrap(desc, inner - keyc - boxw): lines.append(("desc", (i, d_)))
    ftxt = field or ""
    fl = wrap(ftxt, inner - keyc - boxw - 2) if ftxt else [""]
    for j, f_ in enumerate(fl): lines.append(("field", (j, f_, j == len(fl) - 1)))
    if submit or decline:
        lines.append(("blank", None)); lines.append(("foot", None))
    h = len(lines) + 2
    g = G.Grid(W, h, bg=G.BG)
    right = [(f"{steps.index('cur') + 1} of {len(steps)}", G.SUB)] if steps else None
    g.box(0, 0, h, W, AMB, G.BG, title=[("◉ ", AMB), ("Minga asks", AMB, "b"), (f" · {q['head']}", G.DIM)], right=right, bottom=bottom)
    for r, (kind, p) in enumerate(lines, start=1):
        if kind == "steps":
            x = 2
            for i, s in enumerate(steps):
                lab = Q[i]["head"]
                if s == "done": x = g.segs(r, x, [("✓ ", G.GREEN), (lab, G.SUB)])
                elif s == "cur": x = g.segs(r, x, [(f" {lab} ", G.TXT, SEL, "b")])
                else: x = g.segs(r, x, [("○ ", G.DIM), (lab, G.DIM)])
                x += 2
        elif kind == "q":
            g.put(r, 2, p, G.TXT, None, "b")
        elif kind == "opt":
            i, lab = p
            on = (hl == i and not field_focus)
            if on: g.bgrow(r, 1, W - 2, TSEL); g.put(r, 1, "▌", ACC, TSEL)
            g.put(r, 2, f"{i + 1}", ACC if on else KEY, TSEL if on else None, "b")
            if multi: g.put(r, 2 + keyc, "[x]" if i in checked else "[ ]", ACC if i in checked else G.SUB, TSEL if on else None)
            g.put(r, 2 + keyc + boxw, lab, G.TXT, TSEL if on else None, "b")
        elif kind == "desc":
            i, d_ = p
            on = (hl == i and not field_focus)
            if on: g.bgrow(r, 1, W - 2, TSEL); g.put(r, 1, "▌", ACC, TSEL)
            g.put(r, 2 + keyc + boxw, d_, G.SUB, TSEL if on else None)
        elif kind == "field":
            j, f_, last = p
            n = len(q["opts"]) + 1
            rb = TSEL if field_focus else None
            if field_focus: g.bgrow(r, 1, W - 2, TSEL); g.put(r, 1, "▌", ACC, TSEL)
            if j == 0: g.put(r, 2, f"{n}", ACC if field_focus else KEY, rb, "b")
            fx = 2 + keyc + boxw
            g.bgrow(r, fx, inner - keyc - boxw, FIELD)
            if ftxt:
                e = g.put(r, fx + 1, f_, G.TXT, FIELD)
                if last and field_focus: g.put(r, e, " ", None, ACC)
            else:
                g.put(r, fx + 1, "Type an answer…", G.DIM, FIELD)
        elif kind == "foot":
            if decline: g.segs(r, 2, [("n", G.TXT), (" don’t answer", G.DIM)])
            if submit:
                lab_, prim = submit
                g.put(r, W - 2 - len(lab_), lab_, "#1e1f24" if prim else G.TXT, ACC if prim else "#30313a", "b" if prim else None)
    return g

def t_conv(W, Hh, card, transcript_rows, composer="Message Minga", title_w=None):
    """A conversation pane of W x Hh: transcript at the bottom of its space, then the card, then the composer."""
    p = G.Grid(W, Hh, bg=G.BG)
    t = "Show the plan limit instead of “rate limited”"
    if title_w and len(t) > title_w: t = t[:title_w - 1] + "…"
    p.box(0, 0, Hh, W, G.FOCUS, G.BG, title=[("◉ ", AMB), (t, G.TXT, "b")], right=[("4 min", G.DIM)])
    comp_r = Hh - 4
    card_r = comp_r - card.h
    # transcript fills the rows above the card, bottom-aligned
    rows = transcript_rows[-(card_r - 1):] if card_r - 1 > 0 else []
    r0 = card_r - len(rows)
    for i, segs in enumerate(rows): p.segs(r0 + i, 2, segs)
    p.blit(card, card_r, 1)
    cb = G.Grid(W - 2, 3, bg=G.BG)
    cb.box(0, 0, 3, W - 2, G.BORDER, G.BG, title=[("Composer", G.DIM)])
    cb.put(1, 2, composer, G.FAINT)
    p.blit(cb, comp_r, 1)
    return p

TRANS = [[("You", G.BLUE, None, "b")], [("Show the plan limit and when it resets, not “rate limited”.", G.TXT)],
         [("● ", G.GREEN), ("Read native.ex and found where 429s are classified", G.SUB)],
         [("● ", G.GREEN), ("Edited retry.ex so a usage limit is not retried ", G.SUB), ("+12 ", G.GREEN), ("−3", G.RED)], [("", G.TXT)],
         [("Minga", G.PURPLE, None, "b")], [("The 429 body carries a reset time and a retry-after window.", G.TXT)],
         [("I need a decision before I change the modeline.", G.TXT)],
         [("◉ ", AMB), ("Asked you a question · waiting for your answer", G.TXT)]]

def t_modeline(g, r, W):
    g.fill(r, 0, W, "#25262c")
    x = g.segs(r, 0, [(" NORMAL ", "#12304a", G.BLUE, "b"), (" ", None, "#25262c"), (" ◉ Needs you ", AMB, "#3a3120", "b"), (" ", None, "#25262c"), (" ◉ Minga 2/3 ", G.PURPLE, "#25262c")])
    g.segs(r, W - 6, [(" 12:1 ", G.TXT, "#30313a")])

# ================================================================ board 4: TUI 120x40
TW1, TH1 = 120, 40
g = G.Grid(TW1, TH1)
CW = 66; LW = TW1 - CW
tc = G.Grid(LW, TH1 - 2); tcode(tc, 15, minga="unreviewed", dim=False, width=LW - 1)
g.blit(tc, 0, 0)
bot = [("1-4 space", G.TXT), (" tick  ", G.DIM), ("↩", G.TXT), (" next  ", G.DIM), ("Tab", G.TXT), (" question  ", G.DIM), ("i", G.TXT), (" type  ", G.DIM), ("esc", G.TXT), (" later", G.DIM)]
card = t_card(CW - 2, 1, steps=["done", "cur", "todo", "todo"], hl=2, checked=(0, 2), bottom=bot, submit=(" Submit · 1 of 4 answered ", False))
conv = t_conv(CW, TH1 - 2, card, TRANS, title_w=40)
g.blit(conv, 0, LW)
t_modeline(g, TH1 - 2, TW1)
g.segs(TH1 - 1, 0, [(" ", G.FAINT)])
tui1 = G.term(g.html("tg small"), "TUI · 120×40", "the card in the conversation split: needs-you border, header and step in the top border, keys in the bottom border")
note1 = f'''<div class="nt" style="flex:1;padding-top:22px"><h4>Same card, cell grid</h4>
<p>Rounded border in the needs-you colour. The top border carries <code>◉ Minga asks · Where</code> and the position <code>2 of 4</code>; the bottom border carries the keys, only while the card has focus.</p>
<p>The step strip is the first row: <code>✓</code> answered, <code>○</code> not yet, the current step in the selection tint. Click a step to go there.</p>
<p>Options are list rows: the number in a fixed key column, the label bold, the description wrapped under the label in the secondary colour. The highlighted option gets the full-width selection bar and <code>▌</code>.</p>
<p>Multi-select draws <code>[x]</code> and <code>[ ]</code> after the number. The typed answer is the last row, a tinted field.</p>
<p>Submit is a chip at the right of the last row; it fills with the accent once every question is answered. <code>n</code> Don’t answer sits at the left.</p>
<h4 style="margin-top:12px">Exits</h4>{exits([("Submit (↩ on it) / click Submit", "minga.conversation"), ("n / click don’t answer", "minga.conversation"), ("esc / click the composer", "minga.conversation (still Needs you)")])}</div>'''
write("Batch9_minga_question_tui.dc.html", page("Batch 9: question card (TUI 120x40)", f'<div style="display:flex;gap:24px;align-items:flex-start">{tui1}{note1}</div>', h=900))

# ================================================================ board 5: TUI 80x24
TW2, TH2 = 80, 24
def compact(field=None, focus=False, hl=0):
    g = G.Grid(TW2, TH2)
    if focus:
        bot = [("↩", G.TXT), (" send  ", G.DIM), ("esc", G.TXT), (" options  ", G.DIM), ("⌃U", G.TXT), (" clear", G.DIM)]
    else:
        bot = [("1-3", G.TXT), (" choose  ", G.DIM), ("j/k", G.TXT), (" move  ", G.DIM), ("i", G.TXT), (" type  ", G.DIM), ("n", G.TXT), (" don’t answer  ", G.DIM), ("esc", G.TXT), (" later", G.DIM)]
    card = t_card(TW2 - 2, 0, hl=hl, field=field, field_focus=focus, bottom=bot, decline=False)
    conv = t_conv(TW2, TH2 - 2, card, TRANS, title_w=46)
    g.blit(conv, 0, 0)
    t_modeline(g, TH2 - 2, TW2)
    return g
ga = compact(hl=0)
gb = compact(field="Clock time, but say “tomorrow 09:00” when the reset is after midnight", focus=True)
ta = G.term(ga.html(), "TUI · 80×24", "one question; the transcript yields rows to the card")
tb = G.term(gb.html(), "TUI · 80×24, typing", "i focuses the field; ↩ sends because there is one question")
note2 = f'''<div class="nt" style="display:flex;gap:28px"><div style="width:580px"><h4>At 80 columns</h4><p>The conversation is the whole window at this size, so the card is as wide as the terminal less the pane border. Descriptions wrap under the label; nothing is cut.</p><p>When rows run short the transcript gives up rows first; the card scrolls inside its border only when it alone is taller than the space above the composer, and the composer always stays.</p><p>The footer row with Don’t answer drops at this height; <code>n</code> stays in the bottom border, so the action keeps its key and the click moves to the border hint.</p></div>
<div style="flex:1"><h4>The typed answer</h4><p>The field grows a row per wrapped line. The bottom border switches to the field’s keys: <code>↩</code> sends (one question) or keeps (several), <code>esc</code> goes back to the options and keeps the text, <code>⌃U</code> clears, as in every prompt.</p><p>In a single-choice question a typed answer replaces the chosen option. With a terminal that cannot send <code>⌘</code>, Submit is reached with Tab after the last question and run with <code>↩</code>.</p></div></div>'''
write("Batch9_minga_question_tui_compact.dc.html", page("Batch 9: question card (TUI 80x24)", f'<div style="display:flex;gap:24px">{ta}{tb}</div>' + note2, h=640))
