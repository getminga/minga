"""Run and reap the two independent native helper checks."""

from pathlib import Path
import signal
import subprocess
import sys


def main(logs):
    checks = (
        ("Language server cleanup", "lsp", ["test/scripts/lsp_process_cleanup_test.py"]),
        ("Run helper protocol and process cleanup", "run", ["test/zig/run_protocol_test.py", str(Path("priv/minga-run").resolve()), "--parallel"]),
    )
    stop_signal = None

    def request_stop(signum, _frame):
        nonlocal stop_signal
        stop_signal = stop_signal or signum

    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, request_stop)

    children = []
    try:
        for label, name, command in checks:
            if stop_signal:
                break
            path = logs / f"{name}.log"
            with path.open("w") as output:
                # Popen registers the child after exec, when TERM no longer sees this process's handler.
                child = subprocess.Popen([sys.executable, *command], stdout=output, stderr=subprocess.STDOUT)
            children.append((label, path, child))

        for _, _, child in children:
            while not stop_signal:
                try:
                    child.wait(timeout=0.1)
                    break
                except subprocess.TimeoutExpired:
                    continue
    finally:
        # Either signal asks both producers to clean up their own descendants before exiting.
        for _, _, child in children:
            if child.poll() is None:
                child.terminate()
        for _, _, child in children:
            child.wait()

    for label, path, child in children:
        print(f"{label} (exit {child.returncode})", flush=True)
        with path.open("rb") as log:
            while chunk := log.read(65536):
                sys.stdout.buffer.write(chunk)
        sys.stdout.buffer.flush()
    return 128 + stop_signal if stop_signal else int(any(child.returncode for _, _, child in children))


if __name__ == "__main__":
    raise SystemExit(main(Path(sys.argv[1])))
