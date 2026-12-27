#!/usr/bin/env python3
"""Disposable-process packet4 tests for minga-run on native Linux and Darwin."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import os
from pathlib import Path
import select
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest

HELPER = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else None
DEMAND = b"\0\0\0\1\x05"
STOP = b"\0\0\0\1\x06"
LIMIT = 65536
FIXTURE = r'''
import os, signal, struct, sys, termios, fcntl, time
signal.alarm(12)
mode = sys.argv[1]
if mode == 'properties':
    tty = os.open('/dev/tty', os.O_RDWR)
    assert not os.isatty(0) and os.isatty(1) and os.isatty(2) and os.isatty(tty)
    assert os.read(0, 1) == b''
    assert os.tcgetpgrp(tty) == os.getsid(0) != os.getpgrp() == os.getpid()
    rows, cols, _, _ = struct.unpack('HHHH', fcntl.ioctl(1, termios.TIOCGWINSZ, b'\0'*8))
    assert (rows, cols) == (50, 120)
    for key, value in {'TERM':'xterm-256color','PAGER':'cat','GIT_PAGER':'cat','MANPAGER':'cat','GH_PAGER':'cat','BUILDKIT_PROGRESS':'plain','CARGO_TERM_PROGRESS_WHEN':'never','EXPLICIT':'provided'}.items():
        assert os.environ[key] == value
    for key in ('INHERITED_ONLY', 'OPENAI_API_KEY', 'ANTHROPIC_API_KEY', 'MINGA_GATEWAY_TOKEN'):
        assert key not in os.environ
    assert os.getcwd() == sys.argv[2]
    os.write(1, str(os.getpgrp()).encode() + b'\n')
    os.write(2, b'err\r\n')
elif mode == 'bytes':
    os.write(1, b'first\x00\xff\r\n\x1b[')
    os.write(2, b'31m')
    data = bytes(range(256)) * 1200
    while data:
        data = data[os.write(1, data):]
elif mode.startswith('read') or mode.startswith('settings'):
    os.write(1, b'before\n')
    if mode == 'readchild':
        child = os.fork()
        if child != 0:
            os.waitpid(child, 0)
            os._exit(99)
        signal.alarm(12)
    fd = os.open('/dev/tty', os.O_RDWR) if mode in ('readtty', 'readchild') else int(mode[-1])
    if mode.startswith('read'):
        os.read(fd, 1)
    else:
        termios.tcsetattr(fd, termios.TCSANOW, termios.tcgetattr(fd))
    os._exit(99)
elif mode == 'signal':
    os.kill(os.getpid(), signal.SIGTERM)
elif mode in ('group', 'flood', 'orphan', 'detached'):
    # Both fixture processes have a finite lifetime even if cleanup regresses.
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, signal.SIG_IGN)
    r, w = os.pipe()
    child = os.fork()
    if child == 0:
        signal.alarm(12)
        os.close(r)
        if mode == 'detached':
            os.setsid()
        os.write(w, b'1')
        os.close(w)
        while True:
            time.sleep(0.1)
    os.close(w)
    assert os.read(r, 1) == b'1'
    os.close(r)
    with open('identities.tmp', 'w') as out:
        out.write(f'{os.getpid()} {child} {os.getpgrp()}')
    os.rename('identities.tmp', 'identities')
    if mode == 'orphan' or mode == 'detached':
        os._exit(23)
    if mode == 'flood':
        while True:
            os.write(1, b'x' * 8192)
    while True:
        time.sleep(0.1)
'''


class Client:
    def __init__(self, root, command, *, cwd=None, env=(), version="1", output_pipe=None):
        self.root = root
        self.group = None
        self.process = subprocess.Popen(
            [str(HELPER), f"--protocol={version}", cwd or str(root), command, *env],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE if output_pipe is None else output_pipe[1], stderr=subprocess.PIPE,
            bufsize=0, cwd=root, env={"HOME": str(root), "INHERITED_ONLY": "not supplied", "OPENAI_API_KEY": "fixture-not-a-secret"},
        )
        if output_pipe is not None:
            self.process.stdout = os.fdopen(os.dup(output_pipe[0]), "rb", buffering=0)

    def exact(self, size):
        data = bytearray()
        end = time.monotonic() + 4
        while len(data) < size:
            assert select.select([self.process.stdout], [], [], max(0, end - time.monotonic()))[0], "frame timeout"
            chunk = os.read(self.process.stdout.fileno(), size - len(data))
            assert chunk, "unexpected output EOF"
            data.extend(chunk)
        return bytes(data)

    def frame(self):
        size, = struct.unpack(">I", self.exact(4))
        assert 1 <= size <= LIMIT + 1, size
        return self.exact(size)

    def ready(self):
        message = self.frame()
        assert message[:3] == b"\x01\0\1" and len(message) == 7, message
        self.group, = struct.unpack(">I", message[3:])
        assert self.group > 1
        return self.group

    def send(self, frame=DEMAND):
        self.process.stdin.write(frame)

    def quiet(self):
        assert not select.select([self.process.stdout], [], [], 0.1)[0], "unsolicited frame"

    def drain(self):
        output = bytearray()
        while True:
            self.send()
            frame = self.frame()
            if frame[0] == 3:
                return bytes(output), self.result(frame)
            assert frame[0] == 2 and 1 < len(frame) <= LIMIT + 1, frame[:1]
            output.extend(frame[1:])

    @staticmethod
    def result(frame):
        assert len(frame) == 6 and frame[0] == 3, frame
        return frame[1], struct.unpack(">I", frame[2:])[0]

    def exited(self, code=0):
        assert self.process.wait(timeout=4) == code
        assert self.process.stdout.read() == b"", "extra response after settle"
        assert self.process.stderr.read() == b"", "unexpected helper diagnostics"

    def identities(self):
        p = self.root / "identities"
        end = time.monotonic() + 4
        while not p.exists():
            assert time.monotonic() < end, "fixture did not publish identities"
            time.sleep(0.01)
        parent, child, group = map(int, p.read_text().split())
        assert parent == group == self.group and child > 1 and child != parent
        return parent, child

    def close(self):
        if not self.process.stdin.closed:
            self.process.stdin.close()
        # If the fixture failed, closing the protocol still asks the guard to clean up. Only this exact Popen child may be killed on timeout.
        try:
            self.process.wait(timeout=4)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait(timeout=4)
            raise
        finally:
            self.process.stdout.close()
            self.process.stderr.close()


def gone(*pids):
    end = time.monotonic() + 4
    for pid in pids:
        while True:
            try:
                os.kill(pid, 0)  # Observe only the exact identities published by our disposable fixture.
            except ProcessLookupError:
                break
            assert time.monotonic() < end, f"owned process {pid} still present"
            time.sleep(0.01)


class ProtocolTest(unittest.TestCase):
    @contextlib.contextmanager
    def client(self, command=None, *, mode=None, env=(), **options):
        with tempfile.TemporaryDirectory(prefix="minga-run-") as path:
            root = Path(path).resolve()
            fixture = root / "probe.py"
            fixture.write_text(FIXTURE)
            if mode is not None:
                command = "exec " + shlex.join([sys.executable, "-I", "-S", str(fixture), mode, str(root)])
            client = Client(root, command, env=env, **options)
            try:
                yield client
            finally:
                client.close()

    def test_pty_and_explicit_environment(self):
        with self.client(mode="properties", env=("EXPLICIT=provided", "TERM=bad", "OPENAI_API_KEY=fixture", "ANTHROPIC_API_KEY=fixture", "MINGA_GATEWAY_TOKEN=fixture")) as client:
            group = client.ready()
            client.quiet()
            output, result = client.drain()
            self.assertEqual(output, f"{group}\nerr\r\n".encode())
            self.assertEqual(result, (0, 0))
            client.exited()
            gone(group)

    def test_exact_long_binary_output_and_credit(self):
        with self.client(mode="bytes") as client:
            client.ready()
            client.quiet()
            client.send(DEMAND[:2])
            client.quiet()
            client.send(DEMAND[2:])
            first = client.frame()
            self.assertEqual(first[0], 2)
            client.quiet()
            tail, result = client.drain()
            self.assertEqual(first[1:] + tail, b"first\x00\xff\r\n\x1b[31m" + bytes(range(256)) * 1200)
            self.assertEqual(result, (0, 0))
            client.exited()

    def test_normal_and_error_statuses_are_not_helper_sentinels(self):
        for code in (0, 1, 127, 200, 204, 255):
            with self.subTest(code=code), self.client(f"exit {code}") as client:
                group = client.ready()
                self.assertEqual(client.drain(), (b"", (0, code)))
                client.exited()
                gone(group)
        with self.client(mode="signal") as client:
            client.ready()
            self.assertEqual(client.drain(), (b"", (1, signal.SIGTERM)))
            client.exited()

    def test_setup_failure_distinct_from_shell_exit(self):
        with self.client("exit 127", cwd="/nonexistent-minga-run-fixture") as client:
            client.ready()
            self.assertEqual(client.result(client.frame()), (4, 0))
            client.exited()
        with self.client("exit 0", version="0") as client:
            self.assertEqual(client.result(client.frame()), (4, 0))
            client.exited()

    def test_terminal_read_and_settings_stop(self):
        for mode, sig in (("readtty", signal.SIGTTIN), ("read1", signal.SIGTTIN), ("read2", signal.SIGTTIN), ("readchild", signal.SIGTTIN), ("settings1", signal.SIGTTOU), ("settings2", signal.SIGTTOU)):
            with self.subTest(mode=mode), self.client(mode=mode) as client:
                group = client.ready()
                self.assertEqual(client.drain(), (b"before\n", (2, sig)))
                client.exited()
                gone(group)

    def test_stop_and_eof_while_credit_withheld(self):
        for mode in ("group", "flood"):
            for termination in ("stop", "eof", "partial_eof"):
                with self.subTest(mode=mode, termination=termination), self.client(mode=mode) as client:
                    client.ready()
                    pids = client.identities()
                    client.quiet()
                    if termination == "stop":
                        client.send(STOP)
                    else:
                        if termination == "partial_eof":
                            client.send(DEMAND[:2])
                        client.process.stdin.close()
                    self.assertEqual(client.result(client.frame()), (3, 0))
                    client.exited()
                    gone(*pids)

    def test_stop_with_outstanding_demand(self):
        with self.client(mode="group") as client:
            client.ready()
            pids = client.identities()
            client.send()
            client.quiet()
            client.send(STOP)
            self.assertEqual(client.result(client.frame()), (3, 0))
            client.exited()
            gone(*pids)

    def test_invalid_and_duplicate_requests_clean_up(self):
        for invalid in (b"\0\0\0\2\x05", b"\0\0\0\1\x07", DEMAND + DEMAND):
            with self.subTest(invalid=invalid), self.client(mode="group") as client:
                client.ready()
                pids = client.identities()
                client.send(invalid)
                self.assertEqual(client.result(client.frame()), (3, 0))
                client.exited(1)
                gone(*pids)

    def test_invalid_control_abandons_blocked_response(self):
        for close_control in (False, True):
            with self.subTest(close_control=close_control):
                output_pipe = os.pipe()
                try:
                    with self.client(mode="group", output_pipe=output_pipe) as client:
                        client.ready()
                        pids = client.identities()
                        # Fill the actual response pipe after Ready and before sending invalid control.
                        # No PTY demand or scheduler timing is needed to make settlement unwritable.
                        writer = output_pipe[1]
                        os.set_blocking(writer, False)
                        for size in (4096, 1):
                            while True:
                                try:
                                    os.write(writer, b"x" * size)
                                except BlockingIOError:
                                    break
                        client.send(b"\0\0\0\1\x07")
                        if close_control:
                            client.process.stdin.close()
                        self.assertEqual(client.process.wait(timeout=4), 1)
                        gone(*pids)
                        self.assertEqual(client.process.stderr.read(), b"")
                finally:
                    for fd in output_pipe:
                        os.close(fd)

    def test_normal_exit_cleans_up_descendants(self):
        with self.client(mode="orphan") as client:
            client.ready()
            pids = client.identities()
            self.assertEqual(client.drain(), (b"", (0, 23)))
            client.exited()
            gone(*pids)

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux subreaper contract")
    def test_linux_adopts_detached_descendant(self):
        with self.client(mode="detached") as client:
            client.ready()
            pids = client.identities()
            self.assertEqual(client.drain(), (b"", (0, 23)))
            client.exited()
            gone(*pids)

    def test_helper_kill_closes_guard_control(self):
        with self.client(mode="group") as client:
            client.ready()
            pids = client.identities()
            client.process.kill()  # Only the subprocess this test started.
            self.assertEqual(client.process.wait(timeout=4), -signal.SIGKILL)
            gone(*pids)


def run_parallel():
    cases = [
        f"{ProtocolTest.__name__}.{name}"
        for name in unittest.defaultTestLoader.getTestCaseNames(ProtocolTest)
    ]
    command = [sys.executable, str(Path(__file__).resolve()), str(HELPER)]
    stop_signal = None

    def request_stop(signum, _frame):
        nonlocal stop_signal
        stop_signal = stop_signal or signum

    def run_case(case):
        if stop_signal:
            return None
        # Only this worker starts, signals, and reaps its case. The dispatcher
        # records cancellation without interrupting a spawn in progress.
        with subprocess.Popen(
            [*command, case],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            errors="backslashreplace",
        ) as child:
            while not stop_signal:
                try:
                    output, _ = child.communicate(timeout=0.1)
                    return child.returncode, output
                except subprocess.TimeoutExpired:
                    continue
            # The case owns the helper's control pipe; ending the case sends EOF.
            child.terminate()
            output, _ = child.communicate()
            return child.returncode, output

    failed = 0
    with contextlib.ExitStack() as stack:
        for sig in (signal.SIGTERM, signal.SIGINT):
            previous = signal.signal(sig, request_stop)
            stack.callback(signal.signal, sig, previous)
        workers = stack.enter_context(ThreadPoolExecutor(max_workers=4))
        # Print complete case logs in serial suite order, even if a case fails.
        for case, result in zip(cases, workers.map(run_case, cases)):
            if result is None:
                continue
            returncode, output = result
            print(f"=== {case} (exit {returncode}) ===")
            print(output, end="", flush=True)
            failed += returncode != 0
    if stop_signal:
        print(f"Cancelled protocol cases ({signal.Signals(stop_signal).name})")
        return 128 + stop_signal
    print(f"Finished {len(cases)} isolated protocol cases ({failed} failed)")
    return int(failed != 0)


if __name__ == "__main__":
    if HELPER is None:
        raise SystemExit("usage: run_protocol_test.py /absolute/path/to/minga-run [--parallel | unittest arguments]")
    if sys.argv[1:] == ["--parallel"]:
        raise SystemExit(run_parallel())
    unittest.main(verbosity=2)
