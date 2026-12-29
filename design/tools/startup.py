"""Native recovery before the first editor frame. Always Frappé, even in Light Mode."""
import os
from pathlib import Path

out = Path(os.environ.get("OUT_DIR", Path(__file__).parent / "out"))
out.mkdir(parents=True, exist_ok=True)


def failure(reason, log, *, written=True, safe=False, narrow=False, retry=True):
    return f'''<section class="{'narrow' if narrow else 'wide'}">
<header><strong>minga</strong><b>⊗ Failed</b></header>
<p>{reason}</p>
<nav>Startup log<i></i>{'<button>Open Full Log</button>' if written else ''}<button>Report Bug</button></nav>
<pre>{log}</pre>
<footer>{'<button class="primary">Retry Startup<span>↩</span></button>' if retry else ''}<i></i>
{'' if safe or not retry else '<button>Restart in Safe Mode</button>'}<button>Quit Minga<span>⌘Q</span></button></footer>
</section>'''


reason = 'The editor core exited before the first frame (status 1).'
log = '''Loading configuration
** (RuntimeError) Could not open settings.exs
    (minga) lib/config.ex:42: Config.load/0
    (minga) lib/boot.ex:18: Boot.start/0'''
page = f'''<!doctype html><html><head><meta charset="utf-8"><title>Startup recovery · macOS</title>
<script src="./support.js"></script><style>
body {{ margin:24px; width:1140px; background:#292c3c; color:#c6d0f5; font:13px -apple-system,system-ui }}
main {{ display:grid; grid-template-columns:704px 412px; gap:24px }}
h1 {{ font-size:17px }} h2 {{ font-size:13px; margin:16px 0 8px }}
section {{ background:#303446; padding:24px; border-radius:12px }}
header,nav,footer {{ display:flex; align-items:center; gap:8px }}
strong {{ font-size:20px; color:#ca9ee6; margin-right:4px }} b {{ color:#f8adb0 }}
p {{ margin:8px 0 20px }} nav {{ font-weight:600 }} i {{ flex:1 }}
pre {{ background:#292c3c; border-radius:8px; font:12px/1.35 Menlo,monospace; white-space:pre-wrap; padding:12px; min-height:122px; margin:8px 0 16px }}
button {{ height:28px; border:none; border-radius:6px; color:inherit; background:#414559; padding:0 12px; font:500 12px -apple-system,system-ui }}
nav button {{ height:24px }} .primary {{ color:#303446; background:#8caaee }}
span {{ font-size:11px; opacity:.78; margin-left:8px }} .narrow footer {{ flex-direction:column; align-items:stretch }} .narrow i {{ display:none }}
.narrow nav {{ justify-content:space-between }} .draft pre {{ outline:1px solid #8caaee }}
</style></head><body><x-dc>
<h1>Startup recovery · macOS</h1>
<main><div><h2>Fast exit · this launch only</h2>{failure(reason, log)}
<h2>Local report · Return inserts a line</h2>
<section class="draft"><header><b style="color:inherit">Report Bug</b></header>
<p>Remove private details. Open GitHub puts this draft in the browser URL.</p>
<pre>Steps to reproduce:\n1. \n\nMinga 1.0 (42) · macOS 26.0\n{reason}\n\nStartup log:\n{log}</pre>
<footer><i></i><button>Cancel<span>esc</span></button><button class="primary">Open GitHub</button></footer></section></div>
<div><h2>Narrow · no core, no file</h2>{failure('The bundled editor core is missing. Reinstall Minga and launch it again.', 'No startup output.', written=False, narrow=True, retry=False)}
<h2>Already in Safe Mode</h2>{failure(reason, log, safe=True, narrow=True)}</div></main>
</x-dc><script type="text/x-dc" data-dc-script data-props='{{"$preview":{{"width":1188,"height":960}}}}'>class Component extends DCLogic {{ renderVals() {{ return {{}}; }} }}</script></body></html>'''
(out / 'Startup_Recovery.dc.html').write_text(page, encoding='utf-8')
