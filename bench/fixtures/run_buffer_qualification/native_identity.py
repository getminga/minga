"""Outside-Seatbelt observation of only the PID returned by the BEAM's owned port."""
import ctypes
import errno
import json
import os
import pathlib
import subprocess
import time

# Darwin <sys/proc_info.h> struct proc_bsdinfo, PROC_PIDTBSDINFO = 3.
# Require the returned ABI size and PID to agree; do not fall back to guessing.
class BSDInfo(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in ('flags','status','xstatus','pid','ppid','uid','gid','ruid','rgid','svuid','svgid','rfu_1')] + [
        ('comm', ctypes.c_char * 16), ('name', ctypes.c_char * 32),
        ('nfiles', ctypes.c_uint32), ('pgid', ctypes.c_uint32), ('pjobc', ctypes.c_uint32),
        ('tdev', ctypes.c_uint32), ('tpgid', ctypes.c_uint32), ('nice', ctypes.c_int32),
        ('start_tvsec', ctypes.c_uint64), ('start_tvusec', ctypes.c_uint64)]


def proc_identity(pid):
    # No process enumeration, no user process environments, no PID guessing.
    try:
        lib = ctypes.CDLL('/usr/lib/libproc.dylib', use_errno=True)
        procinfo = lib.proc_pidinfo
        procinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
        procinfo.restype = ctypes.c_int
        pathinfo = lib.proc_pidpath
        pathinfo.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        pathinfo.restype = ctypes.c_int
    except (OSError, AttributeError) as e:
        return {'state':'unavailable', 'stage':'libproc', 'detail':str(e)[:160]}

    def bsd():
        info = BSDInfo()
        ctypes.set_errno(0)
        n = procinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info))
        if n != ctypes.sizeof(info) or info.pid != pid or info.start_tvsec == 0:
            return None, {'state':'gone' if n == 0 and ctypes.get_errno() == errno.ESRCH else 'unavailable', 'stage':'proc_pidinfo', 'errno':ctypes.get_errno(), 'returned_bytes':n, 'expected_bytes':ctypes.sizeof(info)}
        return info, None

    first, error = bsd()
    if error: return error
    path = ctypes.create_string_buffer(4096)
    ctypes.set_errno(0)
    n = pathinfo(pid, path, len(path))
    if n <= 0:
        return {'state':'unavailable', 'stage':'proc_pidpath', 'errno':ctypes.get_errno()}
    second, error = bsd()
    if error: return error
    start = (first.start_tvsec, first.start_tvusec)
    if start != (second.start_tvsec, second.start_tvusec) or first.uid != second.uid:
        return {'state':'unavailable', 'stage':'identity_changed_during_observation'}
    return {'state':'present', 'pid':pid, 'uid':first.uid, 'start_sec':start[0], 'start_usec':start[1], 'executable':str(pathlib.Path(os.fsdecode(path.value)).resolve())}


def ps_visibility(pid):
    try:
        p = subprocess.run(['/bin/ps','-o','lstart=','-p',str(pid)], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=1)
        return {'status':p.returncode, 'stdout':p.stdout.strip()[:160], 'stderr':p.stderr.strip()[:160]}
    except (OSError, subprocess.TimeoutExpired) as e:
        return {'error':type(e).__name__, 'detail':str(e)[:160]}


def atomic_receipt(path, value):
    temp = path.with_suffix('.pending')
    with temp.open('x') as f:
        json.dump(value, f, indent=2); f.write('\n')
    os.replace(temp, path)


def observe_port(process, case, app, launch_us, deadline):
    """Wait for the owned port scalar receipt, then observe its exact PID outside the sandbox."""
    port = None
    while time.monotonic() < deadline:
        try:
            port = json.loads((case/'native-port.json').read_text())
            break
        except (FileNotFoundError, json.JSONDecodeError):
            if process.poll() is not None:
                break
            time.sleep(0.025)
    output = {'state':'unverified', 'launch_us':launch_us, 'expected_executable':str(app.resolve()), 'scope':'only BEAM-owned port PID, outside Seatbelt'}
    if not port:
        output.update(reason='no owned port PID receipt', launcher_status=process.poll())
    elif port.get('executable') != str(app) or port.get('port_mode') != 'spawn' or type(port.get('pid')) is not int or port['pid'] <= 1:
        output.update(reason='invalid owned port receipt')
    else:
        pid = port['pid']
        until = min(deadline, time.monotonic()+2.0)
        first = last = proc_identity(pid)
        while time.monotonic() < until:
            if last.get('state') == 'present' and last['executable'] == str(app.resolve()) and last['uid'] == os.getuid() and last['start_sec']*1_000_000+last['start_usec'] >= launch_us:
                output.update(state='verified', identity=last)
                break
            if last.get('state') == 'gone' or process.poll() is not None:
                break
            time.sleep(0.05)  # Bounded observation of exec transition for this exact owned PID only.
            last = proc_identity(pid)
        output.update(pid=pid, first=first, last=last, outside_ps=ps_visibility(pid))
        if output['state'] != 'verified': output['reason'] = 'could not establish exact executable, UID and birth of the owned PID'
    atomic_receipt(case/'native-external-identity.json', output)
    return output


def same_process(identity):
    current = proc_identity(identity['pid'])
    if current['state'] == 'gone': return 'gone'
    if current['state'] != 'present': return 'unknown'
    if (current['start_sec'],current['start_usec']) != (identity['start_sec'],identity['start_usec']): return 'gone'  # PID reused; never signal it.
    if current['uid'] != identity['uid'] or current['executable'] != identity['executable']: return 'unknown'
    return 'same'
