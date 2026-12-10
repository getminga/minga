import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "minga-drive"


def load_drive():
    loader = importlib.machinery.SourceFileLoader("minga_drive", str(SCRIPT))
    spec = importlib.util.spec_from_loader("minga_drive", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


drive = load_drive()


def git(*args, cwd):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True)


class CheckoutResolutionTest(unittest.TestCase):
    """`launch`'s checkout names one worktree of the server's repository, by path, branch or ticket number."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        base = Path(cls.tmp.name).resolve()
        cls.main = base / "repo"
        cls.main.mkdir()
        git("init", "-q", "-b", "main", cwd=cls.main)
        git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--no-verify", "-q", "--allow-empty", "-m", "start", cwd=cls.main)
        trees = base / "trees"
        cls.trees = {}
        for folder, branch in [
            ("feat-drive-checkout-4741", "feat/drive-checkout-4741"),
            ("feat-ticket-47410", "feat/ticket-47410"),
            ("fix-folder-only-12", "fix/renamed-branch"),
            ("feat-one-99", "feat/one-99"),
            ("fix-two-99", "fix/two-99"),
        ]:
            git("worktree", "add", "-q", "-b", branch, str(trees / folder), cwd=cls.main)
            cls.trees[folder] = trees / folder
        git("worktree", "add", "-q", "--detach", str(trees / "detached"), cwd=cls.main)
        cls.trees["detached"] = trees / "detached"
        # A worktree whose folder is gone is not a candidate.
        git("worktree", "add", "-q", "-b", "gone-555", str(trees / "gone-555"), cwd=cls.main)
        subprocess.run(["rm", "-rf", str(trees / "gone-555")], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def resolve(self, spec):
        return drive.resolve_checkout(spec, self.main)

    def test_no_checkout_is_the_servers_own(self):
        self.assertEqual(self.resolve(None), self.main)

    def test_a_path_inside_a_worktree_names_that_worktree(self):
        tree = self.trees["fix-two-99"]
        self.assertEqual(self.resolve(str(tree / "lib" / "deep" / "file.ex")), tree)
        self.assertEqual(self.resolve(str(tree)), tree)
        self.assertEqual(self.resolve(str(self.main / "scripts")), self.main)

    def test_a_branch_name_names_its_worktree(self):
        self.assertEqual(self.resolve("feat/one-99"), self.trees["feat-one-99"])
        self.assertEqual(self.resolve("main"), self.main)

    def test_a_ticket_number_matches_a_whole_number_in_the_branch_or_folder(self):
        self.assertEqual(self.resolve("4741"), self.trees["feat-drive-checkout-4741"])
        self.assertEqual(self.resolve("#4741"), self.trees["feat-drive-checkout-4741"])
        self.assertEqual(self.resolve("47410"), self.trees["feat-ticket-47410"])
        self.assertEqual(self.resolve("12"), self.trees["fix-folder-only-12"])

    def test_more_than_one_match_is_an_error_listing_the_matches(self):
        with self.assertRaises(drive.ScriptError) as raised:
            self.resolve("99")
        message = str(raised.exception)
        self.assertIn("matches 2 worktrees", message)
        self.assertIn(str(self.trees["feat-one-99"]), message)
        self.assertIn(str(self.trees["fix-two-99"]), message)
        self.assertNotIn(str(self.trees["feat-drive-checkout-4741"]), message)

    def test_no_match_is_an_error_listing_every_worktree(self):
        for spec in ("feat/missing", "31337", "555", "/nowhere/near/a/worktree"):
            with self.subTest(spec=spec), self.assertRaises(drive.ScriptError) as raised:
                self.resolve(spec)
            message = str(raised.exception)
            self.assertIn("matches no worktree", message)
            self.assertIn(f"{self.main} (main)", message)
            self.assertIn(f"{self.trees['detached']} (detached HEAD)", message)
            self.assertNotIn("gone-555", message)

    def test_an_empty_checkout_is_an_error(self):
        for spec in ("", "  ", 4741):
            with self.subTest(spec=spec), self.assertRaises(drive.ScriptError):
                self.resolve(spec)


class CheckoutLaunchTest(unittest.TestCase):
    """An instance builds and runs from its own checkout."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()

    def checkout(self, name, built):
        root = self.base / name
        (root / "bin" / "lib").mkdir(parents=True)
        if built:
            binary = drive.app_path(root) / "Contents" / "MacOS" / "Minga"
            binary.parent.mkdir(parents=True)
            binary.write_text("")
        return root

    def test_without_a_built_app_launch_says_how_to_build_it(self):
        root = self.checkout("unbuilt", built=False)
        server = drive.McpServer(self.base / "out", 5, build_first=False)
        self.addCleanup(server.shutdown)
        original = drive.resolve_checkout
        drive.resolve_checkout = lambda spec: root
        self.addCleanup(setattr, drive, "resolve_checkout", original)
        result = server.call_tool({"name": "launch", "arguments": {"checkout": "unbuilt"}})
        self.assertTrue(result["isError"])
        text = result["content"][0]["text"]
        self.assertIn(str(drive.app_path(root)), text)
        self.assertIn(f"cd {root} && mix protocol.gen && ", text)
        self.assertIn("mix swift.build", text)

    def recording_builds(self):
        """Replaces the build with one that records each root it builds and the most builds of one root that ran at once."""
        builds, running, most = [], {}, {}
        guard = threading.Lock()
        barrier = threading.Event()

        def fake_build(root):
            with guard:
                running[root] = running.get(root, 0) + 1
                most[root] = max(most.get(root, 0), running[root])
            # Hold the build open briefly so a second build of the same root, if the lock let it in, would overlap.
            barrier.wait(0.05)
            with guard:
                running[root] -= 1
                builds.append(root)

        original = drive.build
        drive.build = fake_build
        self.addCleanup(setattr, drive, "build", original)
        return builds, most

    def test_a_second_launch_of_a_checkout_builds_it_again(self):
        root = self.checkout("edited", built=True)
        builds, _ = self.recording_builds()
        server = drive.McpServer(self.base / "out", 5, build_first=True)
        self.addCleanup(server.shutdown)
        server.ensure_built(root)
        server.ensure_built(root)
        self.assertEqual(builds, [root, root])

    def test_racing_launches_of_one_checkout_build_one_after_the_other(self):
        first, second = self.checkout("first", built=True), self.checkout("second", built=True)
        builds, most = self.recording_builds()
        server = drive.McpServer(self.base / "out", 5, build_first=True)
        self.addCleanup(server.shutdown)
        threads = [threading.Thread(target=server.ensure_built, args=(root,)) for root in (first, first, second, first)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(sorted(builds), sorted([first, first, second, first]))
        self.assertEqual(most, {first: 1, second: 1})

    def test_the_instance_runs_its_checkouts_launcher_and_copies_from_it(self):
        root = self.checkout("other", built=True)
        (root / "fixture.txt").write_text("from the other checkout")
        record = self.base / "launched"
        launcher = root / "bin" / "lib" / "minga-mac"
        launcher.write_text(f"#!{sys.executable}\nimport pathlib, sys\npathlib.Path({str(record)!r}).write_text(sys.argv[0])\nsys.exit(3)\n")
        launcher.chmod(0o700)
        driven = drive.Driven(self.base / "workspace", self.base / "out", 10, root)
        with self.assertRaisesRegex(RuntimeError, "exited with status 3"):
            driven.start({"copy": {"mix.exs": "fixture.txt"}})
        driven.process.wait()
        self.assertEqual(record.read_text(), str(launcher))
        self.assertEqual((driven.project / "mix.exs").read_text(), "from the other checkout")
        driven.stop(force=True)


class RealSetupTest(unittest.TestCase):
    """`realConfig` starts an instance from a copy of the owner's setup that leads nowhere back to it, and `dockEnvironment` gives it a Dock launch's environment (#5449)."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.home = self.base / "home"
        self.config = self.home / ".config" / "minga"
        self.data = self.home / ".local" / "share" / "minga"
        self.config.mkdir(parents=True)
        (self.config / "config.exs").write_text("use Minga.Config\n\nset :theme, :owner\n")
        (self.config / "oauth.json").write_text('{"openai-codex": {"refresh": "rotating"}}')
        (self.config / "credentials.json").write_text('{"anthropic": "static"}')
        (self.config / "minga.log").write_text("the owner's log\n")
        dotfiles = self.base / "dotfiles"
        dotfiles.mkdir()
        (dotfiles / "gui_settings.exs").write_text("owner gui settings\n")
        # Kept in a dotfiles repository, as an absolute link.
        (self.config / "gui_settings.exs").symlink_to(dotfiles / "gui_settings.exs")
        # Executable files kept in dotfiles: a hook script, and config.exs itself, which the driver appends to.
        for name, text in (("hook.sh", "#!/bin/sh\necho owner hook\n"), ("config.exs", "use Minga.Config\n\nset :theme, :dotfiles\n")):
            (dotfiles / name).write_text(text)
            (dotfiles / name).chmod(0o755)
        (self.data / "extensions" / "notes" / "data").mkdir(parents=True)
        (self.data / "extensions" / "notes" / "lib.ex").write_text("defmodule Notes do\nend\n")
        # A relative link that climbs out of the copied folder.
        (self.data / "extensions" / "notes" / "data" / "shared").symlink_to(Path("../../../../../../../dotfiles"))
        (self.data / "extensions" / "notes" / "data" / "gone").symlink_to("/nowhere/at/all")
        (self.data / "tools" / "pyright").mkdir(parents=True)
        (self.data / "tools" / "pyright" / "pyright").write_text("#!/bin/sh\n")
        (self.data / "tools" / "bin").mkdir()
        (self.data / "tools" / "bin" / "pyright").symlink_to(Path("../pyright/pyright"))
        (self.data / "events.db").write_text("history")
        # Tool.Manager links tools/bin to each tool with an absolute link (Minga.Tool.Manager.create_symlinks/3).
        tools = self.data / "tools"
        (tools / "prettier" / "node_modules" / "prettier" / "bin").mkdir(parents=True)
        (tools / "prettier" / "node_modules" / "prettier" / "bin" / "prettier.cjs").write_text("require('../index.js')\n")
        (tools / "prettier" / "node_modules" / ".bin").mkdir()
        (tools / "prettier" / "node_modules" / ".bin" / "prettier").symlink_to(Path("../prettier/bin/prettier.cjs"))
        (tools / "bin" / "prettier").symlink_to(tools / "prettier" / "node_modules" / ".bin" / "prettier")
        # A pip tool's virtual environment names its own folder, and links its interpreter to one outside.
        python = self.base / "python" / "bin" / "python3"
        python.parent.mkdir(parents=True)
        python.write_text("#!/bin/sh\n")
        python.chmod(0o755)
        venv = tools / "black" / "venv"
        (venv / "bin").mkdir(parents=True)
        (venv / "pyvenv.cfg").write_text(f"home = {python.parent}\ncommand = {python} -m venv {venv}\n")
        (venv / "bin" / "black").write_text(f"#!{venv}/bin/python3\n# toolchain: {self.data}/toolchains/xcodegen\n")
        (venv / "bin" / "python3").symlink_to(python)
        (tools / "bin" / "black").symlink_to(venv / "bin" / "black")
        (self.data / "toolchains" / "xcodegen").mkdir(parents=True)
        sessions = self.config / "agent" / "sessions"
        (sessions / ".remote_tokens").mkdir(parents=True)
        (sessions / ".remote_tokens" / "session-1.json").write_text('{"token": "remote"}')
        (sessions / "session-1.json").write_text("{}")
        self.originals = self.snapshot()

        session = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin:/opt/session"}
        for name, value in {
            "account": lambda: (self.home, "/bin/zsh"),
            "session_variable": session.get,
            "runtime_folders": lambda root: ["/runtime/erlang/bin", "/runtime/elixir/bin"],
        }.items():
            self.addCleanup(setattr, drive, name, getattr(drive, name))
            setattr(drive, name, value)

    def snapshot(self):
        """Every path under the fake home and the dotfiles, with each file's contents or each link's target."""
        found = {}
        for path in sorted([*self.home.rglob("*"), *(self.base / "dotfiles").rglob("*")]):
            if path.is_symlink():
                found[str(path)] = ("link", os.readlink(path))
            elif path.is_file():
                found[str(path)] = ("file", path.read_text())
            else:
                found[str(path)] = ("dir", None)
        return found

    def launch(self, launch):
        """Starts an instance whose launcher records its environment, changes its config and writes a log, then exits."""
        root = self.base / "checkout"
        (root / "bin" / "lib").mkdir(parents=True, exist_ok=True)
        record = self.base / "env.json"
        launcher = root / "bin" / "lib" / "minga-mac"
        launcher.write_text(textwrap.dedent(f"""\
            #!{sys.executable}
            import json, os, pathlib, sys
            pathlib.Path({str(record)!r}).write_text(json.dumps(dict(os.environ)))
            config = pathlib.Path(os.environ["XDG_CONFIG_HOME"]) / "minga"
            if (config / "config.exs").exists():
                with open(config / "config.exs", "a") as handle:
                    handle.write("set :changed_by_instance, true\\n")
            if (config / "gui_settings.exs").exists():
                (config / "gui_settings.exs").write_text("instance gui settings\\n")
            log = pathlib.Path(os.environ["XDG_DATA_HOME"]) / "minga" / "minga.log"
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text("the instance's log\\n")
            sys.exit(3)
            """))
        launcher.chmod(0o700)
        driven = drive.Driven(self.base / "workspace", self.base / "out", 10, root)
        self.addCleanup(driven.stop, True)
        with self.assertRaisesRegex(RuntimeError, "exited with status 3"):
            driven.start({"files": {"mix.exs": ""}, **launch})
        driven.process.wait()
        return driven, json.loads(record.read_text())

    def test_by_default_the_instance_gets_neither_the_real_setup_nor_the_real_home(self):
        driven, env = self.launch({})
        profile = driven.workspace / "profile"
        self.assertEqual(env["HOME"], str(profile / "home"))
        self.assertNotIn("MINGA_DEV_REAL_HOME", env)
        self.assertNotIn("MINGA_READ_LOGIN_SHELL_PATH", env)
        self.assertEqual(env.get("PATH"), os.environ.get("PATH"))
        self.assertFalse((profile / "config" / "minga" / "gui_settings.exs").exists())
        self.assertFalse((profile / "data" / "minga" / "extensions").exists())

    def test_real_config_copies_config_and_extensions_and_keeps_the_real_home(self):
        driven, env = self.launch({"realConfig": True, "config": ["set :lsp_auto_start, false"]})
        config = driven.workspace / "profile" / "config" / "minga"
        data = driven.workspace / "profile" / "data" / "minga"
        self.assertEqual(env["HOME"], str(self.home))
        self.assertEqual(env["MINGA_DEV_REAL_HOME"], "1")
        self.assertEqual(env["XDG_CONFIG_HOME"], str(driven.workspace / "profile" / "config"))
        self.assertNotIn("MINGA_READ_LOGIN_SHELL_PATH", env)
        self.assertEqual(env.get("PATH"), os.environ.get("PATH"))
        # The owner's settings come first and the launch's lines after them, so the launch's win.
        self.assertEqual((config / "config.exs").read_text(), "use Minga.Config\n\nset :theme, :owner\n\n# Added by minga-drive for this instance.\n"
                         "set :lsp_auto_start, false\nset :changed_by_instance, true\n")
        self.assertEqual((config / "credentials.json").read_text(), '{"anthropic": "static"}')
        self.assertFalse((config / "oauth.json").exists())
        self.assertFalse((config / "minga.log").exists())
        # A link out of the copy becomes a copy of what it named; one inside stays a link inside the copy.
        self.assertFalse((config / "gui_settings.exs").is_symlink())
        self.assertEqual((config / "gui_settings.exs").read_text(), "instance gui settings\n")
        shared = data / "extensions" / "notes" / "data" / "shared"
        self.assertFalse(shared.is_symlink())
        self.assertEqual((shared / "gui_settings.exs").read_text(), "owner gui settings\n")
        self.assertFalse(os.path.lexists(data / "extensions" / "notes" / "data" / "gone"))
        self.assertEqual(os.readlink(data / "tools" / "bin" / "pyright"), "../pyright/pyright")
        self.assertEqual((data / "extensions" / "notes" / "lib.ex").read_text(), "defmodule Notes do\nend\n")
        self.assertFalse((data / "events.db").exists())
        self.assertTrue((config / "agent" / "sessions" / "session-1.json").exists())
        self.assertFalse((config / "agent" / "sessions" / ".remote_tokens").exists())

        driven.stop(force=True)
        self.assertEqual(self.snapshot(), self.originals)
        self.assertFalse(driven.workspace.exists())
        kept = sorted(str(path.relative_to(driven.out / "profile-logs")) for path in (driven.out / "profile-logs").rglob("*.log"))
        self.assertEqual(kept, ["data/minga/minga.log"])

    def test_dock_environment_gives_the_session_path_login_shell_and_real_home(self):
        driven, env = self.launch({"dockEnvironment": True})
        self.assertEqual(env["PATH"], "/runtime/erlang/bin:/runtime/elixir/bin:/usr/bin:/bin:/usr/sbin:/sbin:/opt/session")
        self.assertEqual(env["SHELL"], "/bin/zsh")
        self.assertEqual(env["MINGA_READ_LOGIN_SHELL_PATH"], "1")
        self.assertEqual(env["HOME"], str(self.home))
        self.assertEqual(env["MINGA_DEV_REAL_HOME"], "1")
        self.assertFalse((driven.workspace / "profile" / "config" / "minga" / "gui_settings.exs").exists())

    def test_without_a_session_path_the_dock_default_is_used(self):
        drive.session_variable = lambda name: None
        _, env = self.launch({"dockEnvironment": True})
        self.assertEqual(env["PATH"], "/runtime/erlang/bin:/runtime/elixir/bin:" + drive.SESSION_PATH)

    def test_the_options_take_true_or_false(self):
        for key in ("realConfig", "dockEnvironment"):
            with self.assertRaisesRegex(drive.ScriptError, f'"{key}" is true or false'):
                drive.check_launch({key: "yes"})

    def test_installed_tools_run_from_the_copy(self):
        driven, _ = self.launch({"realConfig": True})
        tools = driven.workspace / "profile" / "data" / "minga" / "tools"
        # Tool.Manager's absolute links point at the same tool in the copy, whose own links still work.
        self.assertEqual(os.readlink(tools / "bin" / "prettier"), str(tools / "prettier" / "node_modules" / ".bin" / "prettier"))
        self.assertEqual((tools / "bin" / "prettier").resolve(), tools / "prettier" / "node_modules" / "prettier" / "bin" / "prettier.cjs")
        self.assertEqual(os.readlink(tools / "bin" / "black"), str(tools / "black" / "venv" / "bin" / "black"))
        # The virtual environment runs its interpreter in the copy, which still links to the program outside.
        venv = tools / "black" / "venv"
        toolchains = driven.workspace / "profile" / "data" / "minga" / "toolchains"
        self.assertEqual((venv / "bin" / "black").read_text(), f"#!{venv}/bin/python3\n# toolchain: {toolchains}/xcodegen\n")
        python = self.base / "python" / "bin" / "python3"
        self.assertEqual(os.readlink(venv / "bin" / "python3"), str(python))
        self.assertEqual((venv / "pyvenv.cfg").read_text(), f"home = {python.parent}\ncommand = {python} -m venv {venv}\n")
        driven.stop(force=True)
        self.assertEqual(self.snapshot(), self.originals)

    def test_executable_files_linked_from_dotfiles_arrive_as_copies(self):
        (self.config / "config.exs").unlink()
        (self.config / "config.exs").symlink_to(self.base / "dotfiles" / "config.exs")
        (self.config / "hook.sh").symlink_to(self.base / "dotfiles" / "hook.sh")
        self.originals = self.snapshot()
        driven, _ = self.launch({"realConfig": True, "config": ["set :lsp_auto_start, false"]})
        config = driven.workspace / "profile" / "config" / "minga"
        for name in ("config.exs", "hook.sh"):
            self.assertFalse((config / name).is_symlink(), name)
            self.assertTrue((config / name).is_file(), name)
        self.assertEqual((config / "hook.sh").read_text(), "#!/bin/sh\necho owner hook\n")
        self.assertTrue((config / "config.exs").read_text().startswith("use Minga.Config\n\nset :theme, :dotfiles\n\n# Added by minga-drive"))
        driven.stop(force=True)
        self.assertEqual(self.snapshot(), self.originals)
        self.assertEqual((self.base / "dotfiles" / "config.exs").read_text(), "use Minga.Config\n\nset :theme, :dotfiles\n")

    def test_a_link_back_to_a_folder_being_copied_ends(self):
        source = self.base / "loop"
        (source / "inner").mkdir(parents=True)
        (source / "inner" / "back").symlink_to(source)
        drive.copy_isolated(source, self.base / "copy", [])
        self.assertTrue((self.base / "copy" / "inner").is_dir())
        self.assertFalse((self.base / "copy" / "inner" / "back").exists())


class TeardownTest(unittest.TestCase):
    """Stopping an instance ends the app it launched, even when the app outlives the BEAM and ignores the quit request and SIGTERM."""

    # A stand-in for `bin/lib/minga-mac`: it starts an "app" that answers the driver socket and, once the app is asked to quit, exits like a core that vanished mid-quit.
    LAUNCHER = textwrap.dedent("""\
        #!{python}
        import os, subprocess, sys, time
        app = subprocess.Popen([{python!r}, {app!r}, {quitting!r}], start_new_session={app_own_session})
        open({record!r}, "w").write(str(app.pid))
        while {leader_exits} and not os.path.exists({quitting!r}):
            time.sleep(0.05)
        sys.exit(0) if {leader_exits} else app.wait()
        """)
    # The "app": accepts the driver socket, says ok to quit without quitting, and ignores SIGTERM like an app stuck on a modal alert.
    APP = textwrap.dedent("""\
        import json, os, signal, socket, sys, time
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        server.bind(os.environ["MINGA_DRIVER_SOCKET"])
        server.listen(1)
        connection, _ = server.accept()
        reader = connection.makefile("r")
        for line in reader:
            if json.loads(line).get("action") == "quit":
                open(sys.argv[1], "w").close()
            connection.sendall((json.dumps({{"ok": True}}) + "\\n").encode())
        time.sleep(600)
        """)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()
        self.root = self.base / "checkout"
        (self.root / "bin" / "lib").mkdir(parents=True)
        self.record = self.base / "app.pid"

    def launcher(self, app_own_session, leader_exits):
        app = self.base / "app.py"
        if not app.exists():
            app.write_text(self.APP.format())
        launcher = self.root / "bin" / "lib" / "minga-mac"
        launcher.write_text(self.LAUNCHER.format(python=sys.executable, app=str(app), record=str(self.record), quitting=str(self.base / "quitting"),
                                                 app_own_session=app_own_session, leader_exits=leader_exits))
        launcher.chmod(0o700)

    def driven(self):
        driven = drive.Driven(self.base / "workspace", self.base / "out", 10, self.root)
        driven.QUIT_GRACE = 0.5
        driven.TERM_GRACE = 0.5
        # The stub answers every request with ok, so the first frame and the quit both look done.
        driven.start({})
        app = int(self.record.read_text())
        self.addCleanup(self.kill, app)
        return driven, app

    @staticmethod
    def kill(pid):
        try:
            os.kill(pid, 9)
        except ProcessLookupError:
            pass

    @staticmethod
    def exists(pid):
        return subprocess.run(["ps", "-p", str(pid)], capture_output=True).returncode == 0

    def assert_ends(self, driven, app, force=False):
        start = time.monotonic()
        driven.stop(force=force)
        self.assertFalse(self.exists(app), "the app outlived stop")
        self.assertLess(time.monotonic() - start, 8)
        self.assertFalse(driven.workspace.exists())

    def test_an_app_outside_the_launchers_group_is_found_from_the_socket_and_killed(self):
        self.launcher(app_own_session=True, leader_exits=True)
        driven, app = self.driven()
        self.assertEqual(driven.app.pid, app)
        self.assert_ends(driven, app)

    def test_an_app_left_in_the_group_after_its_leader_exits_is_swept(self):
        self.launcher(app_own_session=False, leader_exits=True)
        driven, app = self.driven()
        # Without the socket's pid or the environment scan, only the group sweep can reach the app.
        driven.app = None
        original = drive.processes_with_env
        drive.processes_with_env = lambda name, value: []
        self.addCleanup(setattr, drive, "processes_with_env", original)
        self.assert_ends(driven, app)

    def test_force_and_repeated_stops_end_the_app_once(self):
        self.launcher(app_own_session=True, leader_exits=False)
        driven, app = self.driven()
        stoppers = [threading.Thread(target=driven.stop, kwargs={"force": True}) for _ in range(3)]
        for stopper in stoppers:
            stopper.start()
        for stopper in stoppers:
            stopper.join()
        self.assertFalse(self.exists(app))
        driven.stop()

    def test_an_app_stopped_before_it_connects_is_found_by_its_environment(self):
        self.launcher(app_own_session=True, leader_exits=False)
        (self.base / "app.py").write_text("import signal, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\ntime.sleep(600)\n")
        driven = drive.Driven(self.base / "workspace", self.base / "out", 30, self.root)
        driven.TERM_GRACE = 0.5
        failures = []
        starter = threading.Thread(target=lambda: self.capture_failure(driven.start, failures))
        starter.start()
        self.assertTrue(drive.wait_until(lambda: self.record.exists() and self.record.read_text(), 10))
        app = int(self.record.read_text())
        self.addCleanup(self.kill, app)
        self.assert_ends(driven, app, force=True)
        starter.join()
        self.assertEqual(len(failures), 1)

    @staticmethod
    def capture_failure(function, failures):
        try:
            function({})
        except Exception as error:  # noqa: BLE001
            failures.append(error)

    def test_a_reused_pid_is_never_signalled(self):
        app = drive.AppProcess(os.getpid())
        app.started = "a different process"
        self.assertFalse(app.alive())
        sent = []
        original = drive.os.kill
        drive.os.kill = lambda pid, signum: sent.append((pid, signum))
        self.addCleanup(setattr, drive.os, "kill", original)
        app.signal(9)
        self.assertEqual(sent, [])


class DragToolTest(unittest.TestCase):
    """The drag tool sends one drag action with the fields an agent gave, then waits for the editor to settle (#4742)."""

    class Recorder:
        def __init__(self):
            self.requests = []

        def send(self, request, timeout=None):
            self.requests.append(request)
            return {"ok": True, "action": request["action"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.server = drive.McpServer(Path(tmp.name) / "out", 5, build_first=False)
        # The recorder is no real instance to stop, so only the server's own folder needs removing.
        self.addCleanup(drive.shutil.rmtree, self.server.workspace, True)
        self.recorder = self.Recorder()
        self.server.instances["1"] = self.recorder

    def test_drag_is_listed_and_forwards_its_ends_and_options(self):
        self.assertIn("drag", [tool["name"] for tool in drive.mcp_tools()])
        result = self.server.call_tool({"name": "drag", "arguments": {
            "instance": "1", "from": {"target": "editor/divider:vertical"}, "by": {"dx": -200}, "modifiers": ["shift"], "steps": 4,
        }})
        self.assertFalse(result["isError"])
        self.assertEqual(self.recorder.requests, [
            {"action": "drag", "from": {"target": "editor/divider:vertical"}, "by": {"dx": -200}, "modifiers": ["shift"], "steps": 4},
            {"action": "waitFrame"},
        ])

    def test_drag_without_settle_sends_only_the_drag(self):
        self.server.call_tool({"name": "drag", "arguments": {
            "instance": "1", "from": {"x": 10, "y": 20}, "to": {"row": 2, "col": 3}, "settle": False,
        }})
        self.assertEqual(self.recorder.requests, [{"action": "drag", "from": {"x": 10, "y": 20}, "to": {"row": 2, "col": 3}}])


class ExitedAssertionTest(unittest.TestCase):
    """The script assertion that the app quit by itself waits on the app's process."""

    def reap_instance(self, instance):
        instance.driven.process.wait()

    def driven_running(self, command):
        driven = drive.Driven(tempfile.mkdtemp(), tempfile.mkdtemp(), timeout=0.5)
        driven.process = subprocess.Popen(command)
        self.addCleanup(self.reap, driven.process)
        return driven

    def reap(self, process):
        if process.poll() is None:
            process.kill()
        process.wait()

    def test_an_app_that_quit_holds(self):
        self.assertIsNone(self.driven_running([sys.executable, "-c", "pass"]).exited())

    def test_an_app_still_running_fails_naming_the_wait(self):
        driven = self.driven_running([sys.executable, "-c", "import time; time.sleep(60)"])
        self.assertEqual(driven.exited(), "the app is still running 0 s later")

    def test_an_app_that_failed_names_its_status(self):
        self.assertEqual(self.driven_running([sys.executable, "-c", "raise SystemExit(3)"]).exited(), "the app exited with status 3")

    def test_the_runner_checks_exited_without_a_capture(self):
        instance = drive.Instance(1, "quit", [(1, {"action": "launch"}), (2, {"action": "assert", "that": "exited"})], Path(tempfile.mkdtemp()), Path(tempfile.mkdtemp()), 0.5)
        instance.driven.start = lambda launch: None
        instance.driven.process = subprocess.Popen([sys.executable, "-c", "pass"])
        self.addCleanup(self.reap_instance, instance)
        instance._run()
        self.assertEqual((instance.failures, instance.passed), ([], 1))


class StaysBehindAssertionTest(unittest.TestCase):
    """The script assertion that a driven instance stayed out of the way reads the instance's placement report (#4795)."""

    def report(self, **changes):
        report = {
            "ok": True, "pid": 50, "active": False, "activationPolicy": "prohibited",
            "frontmost": {"pid": 7, "bundleID": "com.example.other"}, "frontmostAtLaunch": {"pid": 7, "bundleID": "com.example.other"},
            "windows": [{"number": 3, "class": "SwiftUI.AppKitWindow", "frame": [3032, -728, 1100, 760], "onScreenFraction": 0.0015, "key": False, "inFrontOfFrontmost": False}],
        }
        report.update(changes)
        return report

    def window(self, **changes):
        return [dict(self.report()["windows"][0], **changes)]

    def test_a_background_instance_holds(self):
        self.assertIsNone(drive.stays_behind(self.report()))

    def test_an_active_instance_fails(self):
        self.assertEqual(drive.stays_behind(self.report(active=True)), "the instance is the active app")

    def test_a_regular_app_fails_because_it_can_activate(self):
        self.assertIn("can become active", drive.stays_behind(self.report(activationPolicy="0")))

    def test_taking_the_front_from_another_app_fails(self):
        self.assertEqual(drive.stays_behind(self.report(frontmost={"pid": 50, "bundleID": "com.minga.editor.dev"})), "the instance is the frontmost app")

    def test_the_person_switching_apps_still_holds(self):
        self.assertIsNone(drive.stays_behind(self.report(frontmost={"pid": 8, "bundleID": "com.example.third"})))

    def test_a_window_on_a_screen_in_front_or_key_fails(self):
        self.assertEqual(drive.stays_behind(self.report(windows=self.window(onScreenFraction=0.5, frame=[400, 200, 1100, 760]))),
                         "50% of window 3 (SwiftUI.AppKitWindow) is on a screen, at [400, 200, 1100, 760]")
        self.assertIn("in front of a window of the frontmost app", drive.stays_behind(self.report(windows=self.window(inFrontOfFrontmost=True))))
        self.assertIn("is the key window", drive.stays_behind(self.report(windows=self.window(key=True))))

    def test_an_instance_with_no_window_fails(self):
        self.assertEqual(drive.stays_behind(self.report(windows=[])), "the instance shows no window, so there is nothing to prove behind the frontmost app")
        report = self.report()
        del report["windows"]
        self.assertIsNotNone(drive.stays_behind(report))

    def test_a_failed_placement_fails(self):
        self.assertEqual(drive.stays_behind({"ok": False, "error": "unknown action placement"}), "placement failed: unknown action placement")

    def test_the_runner_asks_the_instance_for_its_placement(self):
        instance = drive.Instance(1, "behind", [(1, {"action": "launch"}), (2, {"action": "assert", "that": "staysBehind"})], Path(tempfile.mkdtemp()), Path(tempfile.mkdtemp()), 0.5)
        sent = []
        instance.driven.start = lambda launch: None
        instance.driven.send = lambda request, timeout=None: sent.append(request) or self.report()
        instance._run()
        self.assertEqual((sent, instance.failures, instance.passed), ([{"action": "placement"}], [], 1))


class ExpectToolTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.server = drive.McpServer(Path(tmp.name) / "out", 5, build_first=False)
        self.addCleanup(drive.shutil.rmtree, self.server.workspace, True)
        self.driven = self.instance("1")
        self.state = {
            "editor": {"frameSeq": 10, "active": {"buffer": "report.ex", "viewport": {"cols": 80}}},
            "windows": [{"kind": "sheet"}],
        }
        self.driven.send = self.reply

    def instance(self, key, server=None):
        server = server or self.server
        driven = drive.Driven(server.workspace / key, server.out_root / key, 5)
        driven.out.mkdir(parents=True)
        server.instances[key] = driven
        return driven

    def reply(self, request):
        if request["action"] == "captureSummary":
            return {"ok": True, **self.state}
        self.assertEqual(request["action"], "capture")
        path = request["path"]
        png, metadata = path + ".png", path + ".json"
        Path(png).write_bytes(b"capture")
        Path(metadata).write_text(json.dumps(self.state))
        return {"ok": True, "png": png, "json": metadata}

    def tool(self, name, /, instance="1", **args):
        return self.server.call_tool({"name": name, "arguments": {"instance": instance, **args}})

    def verdict(self, **args):
        reply = self.tool("expect", **args)
        self.assertFalse(reply["isError"], reply)
        return json.loads(reply["content"][0]["text"])

    def test_open_sheet_mismatch_is_not_a_tool_error(self):
        result = self.verdict(that="windows", value=[])
        self.assertFalse(result["passed"])
        self.assertEqual(result["actual"], [{"kind": "sheet"}])
        self.assertEqual(result["expected"], [])
        self.assertEqual(result["evidence"]["frameSeq"], 10)

    def test_relative_assertion_uses_earlier_capture_even_if_current_pane_changes(self):
        self.assertFalse(self.tool("capture", name="before.resize")["isError"])
        self.state["editor"]["active"]["viewport"]["cols"] = 61
        too_wide = self.verdict(that="viewport.cols", op="<=", baseline="before.resize", plus=-20)
        self.assertFalse(too_wide["passed"])
        self.assertEqual((too_wide["actual"], too_wide["expected"]), (61, 60))
        self.state["editor"]["active"]["viewport"]["cols"] = 60
        narrowed = self.verdict(that="viewport.cols", op="<=", baseline="before.resize", plus=-20)
        self.assertTrue(narrowed["passed"])
        self.assertEqual(narrowed["evidence"]["baseline"]["name"], "before.resize")

    def test_named_capture_is_instance_local(self):
        self.assertFalse(self.tool("capture", name="before")["isError"])
        self.instance("2")
        result = self.tool("expect", instance="2", capture="before", that="buffer", value="report.ex")
        self.assertTrue(result["isError"], result)
        self.assertIn("in this instance", result["content"][0]["text"])

    def test_automatic_capture_cannot_overwrite_named_evidence(self):
        self.assertFalse(self.tool("capture", name="capture-2")["isError"])
        self.state["editor"]["active"]["buffer"] = "different.ex"
        self.assertFalse(self.tool("capture")["isError"])
        result = self.verdict(capture="capture-2", that="buffer", value="report.ex")
        self.assertTrue(result["passed"])
        metadata = json.loads(Path(result["evidence"]["capture"]["json"]).read_text())
        self.assertEqual(metadata["editor"]["active"]["buffer"], result["actual"])

    def test_incomparable_values_return_a_tool_error(self):
        result = self.tool("expect", that="viewport.cols", op="<=", value="not a width")
        self.assertTrue(result["isError"], result)
        self.assertIn("cannot be compared", result["content"][0]["text"])

    def test_two_servers_with_the_same_output_parent_keep_capture_evidence_separate(self):
        self.assertFalse(self.tool("capture", name="before")["isError"])
        first = self.verdict(capture="before", that="buffer", value="report.ex")
        other = drive.McpServer(self.server.out_root.parent, 5, build_first=False)
        self.addCleanup(drive.shutil.rmtree, other.workspace, True)
        self.instance("1", other).send = self.reply
        self.state["editor"]["active"]["buffer"] = "other.ex"
        self.assertFalse(other.call_tool({"name": "capture", "arguments": {"instance": "1", "name": "before"}})["isError"])
        metadata = json.loads(Path(first["evidence"]["capture"]["json"]).read_text())
        self.assertEqual(metadata["editor"]["active"]["buffer"], "report.ex")


if __name__ == "__main__":
    unittest.main()
