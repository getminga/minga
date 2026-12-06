"""Read-only Mach-O/debug-link/signature evidence; never executes or signs the app."""
import pathlib
import re
import subprocess


def read_command(argv):
    p = subprocess.run(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=5)
    return p.returncode, p.stdout, p.stderr


def contains_marker(path):
    marker = b'MINGA_DRIVER_SOCKET'
    tail = b''
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024*1024), b''):
            buf = tail + chunk
            if marker in buf: return True
            tail = buf[-len(marker):]
    return False


def debug_link(app):
    status, links, err = read_command(['/usr/bin/otool','-L',str(app)])
    if status: raise RuntimeError(f'otool -L failed: {err[:200]}')
    linked = list(dict.fromkeys(line.strip().split(' (compatibility version',1)[0] for line in links.splitlines()[1:] if ' (compatibility version' in line))
    status, load_commands, err = read_command(['/usr/bin/otool','-l',str(app)])
    if status: raise RuntimeError(f'otool -l failed: {err[:200]}')
    rpaths = list(dict.fromkeys(re.findall(r'cmd LC_RPATH\s+cmdsize \d+\s+path (.*?) \(offset \d+\)', load_commands)))
    if contains_marker(app):
        return {'marker_image':str(app), 'debug_dylib_link':None, 'rpaths':rpaths}
    # Xcode's Debug executor can be a trampoline; the actual linked sibling
    # Minga.debug.dylib contains the Swift driver code. Do not accept a loose
    # unrelated dylib just because it contains the marker.
    sibling = app.parent/'Minga.debug.dylib'
    candidates = [p for p in linked if pathlib.PurePosixPath(p).name == sibling.name]
    if len(candidates) != 1 or not sibling.is_file() or not contains_marker(sibling):
        raise RuntimeError('no actual linked Debug driver marker image')
    link = candidates[0]
    def expand(p):
        for prefix in ('@executable_path','@loader_path'):
            if p == prefix or p.startswith(prefix+'/'):
                return app.parent/p[len(prefix):].lstrip('/')
        return pathlib.Path(p) if p.startswith('/') else None
    if link.startswith('@rpath/'):
        resolved = [root/link[len('@rpath/'):] for r in rpaths if (root := expand(r)) is not None]
    else:
        resolved = [p] if (p := expand(link)) is not None else []
    existing = [p.resolve() for p in resolved if p.is_file()]
    if not existing or existing[0] != sibling.resolve():
        raise RuntimeError('linked Debug dylib does not resolve to the candidate sibling via its Mach-O load commands')
    return {'marker_image':str(sibling), 'debug_dylib_link':link, 'rpaths':rpaths}


def preflight(app):
    evidence = debug_link(app)
    status, stdout, stderr = read_command(['/usr/bin/codesign','--verify','--deep','--strict','--verbose=2',str(app.parent.parent.parent)])
    evidence['codesign'] = {'status':status, 'stdout':stdout[:400], 'stderr':stderr[:800]}
    status, stdout, stderr = read_command(['/usr/bin/file',str(app),evidence['marker_image']])
    evidence['mach_o_file'] = {'status':status,'stdout':stdout[:800],'stderr':stderr[:200]}
    return evidence
