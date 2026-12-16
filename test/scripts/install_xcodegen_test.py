"""Exercise scripts/install_xcodegen against a fake release archive, with no network.

Run: python3 -m unittest discover -s test/scripts -p 'install_xcodegen_test.py'
"""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest
import zipfile


ROOT = Path(__file__).resolve().parents[2]
INSTALL = ROOT / "scripts/install_xcodegen"
VERSION = (ROOT / ".xcodegen-version").read_text().strip()

# curl copies the fake archive and logs each download; ditto unpacks it (keeping modes) or copies a tree.
CURL = """#!/bin/sh
out=
while [ $# -gt 0 ]; do
  if [ "$1" = "-o" ]; then out=$2; shift; fi
  shift
done
echo download >> "$FAKE_LOG"
cp "$FAKE_ARCHIVE" "$out"
"""
DITTO = """#!/bin/sh
if [ "$1" = "-x" ]; then
  exec python3 -c '
import os, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    for info in archive.infolist():
        path = archive.extract(info, sys.argv[2])
        mode = info.external_attr >> 16
        if mode:
            os.chmod(path, mode)
' "$3" "$4"
fi
mkdir -p "$(dirname "$2")"
cp -R "$1" "$2"
"""


class InstallXcodegenTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        tools = self.root / "tools"
        tools.mkdir()
        for name, body in (("curl", CURL), ("ditto", DITTO)):
            (tools / name).write_text(body)
            (tools / name).chmod(0o755)
        self.archive = self.root / "xcodegen.zip"
        with zipfile.ZipFile(self.archive, "w") as archive:
            binary = zipfile.ZipInfo("xcodegen/bin/xcodegen")
            binary.external_attr = 0o100755 << 16
            archive.writestr(binary, f"#!/bin/sh\necho 'Version: {VERSION}'\n")
            archive.writestr("xcodegen/share/xcodegen/SettingPresets/base.yml", "base: {}\n")
        self.log = self.root / "downloads.log"
        self.prefix = self.root / "prefix"
        self.env = dict(os.environ, PATH=f"{tools}:{os.environ['PATH']}", TMPDIR=str(self.root),
                        FAKE_ARCHIVE=str(self.archive), FAKE_LOG=str(self.log))

    def install(self):
        result = subprocess.run([str(INSTALL), str(self.prefix)], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def downloads(self):
        return len(self.log.read_text().splitlines()) if self.log.exists() else 0

    def test_installs_into_prefix_without_touching_other_files(self):
        (self.prefix / "bin").mkdir(parents=True)
        (self.prefix / "bin/other-tool").write_text("keep\n")

        self.assertEqual(self.install(), str(self.prefix / "bin"))

        self.assertTrue(os.access(self.prefix / "bin/xcodegen", os.X_OK))
        self.assertTrue((self.prefix / "share/xcodegen/SettingPresets/base.yml").is_file())
        self.assertEqual((self.prefix / "bin/other-tool").read_text(), "keep\n")

    def test_second_run_is_a_no_op(self):
        self.install()
        self.assertEqual(self.install(), str(self.prefix / "bin"))
        self.assertEqual(self.downloads(), 1)

    def test_repairs_a_matching_binary_with_empty_presets(self):
        (self.prefix / "bin").mkdir(parents=True)
        (self.prefix / "bin/xcodegen").write_text(f"#!/bin/sh\necho 'Version: {VERSION}'\n")
        (self.prefix / "bin/xcodegen").chmod(0o755)
        (self.prefix / "share/xcodegen").mkdir(parents=True)

        self.install()

        self.assertEqual(self.downloads(), 1)
        self.assertTrue((self.prefix / "share/xcodegen/SettingPresets/base.yml").is_file())


if __name__ == "__main__":
    unittest.main()
