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
         opts=[("Clock time", "“Resets 14:30”, from the provider’s reset timestamp in your time zone. It stays right if you leave Minga open, and it is the time the provider enforces.", True),
               ("Countdown", "“Resets in 40 min”. Uses retry-after and updates every minute, so the modeline changes while you work."),
               ("Both, clock first", "“Resets 14:30 · 40 min”. The most precise, but the segment is wider and drops sooner in a narrow window.")]),
    dict(head="Where", multi=True,
         text="Where else should the limit show, besides the modeline? Choose any.",
         opts=[("Agents drawer row", "“Waiting · plan limit, resets 14:30” on the waiting agent’s row, where you already look for why an agent stopped.", True),
               ("Desktop notification", "Only while Minga is in the background and an agent was waiting on the limit, so you hear about it without watching the window.", True),
               ("Agent view", "A one-line notice under the last step, with Retry once the limit resets."),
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

def m_option(n, label, desc, sel=False, multi=False, checked=False, chosen=False, keyw=22, rec=False, rec_style=None):
    bg = f"background:{SEL};box-shadow:inset 3px 0 0 {ACC};" if sel else ""
    kc = ACC if sel else KEY
    box = f'<span style="width:22px;flex:none;display:flex;align-items:center;height:18px">{checkbox(checked, sel)}</span>' if multi else ""
    tick = f'<span style="color:#7fbf7a;font-size:12px;margin-left:8px">✓ chosen</span>' if chosen else ""
    return f'''<div style="display:flex;align-items:flex-start;border-radius:5px;padding:3px 10px 4px 10px;min-height:18px;{bg}">
<span style="width:{keyw}px;flex:none;font-family:{MONO};font-size:12px;font-weight:700;color:{kc};line-height:18px">{n}</span>{box}
<span style="flex:1;min-width:0"><span style="display:block;font-size:12.5px;font-weight:600;color:#ecebe8;line-height:18px">{rec_label(label, rec, rec_style or REC_STYLE)}{tick}</span><span style="display:block;font-size:12px;color:#a5a39e;line-height:17px">{desc}</span></span></div>'''

FIELD_MAX_LINES = 6  # a typed answer grows to six lines, then the field scrolls inside itself

def m_field(n, text=None, focus=False, keyw=22, multi=False, scroll=0):
    bc = "#5b9bd5" if focus else "#3a3b43"
    caret = f'<span style="display:inline-block;width:2px;height:15px;background:{ACC};vertical-align:-3px;margin-left:1px"></span>' if focus else ""
    body = f'<span style="color:#ecebe8">{text}</span>{caret}' if text else f'<span style="color:#7a7c85">Type an answer…</span>{caret}'
    pad = f'<span style="width:22px;flex:none"></span>' if multi else ""
    bg = f"background:{SEL};box-shadow:inset 3px 0 0 {ACC};" if focus else ""
    return f'''<div style="display:flex;align-items:flex-start;border-radius:5px;padding:4px 10px;{bg}">
<span style="width:{keyw}px;flex:none;font-family:{MONO};font-size:12px;font-weight:700;color:{ACC if focus else KEY};line-height:26px">{n}</span>{pad}
<span style="flex:1;min-width:0;min-height:18px;max-height:{FIELD_MAX_LINES * 18}px;overflow:hidden;position:relative;padding:4px 8px;border-radius:6px;border:1px solid {bc};background:#1b1c21;font-size:13px;line-height:18px"><span style="display:block;margin-top:-{scroll}px">{body}</span>{field_thumb(scroll)}</span></div>'''

def field_thumb(scroll):
    if not scroll: return ""
    return f'<span style="position:absolute;right:2px;top:{12 + scroll // 3}px;width:3px;height:44px;border-radius:2px;background:#7a7c85"></span>'

REC_STYLE = "pill"  # macOS uses the pill (B), chosen on the comparison board; the TUI keeps dim text

def rec_label(label, rec, style):
    """The label with its Recommended tag. The tag's first word is glued to the label's last word so a wrap never leaves it alone on a line."""
    if not rec: return label
    if style == "pill":
        tag = '<span style="display:inline-block;font-weight:400;font-size:10.5px;line-height:14px;padding:0 6px;border-radius:4px;background:#2f3038;box-shadow:inset 0 0 0 1px #3a3b43;color:#a5a39e;vertical-align:1px">Recommended</span>'
    else:
        tag = '<span style="font-weight:400;font-size:12px;color:#a5a39e">Recommended</span>'
    head, _, last = label.rpartition(" ")
    return f'{head} <span style="white-space:nowrap">{last}&nbsp;&nbsp;{tag}</span>' if head else f'<span style="white-space:nowrap">{last}&nbsp;&nbsp;{tag}</span>'

def chip(label, state):
    if state == "done":
        return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;color:#7fbf7a;font-size:11.5px"><span>✓</span><span style="color:#c9c7c2">{label}</span></span>'
    if state == "cur":
        return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;background:{SEL};color:#ecebe8;font-size:11.5px;box-shadow:inset 0 -2px 0 {ACC}">{label}</span>'
    return f'<span style="display:inline-flex;align-items:center;gap:4px;padding:1px 8px;border-radius:4px;color:#8f8d88;font-size:11.5px"><span>○</span><span>{label}</span></span>'

def mhint(k_, l_): return f'<span style="display:inline-flex;gap:4px;white-space:nowrap"><span style="font-family:{MONO};color:#c9c7c2">{k_}</span><span style="color:#7a7c85">{l_}</span></span>'

def button(label, primary=False, focus=False):
    if primary:
        st = f"background:{ACC};color:#1e1f24;font-weight:600;"
    else:
        st = "background:#30313a;color:#dcdce2;"
    ring = f"box-shadow:0 0 0 2px #1e1f24,0 0 0 4px {ACC};" if focus else ""
    return f'<span style="display:inline-flex;align-items:center;height:22px;padding:0 10px;border-radius:6px;font-size:12px;white-space:nowrap;{st}{ring}">{label}</span>'

def m_card(qi, steps=None, hl=0, checked=(), chosen=None, field=None, field_focus=False, hints=None, submit=None, single_text=None, field_scroll=0):
    """One card. steps: list of 'done'/'cur'/'todo' for a multi-question ask, None for one question."""
    q = Q[qi] if isinstance(qi, int) else qi
    n_opts = len(q["opts"])
    rows = []
    for i, (lab, desc, *rec) in enumerate(q["opts"]):
        rows.append(m_option(i + 1, lab, desc, sel=(hl == i and not field_focus), multi=q["multi"], checked=(i in checked), chosen=(chosen == i), rec=bool(rec)))
    rows.append(m_field(n_opts + 1, field, field_focus, multi=q["multi"], scroll=field_scroll))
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
    return f'''<div style="flex:none;margin:0 16px 10px"><div style="max-width:760px;margin:0 auto;border:1px solid rgba(242,181,68,0.75);border-radius:10px;background:#1b1c21;padding:12px 12px 10px">
{head}{strip}
<div style="margin:10px 0 10px;font-size:13.5px;line-height:20px;font-weight:400;color:#ecebe8">{q["text"]}</div>
<div style="display:flex;flex-direction:column;gap:2px;margin:0 -6px">{"".join(rows)}</div>
<div style="margin-top:10px;padding-top:8px;border-top:1px solid #33343c;display:flex;align-items:center;flex-wrap:wrap;gap:6px 14px;font-size:11px">{hint_html}<span style="flex:1"></span>{sub}</div></div></div>'''

def m_composer(text=None, focus=False):
    bc = "#5b9bd5" if focus else "#3a3b43"
    t = f'<span style="color:#ecebe8">{text}</span>' if text else '<span style="color:#7a7c85">Message Minga</span>'
    return f'<div style="flex:none;margin:0 16px 12px"><div style="max-width:760px;margin:0 auto;border:1px solid {bc};border-radius:12px;padding:10px 14px;font-size:13.5px;line-height:20px">{t}</div></div>'

def m_transcript(short=False):
    lines = [f'<div style="padding:9px 14px 11px;border-radius:10px;background:rgba(255,255,255,0.04);border:1px solid rgba(255,255,255,0.10);color:#ecebe8">Show the plan limit and when it resets instead of “rate limited”.</div>',
             f'<div style="display:flex;flex-direction:column;gap:4px;font-size:12px;color:#a5a39e"><div style="display:flex;gap:8px">{B.st("Done",12)}Read native.ex and found where 429s are classified</div><div style="display:flex;gap:8px">{B.st("Done",12)}Edited retry.ex so a usage limit is not retried <span style="color:#7fbf7a">+12</span> <span style="color:#e5707a">−3</span></div></div>',
             f'<div style="color:rgba(236,235,232,0.85)">The 429 body carries both a reset time and a retry-after window. Before I change the modeline I need a decision on how to show it.</div>',
             f'<div style="display:flex;gap:8px;font-size:12px;color:#c9c7c2">{B.st("Needs you",12)}Asked you a question · waiting for your answer</div>']
    if short:
        lines = lines[2:]
    return f'<div style="flex:1;min-height:0;overflow:hidden;padding:12px 16px;display:flex;flex-direction:column;justify-content:flex-end"><div style="max-width:760px;width:100%;margin:0 auto;display:flex;flex-direction:column;gap:10px;font-size:13.5px;line-height:21.5px">{"".join(lines)}</div></div>'

def m_pane(card, width=None, short=False, composer_focus=False, border=True, composer=None):
    w = f"width:{width}px;flex:1;" if width else "flex:1;min-width:0;"
    bl = "border-left:1px solid rgba(255,255,255,0.08);" if border else ""
    hdr = f'<div style="height:30px;flex:none;display:flex;align-items:center;gap:8px;padding:0 16px;border-bottom:1px solid rgba(255,255,255,0.06);font-size:12px;white-space:nowrap;overflow:hidden">{B.st("Needs you",12)}<span style="font-weight:600;overflow:hidden;text-overflow:ellipsis">Show the plan limit instead of “rate limited”</span><span style="color:#8f8d88">4 min</span></div>'
    return f'<div style="{w}display:flex;flex-direction:column;{bl}background:#1e1f24;min-height:0">{hdr}{m_transcript(short)}{card}{composer or m_composer(focus=composer_focus)}</div>'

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
        ("j k  ↓ ↑", "Move the highlight. The typed answer is the last row. The card opens on the recommended option when Minga marked one, so ↩ or 1 takes it; nothing is chosen for you."),
        ("↩", "Choose the highlighted option; in a multi-select question, confirm the ticks and move on; on Submit, send."),
        ("space", "Tick or untick the highlighted option (multi-select)."),
        ("i", "Type an answer: focus the field. Its number does the same."),
        ("Tab  ⇧Tab", "Next / previous question, then Submit (several questions only)."),
        ("⌘↩", "Send every answer from anywhere in the card (macOS; ↩ on Submit in the terminal)."),
        ("n", "Don’t answer. Minga is told you declined and carries on."),
        ("esc", "Later: focus goes to the composer; the question stays in Needs you and Agents.")]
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
W4 = 330
# a. multi-select, one question
mhints = [("1–4", "tick"), ("space", "tick"), ("i", "type"), ("esc", "later")]
card_multi = m_card(1, hl=0, checked=(0, 1), hints=mhints, submit=button("Send recommended ↩", primary=True))
fa = m_pane(card_multi, width=W4, border=False)
card_multi2 = m_card(1, hl=2, checked=(0, 1, 2), hints=mhints, submit=button("Send 3 ↩", primary=True))
fa2 = m_pane(card_multi2, width=W4, border=False)
# b. four questions, one answered, on question 3 (question 2 skipped with Tab)
card_steps = m_card(2, steps=["done", "todo", "cur", "todo"], hl=0, hints=[("1–2", "choose"), ("Tab ⇧Tab", "question"), ("i", "type"), ("esc", "later")], submit=button("Submit · 1 of 4 answered"))
queued = f'<div style="flex:none;margin:0 14px 12px;border:1px solid #3a3b43;border-radius:8px;padding:6px 10px;font-size:12px;line-height:17px"><div style="color:#a5a39e">Queued until you answer Minga’s question</div><div style="color:#ecebe8;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">Then run the session tests.</div></div>'
fb = m_pane(card_steps, width=W4, border=False, composer=queued)
# c. typed answer focused, last question, three answered
card_typed = m_card(3, steps=["done", "done", "done", "cur"], field="Add it now, and also cover a 429 without a body", field_focus=True, hints=[("↩", "keep"), ("esc", "options"), ("⌘↩", "submit")], submit=button("Submit · 3 of 4 answered"))
fc = m_pane(card_typed, width=W4, border=False)
def frame(lab, sub, inner, w=440, h=PH):
    return f'<div style="flex:none;width:{w}px"><div class="lab"><b>{lab}</b>  {sub}</div><div style="width:{w}px;height:{h}px;border-radius:10px;overflow:hidden;border:1px solid #2e3038;display:flex;flex-direction:column;background:#1e1f24;color:#ecebe8;font-size:13px">{inner}</div></div>'
row1 = f'''<div style="display:flex;gap:24px">{frame("Multi-select, opening", "recommended start ticked", fa, w=W4)}{frame("Multi-select, after a change", "Send switches to the count", fa2, w=W4)}{frame("Four questions", "one answered; a sent message waits", fb, w=W4)}{frame("Typing an answer", "↩ keeps it, esc goes back", fc, w=W4)}</div>'''
write("Batch9_minga_question_states.dc.html", page("Batch 9: question card states (macOS)", row1 + f'''<div class="nt" style="display:flex;gap:28px"><div style="width:560px"><h4>Multi-select</h4><p>A checkbox sits between the number and the label. The number or space ticks; ↩ (or Send) sends with one question and moves to the next question with several. Recommended options are listed first and start ticked, and Send reads “Send recommended” whenever the ticks equal the recommended set, even after changing them back; otherwise it names the count (“Send 3”). Nothing is sent until you press it. A typed answer is sent with the ticks.</p></div>
<div style="width:400px"><h4>Several questions</h4><p>One card. The step strip names each question: ✓ answered, ○ not yet, the current one highlighted; click a step to go there. Submit always sends; an unanswered question is sent as not answered. A message sent meanwhile is queued until you answer or decline.</p></div>
<div style="flex:1"><h4>The typed answer</h4><p>Always the last row, numbered after the options. In a single-choice question a typed answer replaces the chosen option. The field grows with its text and never scrolls sideways.</p></div></div>''', h=900))

# ================================================================ board 3: macOS narrow pane
card_narrow = m_card(0, hl=0, hints=CARD_HINTS_ONE)
narrow = f'<div style="width:340px;flex:none;display:flex;flex-direction:column;border-left:1px solid rgba(255,255,255,0.08);min-height:0">{m_pane(card_narrow, border=False)}</div>'
leftn = f'<div style="flex:1;overflow:hidden;padding-top:6px;font-family:{MONO};font-size:13px;color:#c9c7c2">{code(13, minga="unreviewed")}</div>'
macn = macwin(f'<div style="flex:1;min-height:0;display:flex">{leftn}{narrow}</div>' + needs_modeline(), title="", path="", w=1100, h=860)
write("Batch9_minga_question_narrow.dc.html", page("Batch 9: question card in a narrow pane (macOS)", f'<div style="display:flex;gap:24px;align-items:flex-start"><div>{label("A 340 pt conversation pane", "the question and descriptions wrap; nothing truncates; the footer hints wrap to a second line")}{macn}</div><div class="nt" style="flex:1;padding-top:24px"><h4>Narrow widths</h4><p>The card is as wide as the pane minus its insets. The question and every description wrap; they are never cut to one line, which is the failure of today’s picker.</p><p>The footer hints keep their order and wrap onto a second line rather than drop, because a transient surface shows every action with its key.</p><p>When the card is taller than the space between the header and the composer, the transcript yields first, then the card scrolls inside itself. The composer stays visible.</p><p>The editor keeps its width rule: the pane shrinks before code does, so the card wraps rather than the code.</p></div></div>', h=920))

# ================================================================ TUI helpers
def wrap(t, w): return textwrap.wrap(t, w)
TSEL = "#24303d"; FIELD = "#2a2b32"; T_FIELD_MAX = 6
T_REC = "recommended"; T_REC_STYLE = "text"
def t_rec(g, r, x, on, style=None):
    """The recommended tag after a bold label: dim text (A) or a faint surface chip (B), never reverse video."""
    if (style or T_REC_STYLE) == "pill": g.put(r, x - 1, f" {T_REC} ", G.SUB, "#33343c")
    else: g.put(r, x, T_REC, G.DIM, TSEL if on else None)

def t_card(W, qi, steps=None, hl=0, checked=(), field=None, field_focus=False, bottom=None, submit=None, decline=True, bottom_right=None):
    """Return a Grid for the card, sized to fit its content at width W."""
    q = Q[qi] if isinstance(qi, int) else qi; inner = W - 4; keyc = 4
    multi = q["multi"]; boxw = 4 if multi else 0
    lines = []  # list of (kind, payload)
    if steps:
        lines.append(("steps", None))
        lines.append(("blank", None))
    for l_ in wrap(q["text"], inner): lines.append(("q", l_))
    lines.append(("blank", None))
    for i, (lab, desc, *rec) in enumerate(q["opts"]):
        lw = wrap(lab, inner - keyc - boxw - (len(T_REC) + 3 if rec else 0))
        for k_, l_ in enumerate(lw): lines.append(("opt", (i, l_, k_ == 0, bool(rec) and k_ == len(lw) - 1)))
        for d_ in wrap(desc, inner - keyc - boxw): lines.append(("desc", (i, d_)))
    ftxt = field or ""
    fl = wrap(ftxt, inner - keyc - boxw - 2) if ftxt else [""]
    fscroll = len(fl) > T_FIELD_MAX  # past six rows the field scrolls; the caret's row stays in view
    if fscroll: fl = fl[-T_FIELD_MAX:]
    for j, f_ in enumerate(fl): lines.append(("field", (j, f_, j == len(fl) - 1)))
    if submit or decline:
        lines.append(("blank", None)); lines.append(("foot", None))
    h = len(lines) + 2
    g = G.Grid(W, h, bg=G.BG)
    right = [(f"{steps.index('cur') + 1} of {len(steps)}", G.SUB)] if steps else None
    g.box(0, 0, h, W, AMB, G.BG, title=[("◉ ", AMB), ("Minga asks", AMB, "b"), (f" · {q['head']}", G.DIM)], right=right, bottom=bottom, bottom_right=bottom_right)
    for r, (kind, p) in enumerate(lines, start=1):
        if kind == "steps":
            x = 2
            for i, s in enumerate(steps):
                lab = Q[i]["head"]
                if s == "done": x = g.segs(r, x, [("✓ ", G.GREEN), (lab, G.SUB)])
                elif s == "cur": x = g.segs(r, x, [(f" {lab} ", G.TXT, SEL)])
                else: x = g.segs(r, x, [("○ ", G.DIM), (lab, G.DIM)])
                x += 2
        elif kind == "q":
            g.put(r, 2, p, G.TXT)
        elif kind == "opt":
            i, lab, first, rec_ = p
            on = (hl == i and not field_focus)
            if on: g.bgrow(r, 1, W - 2, TSEL); g.put(r, 1, "▌", ACC, TSEL)
            if first: g.put(r, 2, f"{i + 1}", ACC if on else KEY, TSEL if on else None, "b")
            if multi and first: g.put(r, 2 + keyc, "[x]" if i in checked else "[ ]", ACC if i in checked else G.SUB, TSEL if on else None)
            e = g.put(r, 2 + keyc + boxw, lab, G.TXT, TSEL if on else None, "b")
            if rec_: t_rec(g, r, e + 2, on)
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
            if fscroll: g.put(r, fx + inner - keyc - boxw - 1, "┃" if j >= T_FIELD_MAX - 3 else " ", G.DIM, FIELD)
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
card = t_card(CW - 2, 1, steps=["done", "cur", "todo", "todo"], hl=0, checked=(0, 1), bottom=bot, submit=(" Submit · 1 of 4 answered ", False))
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

# ================================================================ board 6 and 7: long text (stress)
LONG_ANSWER = ("Clock time, but say “tomorrow 09:00” when the reset falls after midnight, because a bare 09:00 reads like this morning. "
               "If the provider sends no reset timestamp, fall back to the countdown rather than showing nothing. "
               "Round the countdown to whole minutes and stop updating it under a minute, so the modeline does not flicker. "
               "Put the exact timestamp with seconds in the tooltip for anyone who needs it.")
QL = dict(head="Where", multi=True,
          text="Where else should the limit show, besides the modeline? Choose any.",
          opts=[("Keep the modeline segment short and move the full reset details into its tooltip", "The segment says “Plan limit”; hovering it or SPC h m shows the plan, the reset time and the window."),
                ("Agents drawer row", "“Waiting · plan limit, resets 14:30” on the waiting agent’s row."),
                ("Desktop notification", "Only while Minga is in the background and an agent was waiting on the limit.")])
QO = dict(head="Reset time", multi=False,
          text="The provider’s 429 response for a plan limit carries three facts that can disagree: a reset timestamp, a retry-after window in seconds, and the plan’s name. Today the modeline only says rate limited, which hides all three. Before I change the segment, the retry code and the agents drawer row, I need to know which fact you trust when they disagree, and whether the plan’s name belongs in the modeline at all or only in the tooltip and the drawer.",
          opts=[("Trust the reset timestamp", "Show the clock time from the provider’s reset field in your time zone. If retry-after disagrees by more than five minutes, log it and keep the timestamp."),
                ("Trust retry-after", "Count down from the retry-after window, which is what the retry code already waits on, so the modeline and the actual retry can never drift apart."),
                ("Show whichever is later", "Compare both and show the later reset, so Minga never promises a time that turns out too early; the tooltip names which source won and why."),
                ("Ask me each time", "When the two facts disagree by more than five minutes, Minga stops and asks you, as it does now, and remembers nothing between sessions.")])

def m_card_scrolled(q, steps, hl, offset, hints, submit, thumb=(18, 38)):
    """A card taller than its space: header and step strip pinned on top, keys and Submit pinned below, the question and options scroll between."""
    rows = [m_option(i + 1, lab, desc, sel=(hl == i), rec=bool(rec)) for i, (lab, desc, *rec) in enumerate(q["opts"])]
    rows.append(m_field(len(q["opts"]) + 1))
    cur = steps.index("cur") + 1
    head = f'''<div style="display:flex;align-items:center;gap:6px;height:20px">{B.st("Needs you",13)}<span style="font-size:12px;font-weight:600;color:{AMB}">Minga asks</span><span style="color:#8f8d88;font-size:12px">· {q["head"]}</span><span style="flex:1"></span><span style="color:#a5a39e;font-size:12px;white-space:nowrap">{cur} of {len(steps)}</span></div>'''
    strip = '<div style="display:flex;flex-wrap:wrap;gap:4px;margin:6px 0 0 -8px">' + "".join(chip(Q[i]["head"], s) for i, s in enumerate(steps)) + "</div>"
    hint_html = "".join(mhint(k_, l_) for k_, l_ in hints)
    fade = lambda side: f'<div style="position:absolute;left:0;right:0;{side}:0;height:28px;background:linear-gradient(to {"bottom" if side == "top" else "top"},#23242a,transparent);pointer-events:none"></div>'
    bar = f'<div style="position:absolute;right:0;top:{thumb[0]}%;height:{thumb[1]}%;width:4px;border-radius:2px;background:#7a7c85"></div>'
    return f'''<div style="flex:1;min-height:0;display:flex;flex-direction:column;margin:10px 14px 10px;border:1px solid {AMB};border-radius:8px;background:#23242a;padding:12px 12px 10px">
<div style="flex:none;padding-bottom:8px;border-bottom:1px solid #33343c">{head}{strip}</div>
<div style="flex:1;min-height:0;overflow:hidden;position:relative"><div style="margin-top:-{offset}px;padding-top:10px">
<div style="margin:0 0 10px;font-size:14px;line-height:20px;color:#ecebe8">{q["text"]}</div>
<div style="display:flex;flex-direction:column;gap:2px;margin:0 -6px">{"".join(rows)}</div></div>{fade("top")}{fade("bottom")}{bar}</div>
<div style="flex:none;padding-top:8px;border-top:1px solid #33343c;display:flex;align-items:center;flex-wrap:wrap;gap:6px 14px;font-size:11.5px">{hint_html}<span style="flex:1"></span>{submit}</div></div>'''

def m_pane_scrolled(card, width):
    hdr = f'<div style="height:30px;flex:none;display:flex;align-items:center;gap:8px;padding:0 16px;border-bottom:1px solid rgba(255,255,255,0.06);font-size:12px;white-space:nowrap;overflow:hidden">{B.st("Needs you",12)}<span style="font-weight:600;overflow:hidden;text-overflow:ellipsis">Show the plan limit instead of “rate limited”</span><span style="color:#8f8d88">4 min</span></div>'
    return f'<div style="width:{width}px;flex:1;display:flex;flex-direction:column;background:#1e1f24;min-height:0">{hdr}{card}{m_composer()}</div>'

LH = 640
long_hints = [("1–3", "tick"), ("space", "tick"), ("i", "type"), ("↩", "keep"), ("esc", "options")]
la = m_pane(m_card(QL, hl=0, checked=(0,), field=LONG_ANSWER, field_focus=True, hints=long_hints, submit=button("Send 1 ↩", primary=True)), width=620, border=False)
lb = m_pane(m_card(QL, hl=0, checked=(0,), field=LONG_ANSWER, field_focus=True, hints=long_hints, submit=button("Send 1 ↩", primary=True), field_scroll=108), width=340, border=False)
scroll_hints = [("1–4", "choose"), ("j k", "move"), ("Tab", "question"), ("i", "type"), ("esc", "later")]
sub = button("Submit · 0 of 4 answered")
oa = m_pane_scrolled(m_card_scrolled(QO, ["cur", "todo", "todo", "todo"], 2, 90, scroll_hints, sub, thumb=(22, 62)), 620)
ob = m_pane_scrolled(m_card_scrolled(QO, ["cur", "todo", "todo", "todo"], 2, 330, scroll_hints, sub, thumb=(42, 34)), 340)
r1 = f'<div style="display:flex;gap:24px">{frame("Normal pane", "a four-sentence answer grows the field; a 14-word label wraps", la, w=620, h=LH)}{frame("340 pt pane", "past six lines the field scrolls", lb, w=340, h=LH)}'
r1 += '''<div class="nt" style="flex:1;padding-top:24px"><h4>Long typed answers</h4><p>The field grows a line at a time with the answer, up to six lines. Past six it stops growing and scrolls inside itself, with a thin scroll bar, keeping the caret’s line in view. Six lines is enough to read a paragraph back without one answer pushing the options out of the card.</p><h4 style="margin-top:12px">Long labels</h4><p>A label wraps with a hanging indent: every line starts at the label’s left edge, never under the number. The number and the checkbox sit on the first line’s baseline, so the column of numbers stays a clean scan line. The description follows under the last label line, at the same indent.</p></div></div>'''
r2 = f'<div style="display:flex;gap:24px">{frame("Card taller than the pane", "the transcript has yielded every row; option 3 is kept in view", oa, w=620, h=520)}{frame("340 pt pane", "scrolled further for option 3", ob, w=340, h=520)}'
r2 += '''<div class="nt" style="flex:1;padding-top:24px"><h4>When the card does not fit</h4><p>The transcript yields first, down to no rows; then the card fills the space between the pane header and the composer and scrolls inside its border. The composer always stays.</p><p><b style="color:#e6e4df">Pinned on top:</b> “Minga asks”, the question’s header, the position and the step strip. They say what is being asked and which question you are on, and the strip is how you move.</p><p><b style="color:#e6e4df">Pinned below:</b> the key hints and Submit. A transient surface shows every action with its key, and Submit must stay reachable without scrolling.</p><p><b style="color:#e6e4df">Scrolling:</b> the question and the options. Moving with j k or a number keeps the highlighted option fully in view, scrolling the question off the top if it must. The scroll cue is a fade at each edge with more content and a thin scroll bar at the right, shown for as long as the card overflows. The wheel or trackpad over the card scrolls it.</p></div></div>'''
write("Batch9_minga_question_long.dc.html", page("Batch 9: question card with long text (macOS)", r1 + r2, h=1250))

# TUI 80x24: long answer, wrapped label, overflow
def t_frame(card):
    g = G.Grid(TW2, TH2)
    g.blit(t_conv(TW2, TH2 - 2, card, TRANS, title_w=46), 0, 0)
    t_modeline(g, TH2 - 2, TW2)
    return g

fbot = [("↩", G.TXT), (" send  ", G.DIM), ("esc", G.TXT), (" options  ", G.DIM), ("⌃U", G.TXT), (" clear", G.DIM)]
ga = t_frame(t_card(TW2 - 2, 2, field=LONG_ANSWER, field_focus=True, bottom=fbot, decline=False))
lbot = [("1-3 space", G.TXT), (" tick  ", G.DIM), ("↩", G.TXT), (" send  ", G.DIM), ("i", G.TXT), (" type  ", G.DIM), ("n", G.TXT), (" don’t answer  ", G.DIM), ("esc", G.TXT), (" later", G.DIM)]
gb = t_frame(t_card(TW2 - 2, QL, hl=0, checked=(0,), bottom=lbot, decline=False))

def t_card_scrolled(W, q, steps, hl, offset, maxh, bottom):
    full = t_card(W, q, steps=steps, hl=hl, bottom=bottom, submit=(" Submit · 0 of 4 answered ", False), decline=False)
    top, bot = 3, 2  # pinned: top border and step strip (with its gap); Submit row and bottom border
    region = full.h - top - bot - 1  # the blank row above Submit scrolls with the content
    avail = maxh - top - bot
    below = region - offset - avail
    full = t_card(W, q, steps=steps, hl=hl, bottom=bottom, submit=(" Submit · 0 of 4 answered ", False), decline=False, bottom_right=[(f"↓ {below} more", G.DIM)] if below > 0 else None)
    g = G.Grid(W, maxh, bg=G.BG)
    for y in range(top): g.c[y] = [list(c) for c in full.c[y]]
    for y in range(avail): g.c[top + y] = [list(c) for c in full.c[top + offset + y]]
    for y in range(bot): g.c[maxh - bot + y] = [list(c) for c in full.c[full.h - bot + y]]
    g.put(top - 1, 0, "├", AMB); g.put(top - 1, W - 1, "┤", AMB)
    for x in range(1, W - 1): g.put(top - 1, x, "─", "#3a3b43")
    t0 = top + round(offset / region * avail); tl = max(1, round(avail / region * avail))
    for y in range(t0, min(t0 + tl, top + avail)): g.put(y, W - 1, "┃", AMB)
    if offset: g.put(top, W - 3, "↑", G.DIM)
    return g

obot = [("1-4", G.TXT), (" choose  ", G.DIM), ("j/k", G.TXT), (" move  ", G.DIM), ("Tab", G.TXT), (" question  ", G.DIM), ("esc", G.TXT), (" later", G.DIM)]
gc = t_frame(t_card_scrolled(TW2 - 2, QO, ["cur", "todo", "todo", "todo"], 2, 8, TH2 - 2 - 4 - 1, obot))
ta = G.term(ga.html(), "TUI · 80×24, long answer", "the field stops at six rows and scrolls; the caret row stays in view")
tb = G.term(gb.html(), "TUI · 80×24, long label", "the label wraps under itself; number and [x] stay on the first row")
tc = G.term(gc.html(), "TUI · 80×24, card taller than the space", "transcript gone; strip and keys pinned; option 3 kept in view")
note = '''<div class="nt" style="flex:1;padding-top:22px"><h4>Long text in the terminal</h4>
<p><b style="color:#e6e4df">Typed answer:</b> the field grows a row per wrapped line up to six rows, then scrolls inside itself; a dim <code>┃</code> at its right edge shows where you are, and the caret’s row stays in view.</p>
<p><b style="color:#e6e4df">Wrapped label:</b> continuation rows start at the label’s column. The number and <code>[x]</code> appear only on the first row, so the key column reads as one number per option.</p>
<p><b style="color:#e6e4df">Card taller than the space:</b> the transcript yields every row, then the card fills the space above the composer. The top border, the step strip and a quiet rule are pinned on top; the Submit row and the bottom border with the keys are pinned below. Between them the question and options scroll. The cue is a thumb (<code>┃</code>) in the card’s right border, an <code>↑</code> when content is above, and “↓ N more” in the bottom border when content is below. The highlighted option is always fully in view.</p></div>'''
write("Batch9_minga_question_long_tui.dc.html", page("Batch 9: question card with long text (TUI 80x24)", f'<div style="display:flex;gap:24px">{ta}{tb}</div><div style="display:flex;gap:24px;align-items:flex-start">{tc}{note}</div>', h=880))

# ================================================================ boards 8 and 9: the Recommended tag, text (A) against pill (B)
QR = dict(head="Reset time", multi=False,
          text="When the plan limit is reached, how should the modeline say when it resets?",
          opts=[("Show the clock time from the provider’s reset field", "“Resets 14:30” in your time zone. It stays right if you leave Minga open, and it is the time the provider enforces.", True),
                ("Countdown", "“Resets in 40 min”. Updates every minute, so the modeline changes while you work.")])

def rec_rows(style, hl):
    rows = [m_option(i + 1, lab, desc, sel=(hl == i), rec=bool(rec), rec_style=style) for i, (lab, desc, *rec) in enumerate(QR["opts"])]
    return f'<div style="display:flex;flex-direction:column;gap:2px;margin:0 -6px">{"".join(rows)}</div>'

def rec_cell(style, w):
    inner = f'''<div style="margin:0;border:1px solid {AMB};border-radius:8px;background:#23242a;padding:12px">
<div style="display:flex;align-items:center;gap:6px;height:20px">{B.st("Needs you",13)}<span style="font-size:12px;font-weight:600;color:{AMB}">Minga asks</span><span style="color:#8f8d88;font-size:12px">· Reset time</span></div>
<div style="margin:10px 0;font-size:14px;line-height:20px;color:#ecebe8">{QR["text"]}</div>
<div style="font-size:11px;color:#7a7c85;margin:0 0 4px">When the card opens (highlighted)</div>{rec_rows(style, 0)}
<div style="font-size:11px;color:#7a7c85;margin:12px 0 4px">After j (at rest)</div>{rec_rows(style, 1)}</div>'''
    return f'<div style="width:{w}px;flex:none;background:#1e1f24;border-radius:10px;padding:12px;box-sizing:border-box">{inner}</div>'

def rec_row(lab, style):
    return f'<div style="display:flex;gap:24px;align-items:flex-start"><div style="width:120px;flex:none" class="nt"><h4>{lab}</h4></div>{rec_cell(style, 640)}{rec_cell(style, 340)}</div>'

cmp_note = '''<div class="nt" style="margin-bottom:4px"><h4 style="color:#7fbf7a">Decision: B, the pill, on macOS; A, dim text, in the TUI</h4><p>The owner chose the pill for macOS. The TUI keeps dim text, because a tinted chip can vanish in 16 colours. This board stays as the record of the choice.</p></div><div class="nt" style="display:flex;gap:28px"><div style="width:560px"><h4>What both share</h4><p>Minga marks at most one option of a single-choice question as recommended; it is listed first and highlighted when the card opens, so ↩ or 1 takes it, and nothing is chosen or sent for you. The tag says only “Recommended”; the description carries Minga’s reason. The tag is glued to the label’s last word, so when the label wraps they move to the next line together and the tag is never alone on a line.</p></div>
<div style="flex:1"><h4>Reading the two</h4><p>A is plain secondary text, regular weight: nothing new to draw, and it reads as a quiet aside to the bold label. B is a small rounded chip on a faint surface fill with a hairline from the quiet border role; it sits on the label’s baseline without raising the row, with regular-weight text inside.</p></div></div>'''
write("Batch9_minga_question_recommended.dc.html", page("Batch 9: the Recommended tag, text against pill (macOS)",
      '<div class="lab"><b>Recommended tag</b>  normal pane width (left) and 340 pt (right); the label wraps at 340 pt</div>' + rec_row("A · text", "text") + rec_row("B · pill", "pill") + cmp_note, h=1300))

def tui_rec(style):
    global T_REC_STYLE
    old, T_REC_STYLE = T_REC_STYLE, style
    g = G.Grid(TW1, TH1)
    tc_ = G.Grid(LW, TH1 - 2); tcode(tc_, 15, minga="unreviewed", dim=False, width=LW - 1); g.blit(tc_, 0, 0)
    bot_ = [("1-2", G.TXT), (" choose  ", G.DIM), ("j/k", G.TXT), (" move  ", G.DIM), ("i", G.TXT), (" type  ", G.DIM), ("n", G.TXT), (" don’t answer  ", G.DIM), ("esc", G.TXT), (" later", G.DIM)]
    card_ = t_card(CW - 2, QR, hl=0, bottom=bot_, decline=False)
    g.blit(t_conv(CW, TH1 - 2, card_, TRANS, title_w=40), 0, LW)
    t_modeline(g, TH1 - 2, TW1)
    T_REC_STYLE = old
    return g
tra = G.term(tui_rec("text").html("tg small"), "A · dim text", "after the bold label, in the dim role")
trb = G.term(tui_rec("pill").html("tg small"), "B · faint chip", "a surface-tint background behind the word, not reverse video")
tnote = '''<div class="nt" style="flex:1;padding-top:22px"><h4>The terminal</h4><p>The label wraps a column early so the tag never lands alone on a row. A uses the dim text role. B puts the word on a one-step surface tint with a cell of padding; on the highlighted row the chip still reads, because its tint differs from the selection bar.</p><p>In 16 colours the chip’s tint can collapse into the background, so B falls back to A there.</p></div>'''
write("Batch9_minga_question_recommended_tui.dc.html", page("Batch 9: the Recommended tag, text against chip (TUI 120x40)", f'<div style="display:flex;gap:24px;align-items:flex-start"><div style="display:flex;flex-direction:column;gap:14px">{tra}{trb}</div>{tnote}</div>', h=1180))
