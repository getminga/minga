#!/usr/bin/env python3
"""Run the paired #4387 fixture against an existing, separately built product checkout."""
import argparse
import errno
import hashlib
import json
import os
import pathlib
import plistlib
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

from native_identity import observe_port, same_process, ps_visibility
from native_binary import preflight as binary_preflight

HERE = pathlib.Path(__file__).resolve().parent
SANDBOX = '/usr/bin/sandbox-exec'
PROFILE = '(version 1)\n(allow default)\n(deny network-outbound (remote ip "*:*"))\n(deny network-inbound (local ip "*:*"))\n'
MANIFEST_CHECK = 'x = :erlang.binary_to_term(File.read!(hd(System.argv())))\nsources = elem(x, 2)\nbad = for {p, entry} <- sources, :crypto.hash(:blake2b, File.read!(p)) != elem(entry, 3), do: p\nIO.puts(JSON.encode!(%{manifest_sources: map_size(sources), mismatches: bad}))\nif bad != [], do: System.halt(1)\n'


def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def write_json(path, value):
    with path.open('x') as f:
        json.dump(value, f, indent=2)
        f.write('\n')


def private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=False)
    return path.resolve()


def capture(argv, cwd, env=None, timeout=10):
    p = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout)
    if p.returncode:
        raise RuntimeError(f'{argv[0]} exited {p.returncode}: {p.stderr[:800]}')
    return p.stdout.strip()


def base_env(profile, toolchain):
    paths = toolchain.split(os.pathsep)
    if not paths or any(not pathlib.Path(p).is_absolute() for p in paths):
        raise RuntimeError('toolchain path must contain absolute pinned executable directories, not shims')
    env = {'PATH': os.pathsep.join(paths + ['/usr/bin', '/bin', '/usr/sbin', '/sbin']), 'MIX_ENV': 'test', 'HEX_OFFLINE': '1', 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', 'PYTHONNOUSERSITE': '1', 'LANG': 'en_US.UTF-8'}
    # Mix 1.20 uses a TCP localhost OS concurrency lock. This is a fresh,
    # non-compiling private run, so disable only that lock, not IP denial.
    env['MIX_OS_CONCURRENCY_LOCK'] = '0'
    for key, name in {'HOME':'home','XDG_CONFIG_HOME':'config','XDG_DATA_HOME':'data','XDG_STATE_HOME':'state','XDG_CACHE_HOME':'cache','TMPDIR':'tmp'}.items():
        env[key] = str(private_dir(profile/name))
    for key in ('CONFIG', 'DATA', 'STATE', 'CACHE'):
        env[f'BENCH_XDG_{key}_HOME'] = env[f'XDG_{key}_HOME']
    env.update(MIX_HOME=str(private_dir(profile/'home'/'.mix')), HEX_HOME=str(private_dir(profile/'home'/'.hex')), CFFIXED_USER_HOME=env['HOME'], MINGA_DEV_PROFILE=str(profile), BENCH_PYTHON=sys.executable)
    # This is a fresh allowlisted environment, not an inherited user/provider environment.
    return env


def denied(call):
    try:
        call()
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            return True
        raise RuntimeError(f'IP probe did not establish denial (errno {e.errno})') from e
    raise RuntimeError('IP socket operation was allowed; aborting before any app launch')


def sandbox_child_probe(path, ports):
    # Only loopback, with a live parent socket. No DNS or external address touched.
    for family, host, tcp_port, udp_port in json.loads(ports):
        with socket.socket(family, socket.SOCK_STREAM) as s:
            s.settimeout(1)
            denied(lambda: s.connect((host, tcp_port)))
        with socket.socket(family, socket.SOCK_DGRAM) as s:
            denied(lambda: s.sendto(b'local sandbox preflight', (host, udp_port)))
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.bind(path)
        listener.listen(1)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.connect(path)
            peer, _ = listener.accept()
            with peer:
                client.sendall(b'local')
                if peer.recv(5) != b'local':
                    raise RuntimeError('private Unix socket check failed')
    os.unlink(path)
    # A known own live child distinguishes Seatbelt's ps visibility from an
    # app exit without launching AppKit or probing any unrelated process.
    child = subprocess.Popen(['/bin/sleep','3'], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        visible = ps_visibility(child.pid)
        live = child.poll() is None
    finally:
        if child.poll() is None: child.terminate()
        child.wait(timeout=2)
    print(json.dumps({'ip_loopback_tcp_udp_denied': True, 'private_unix_socket_works': True, 'owned_alive_child_ps': {'pid':child.pid, 'live_after_ps':live, 'ps':visible}}))


def verify_sandbox(profile, socket_dir, repo, env):
    if not pathlib.Path(SANDBOX).is_file():
        raise RuntimeError('process-local sandbox-exec unavailable; no external-network guarantee, do not run')
    profile.write_text(PROFILE)
    holders, ports = [], []
    try:
        for family, host in ((socket.AF_INET, '127.0.0.1'), (socket.AF_INET6, '::1')):
            tcp, udp = socket.socket(family, socket.SOCK_STREAM), socket.socket(family, socket.SOCK_DGRAM)
            holders += [tcp, udp]
            tcp.bind((host, 0)); tcp.listen(1); udp.bind((host, 0))
            ports.append((family, host, tcp.getsockname()[1], udp.getsockname()[1]))
        output = capture([SANDBOX, '-f', str(profile), sys.executable, str(HERE/'run.py'), '_sandbox-probe', str(socket_dir/'probe.sock'), json.dumps(ports)], repo, env, timeout=8)
        return json.loads(output)
    finally:
        for s in holders:
            s.close()


def cleanup(process, observed):
    # Only the parent's verified exact PID/birth/executable may be signalled
    # outside the BEAM group. A missing identity is not proof of absence.
    identity = observed.get('identity') if observed.get('state') == 'verified' else None
    state = 'unverified'
    group_gone = False
    for sig, grace in ((signal.SIGTERM, 3), (signal.SIGKILL, 2)):
        try:
            os.killpg(process.pid, sig)
        except ProcessLookupError:
            pass
        except PermissionError:
            return {'owned_processes_stopped':False, 'beam_group_gone':False, 'native_identity_state':state, 'reason':'own group signal denied'}
        if identity and same_process(identity) == 'same':
            try:
                os.kill(identity['pid'], sig)
            except ProcessLookupError:
                pass
            except PermissionError:
                return {'owned_processes_stopped':False, 'beam_group_gone':False, 'native_identity_state':'same', 'reason':'verified native signal denied'}
        deadline = time.monotonic() + grace
        while time.monotonic() < deadline:
            state = same_process(identity) if identity else 'unverified'
            if process.poll() is not None:
                try:
                    os.killpg(process.pid, 0)
                except ProcessLookupError:
                    group_gone = True
                    if state in ('gone','unverified'):
                        return {'owned_processes_stopped':state=='gone', 'beam_group_gone':True, 'native_identity_state':state}
                except PermissionError:
                    return {'owned_processes_stopped':False, 'beam_group_gone':False, 'native_identity_state':state, 'reason':'own group visibility denied'}
            time.sleep(0.05)
    return {'owned_processes_stopped':False, 'beam_group_gone':group_gone, 'native_identity_state':state}


def run(args):
    repo = args.repo.resolve()
    case = private_dir(args.out)
    mac = sys.platform == 'darwin'
    env = base_env(case, args.toolchain_path)
    if not mac:
        env.pop('MIX_OS_CONCURRENCY_LOCK')
        env['TERM'] = 'xterm-256color'
        env.pop('MINGA_DEV_PROFILE')
    hexes = list(args.hex_archives.resolve().glob('hex-*'))
    if len(hexes) != 1 or not hexes[0].is_dir():
        raise RuntimeError('supply exactly one offline Hex archive directory')
    target = private_dir(pathlib.Path(env['MIX_HOME'])/'archives')
    shutil.copytree(hexes[0], target/hexes[0].name)
    commit = capture(['git', 'rev-parse', 'HEAD'], repo, env)
    tree = capture(['git', 'rev-parse', 'HEAD^{tree}'], repo, env)
    if capture(['git', 'status', '--porcelain', '--untracked-files=no'], repo, env):
        raise RuntimeError('product checkout must have no tracked modifications')
    manifest = repo/'_build/test/lib/minga/.mix/compile.elixir'
    compiled = json.loads(capture(['elixir', '-e', MANIFEST_CHECK, str(manifest)], repo, env))
    renderer = repo/('macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga' if mac else 'priv/minga-renderer-go')
    if not renderer.is_file() or not os.access(renderer, os.X_OK):
        raise RuntimeError('existing real frontend binary required; this runner never builds')
    proof = dict(commit=commit, tree=tree, compiled=compiled, manifest_sha256=sha(manifest),
                 renderer_sha256=sha(renderer), toolchain=capture(['elixir', '--version'], repo, env),
                 fixture_sha256={p.name: sha(p) for p in HERE.iterdir() if p.suffix in ('.py', '.exs')})
    if mac:
        contents = renderer.parent.parent
        with (contents/'Info.plist').open('rb') as f:
            info = plistlib.load(f)
        if info.get('CFBundleIdentifier') != 'com.minga.editor.dev' or info.get('MingaEmbeddedCore') is True or (contents/'Resources/release/bin/minga_macos').exists():
            raise RuntimeError('Debug stdio renderer required, not embedded core')
        binary = binary_preflight(renderer)
        if binary['codesign']['status'] or binary['mach_o_file']['status']:
            raise RuntimeError('native binary preflight failed')
        write_json(case/'native-binary-preflight.json', binary)
        proof['debug_image_sha256'] = sha(pathlib.Path(binary['marker_image']))
    else:
        proof['go_build'] = capture(['go', 'version', '-m', str(renderer)], repo, env)
    write_json(case/'provenance.json', proof)
    data = ''.join(f'run row {n}\n' for n in range(args.rows)).encode()
    (case/'run.txt').write_bytes(data)
    (case/'initial.txt').write_bytes(data)
    env['MINGA_GUI_RENDERER'] = str(renderer)
    launcher = HERE/('launch_macos.exs' if mac else 'launch_linux.exs')
    mix = ['mix', 'run', '--no-start', '--no-compile', '--no-deps-check', str(launcher), '--',
           'gui' if mac else 'tui', str(case/'run.txt'), str(case/'result.json'),
           args.scenario, str(args.seconds), str(args.rows)]
    if mac:
        # Darwin has a short Unix socket path; only the socket needs this disk directory.
        socket_dir = pathlib.Path(tempfile.mkdtemp(prefix='m4387-', dir='/private/tmp')).resolve()
        socket_path = socket_dir/'driver.sock'
        env.update(MINGA_DRIVER_SOCKET=str(socket_path), MINGA_DRIVER_PROJECT_DIRECTORY=str(case), BENCH_NATIVE_SIZE='auto')
        profile = case/'offline.sb'
        write_json(case/'offline-preflight.json', verify_sandbox(profile, socket_dir, repo, env))
        argv = [SANDBOX, '-f', str(profile), *mix]
        write_json(case/'command.json', {'argv': argv, 'env': env})
        with (case/'launcher.log').open('wb') as log:
            launch_us = time.time_ns()//1000
            deadline = time.monotonic()+40
            process = subprocess.Popen(argv, cwd=repo, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
            observed = {'state': 'unverified'}
            try:
                observed = observe_port(process, case, renderer, launch_us, min(deadline, time.monotonic()+13))
                status = process.wait(timeout=max(0.01, deadline-time.monotonic()))
            finally:
                stopped = cleanup(process, observed)
                write_json(case/'cleanup.json', stopped)
                if stopped['owned_processes_stopped']:
                    shutil.rmtree(socket_dir)
            if not stopped['owned_processes_stopped']:
                raise RuntimeError('native cleanup unconfirmed')
    else:
        command = 'stty rows 50 cols 160; export MINGA_TTY=$(tty); exec ' + shlex.join(mix)
        argv = ['unshare', '-Un', '--map-current-user', 'bash', '-c',
                'cat /proc/net/route; exec timeout -k 5s 40s script -qefc "$1" "$2"',
                '--', command, str(case/'terminal.log')]
        write_json(case/'command.json', {'argv': argv, 'env': env})
        with (case/'launcher.log').open('wb') as log:
            status = subprocess.run(argv, cwd=repo, env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, timeout=50).returncode
    (case/'exit-status.txt').write_text(f'{status}\n')
    if status:
        raise RuntimeError(f'frontend run failed (exit {status}); inspect {case}')
    capture(['elixir', str(HERE/'audit-telemetry.exs'), str(case)], repo, env)
    print(capture([sys.executable, str(HERE/'audit.py'), str(case), str(args.rows), str(args.seconds), args.scenario], repo, env))
    print(case/'qualification.json')


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == '_sandbox-probe':
        sandbox_child_probe(sys.argv[2], sys.argv[3])
    else:
        parser = argparse.ArgumentParser(description=__doc__)
        parser.add_argument('--repo', type=pathlib.Path, required=True)
        parser.add_argument('--out', type=pathlib.Path, required=True, help='new case directory on disk')
        parser.add_argument('--toolchain-path', required=True, help='absolute pinned executable directories, separated by colon')
        parser.add_argument('--hex-archives', type=pathlib.Path, required=True)
        parser.add_argument('scenario', choices=['A', 'D', 'E'])
        parser.add_argument('rows', type=int, choices=[2000, 5000, 50000])
        parser.add_argument('seconds', type=int, choices=[1, 3])
        args = parser.parse_args()
        if sys.platform not in ('linux', 'darwin'):
            parser.error('requires Linux or macOS')
        if args.rows == 50000 and args.seconds != 3:
            parser.error('full qualification is three seconds')
        run(args)
