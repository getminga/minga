#!/usr/bin/env python3
"""Test launcher decisions at the boundary, without starting Mix or a GUI."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
FILE = "notes/draft with spaces.txt"
VERSION = "0.1.0-dev.7"
RECORDER = """#!/usr/bin/env python3
import base64, json, os, sys
args = sys.argv[1:]
if args == ['start']:
    args = [base64.urlsafe_b64decode(value + '=' * (-len(value) % 4)).decode()
            for value in os.environ['MINGA_CLI_ARGS_B64'].split(',') if value]
elif args[:2] == ['minga', '--']:
    args = args[2:]
backend = os.environ.get('MINGA_LAUNCH_BACKEND', 'cli')
if os.path.basename(sys.argv[0]) == 'minga-mac':
    backend = 'mac'
print(json.dumps([backend, args, os.environ.get('WAYLAND_DISPLAY'), os.environ.get('DISPLAY')]))
"""


class FrontendLauncherTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="minga launch test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.release = self.root / "usr/lib/minga"
        self.bin = self.root / "usr/bin"
        self.home = self.root / "home"
        self.home.mkdir()
        for relative in ("bin/minga", "bin/minga-dev", "bin/lib/minga", "bin/lib/minga-dev",
                         "bin/lib/source-cli.sh", "bin/lib/frontend.sh", "bin/lib/erl-flags.sh",
                         "scripts/dev_profile.py"):
            destination = self.source / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / relative, destination)
        self.put(self.source / "bin/lib/minga-mac", RECORDER, executable=True)
        self.put(self.bin / "mix", RECORDER, executable=True)
        self.put(self.release / "bin/minga", RECORDER, executable=True)
        self.put(self.release / "releases/start_erl.data", f"17.1.1 {VERSION}")
        launchers = self.release / "launchers"
        launchers.mkdir()
        shutil.copy2(REPO / "macos/Resources/bin/minga-headless", launchers / "minga")
        shutil.copy2(REPO / "bin/lib/frontend.sh", launchers / "frontend.sh")
        (self.bin / "minga").symlink_to("../lib/minga/launchers/minga")
        self.platform("Linux")
        self.commands = (self.source / "bin/minga", self.bin / "minga")
        self.env = {"HOME": str(self.home), "PATH": str(self.bin) + ":" + os.environ["PATH"],
                    "MINGA_SKIP_NATIVE_LAUNCH_BUILD": "1"}

    def put(self, path, content, executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        if executable:
            path.chmod(0o755)

    def platform(self, os_name):
        self.put(self.bin / "uname", f"#!/bin/sh\necho {os_name}\n", executable=True)

    def install_renderer_file(self):
        for path in (self.source / "priv", self.release / f"lib/minga-{VERSION}/priv"):
            path.mkdir(parents=True)
            (path / "minga-renderer-gtk").symlink_to(shutil.which("true"))

    def run_launcher(self, launcher, *args, **env):
        return subprocess.run([launcher, *args], cwd=self.home, env={**self.env, **env},
                              text=True, capture_output=True, start_new_session=True, timeout=3)

    def check_launch(self, launcher, *args, backend, forwarded=None, **env):
        result = self.run_launcher(launcher, *args, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [backend, list(args) if forwarded is None else forwarded,
                                                     env.get("WAYLAND_DISPLAY"), env.get("DISPLAY")])

    def test_graphical_default_and_attach_select_gtk_on_linux(self):
        self.install_renderer_file()
        for command in self.commands:
            self.check_launch(command, FILE, backend="gtk", WAYLAND_DISPLAY="wayland-1")
            self.check_launch(command, "+gui", FILE, backend="gtk", forwarded=[FILE], DISPLAY=":2")
            self.check_launch(command, "attach", "ssh://example.test/repo", backend="gtk", DISPLAY=":2")

    def test_headless_only_install_rejects_graphical_launch(self):
        for command in self.commands:
            failure = self.run_launcher(command, FILE, DISPLAY=":2")
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("GTK4 renderer not installed", failure.stderr)
            failure = self.run_launcher(command, "+gui", FILE, DISPLAY=":2")
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("GTK4 renderer not installed", failure.stderr)

    def test_linux_requires_display_and_cli_bypasses_gui_checks(self):
        for command in self.commands:
            result = self.run_launcher(command, FILE)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("requires a Wayland or X11 display", result.stderr)
            for args in (("--version",), ("--help",), ("--headless",),
                         ("sessions", "ssh://example.test")):
                self.check_launch(command, *args, backend="cli", forwarded=list(args))

    def test_mcp_subcommand_execs_minga_mcp_without_booting_beam(self):
        mcp_recorder = """#!/usr/bin/env python3
import json, os, sys
print(json.dumps({"bin": sys.argv[0], "args": sys.argv[1:], "cwd": os.getcwd()}))
"""
        self.put(self.source / "priv/minga-mcp", mcp_recorder, executable=True)
        self.put(self.release / f"lib/minga-{VERSION}/priv/minga-mcp", mcp_recorder, executable=True)
        mac_bin = self.home / "AppTest/Minga.app/Contents/Resources/bin"
        mac_bin.mkdir(parents=True, exist_ok=True)
        shutil.copy2(REPO / "macos/Resources/bin/minga", mac_bin / "minga")
        self.put(mac_bin / "minga-mcp", mcp_recorder, executable=True)
        for command in (*self.commands, mac_bin / "minga"):
            for args in (("mcp",), ("mcp", "--strict", "--project", FILE), ("mcp", "--help"),
                         ("mcp", "setup", "--apply", "--json", "claude"),
                         ("mcp", "setup", "--scope", "project", "--help"),
                         ("mcp", "doctor", "--json", "--project", FILE)):
                result = self.run_launcher(command, *args)
                self.assertEqual(result.returncode, 0, result.stderr)
                payload = json.loads(result.stdout)
                self.assertTrue(payload["bin"].endswith("minga-mcp"), payload)
                self.assertEqual(payload["args"], list(args[1:]))
                self.assertEqual(Path(payload["cwd"]).resolve(), self.home.resolve())

    def test_desktop_launch_asks_for_the_login_shell_path_and_a_terminal_launch_does_not(self):
        self.install_renderer_file()
        self.put(self.release / "bin/minga",
                 "#!/bin/sh\nprintf '%s\\n' \"${MINGA_READ_LOGIN_SHELL_PATH:-unset}\"\n", executable=True)

        def marker(**env):
            result = subprocess.run([self.bin / "minga", FILE], cwd=self.home,
                                    env={**self.env, "WAYLAND_DISPLAY": "wayland-1", **env},
                                    stdin=subprocess.DEVNULL, text=True, capture_output=True,
                                    start_new_session=True, timeout=3)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout.strip()

        # A desktop entry starts Minga with no terminal attached to any standard stream.
        self.assertEqual(marker(), "1")
        # An inherited marker is not trusted: only the launcher's own check sets it.
        result = subprocess.run(
            ["sh", "-c", 'exec "$1" "$2" </dev/null >/tmp/out 2>&1 || true', "_", str(self.bin / "minga"), FILE],
            cwd=self.home, env={**self.env, "WAYLAND_DISPLAY": "wayland-1", "MINGA_READ_LOGIN_SHELL_PATH": "1"},
            capture_output=True, text=True, timeout=3)
        self.assertEqual(result.returncode, 0)

    def test_mac_editor_and_attach_delegate_to_native_launcher(self):
        self.platform("Darwin")
        app = self.home / "Applications/Minga.app"
        bundled = app / "Contents/Resources/bin/minga"
        self.put(bundled, RECORDER.replace("== 'minga-mac'", "== 'minga'"), executable=True)
        for command in self.commands:
            self.check_launch(command, FILE, backend="mac", MINGA_APP_PATH=str(app))
            self.check_launch(command, "attach", "ssh://example.test/repo", backend="mac", MINGA_APP_PATH=str(app))
            self.check_launch(command, "--headless", backend="cli", MINGA_APP_PATH=str(app))

    def test_interactive_launchers_export_restart_support_and_loop_on_exit_75(self):
        self.install_renderer_file()
        state_file = self.root / "restart-count"
        final_code_file = self.root / "final-exit-code"
        script = f"""#!/usr/bin/env python3
import os, pathlib, sys
count_file = pathlib.Path({str(state_file)!r})
final_file = pathlib.Path({str(final_code_file)!r})
count = int(count_file.read_text()) if count_file.exists() else 0
count += 1
count_file.write_text(str(count))
print(
    f"{{count}}:{{os.environ.get('MINGA_RESTART_SUPPORTED', 'unset')}}:{{os.environ.get('MINGA_RESTART_INSTANCE_ID', 'unset')}}",
    flush=True,
)
if count == 1:
    sys.exit(75)
sys.exit(int(final_file.read_text()) if final_file.exists() else 0)
"""
        self.put(self.release / "bin/minga", script, executable=True)
        self.put(self.bin / "mix", script, executable=True)

        for command in self.commands:
            if state_file.exists():
                state_file.unlink()
            final_code_file.write_text("0")
            result = self.run_launcher(command, FILE, WAYLAND_DISPLAY="wayland-1")
            self.assertEqual(result.returncode, 0, result.stderr)
            lines = result.stdout.splitlines()
            self.assertEqual(len(lines), 2, lines)
            c1, s1, id1 = lines[0].split(":")
            c2, s2, id2 = lines[1].split(":")
            self.assertEqual((c1, s1, c2, s2), ("1", "1", "2", "1"))
            self.assertTrue(id1.startswith("pid-"), lines)
            self.assertEqual(id1, id2)

            state_file.unlink()
            final_code_file.write_text("1")
            failure = self.run_launcher(command, FILE, WAYLAND_DISPLAY="wayland-1")
            self.assertEqual(failure.returncode, 1)
            lines = failure.stdout.splitlines()
            self.assertEqual(len(lines), 2, lines)
            self.assertEqual(lines[0].split(":")[1], "1")
            self.assertEqual(lines[1].split(":")[1], "1")
            self.assertEqual(lines[0].split(":")[2], lines[1].split(":")[2])

        state_file.unlink()
        headless = self.run_launcher(
            self.bin / "minga",
            "--headless",
            MINGA_RESTART_SUPPORTED="1",
            MINGA_RESTART_INSTANCE_ID="pid-999",
        )
        self.assertEqual(headless.returncode, 75, headless.stderr)
        self.assertEqual(headless.stdout.splitlines(), ["1:unset:unset"])


if __name__ == "__main__":
    unittest.main()
