"""Exercise immutable CI product selection and the macOS archive boundary."""

from datetime import datetime, timedelta, timezone
import hashlib
import io
import json
import os
from pathlib import Path
import stat
import sys
import tarfile
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import promote_macos_app as promotion


class ProducerSelectionTest(unittest.TestCase):
    source = "a" * 40
    run_id = 12

    def setUp(self):
        now = datetime.now(timezone.utc)
        self.time = now.isoformat()
        self.expires = (now + timedelta(days=1)).isoformat()

    def job(self, attempt):
        return {"name": promotion.JOB, "head_sha": self.source, "run_id": self.run_id, "run_attempt": attempt,
                "completed_at": self.time,
                "status": "completed", "conclusion": "success", "steps": [{"name": promotion.UPLOAD,
                "conclusion": "success", "started_at": self.time, "completed_at": self.time}]}

    def artifact(self, attempt, **changes):
        return {"id": 1000 + attempt, "name": promotion.artifact_name(self.source, attempt),
                "expired": False, "expires_at": self.expires, "created_at": self.time, "digest": "sha256:" + "b" * 64,
                "workflow_run": {"id": self.run_id, "head_sha": self.source, "head_branch": "main",
                                 "repository_id": 1, "head_repository_id": 1}, **changes}

    def select(self, jobs, artifacts):
        return promotion.select_artifact(self.source, self.run_id, 4, jobs,
                                         lambda name: [item for item in artifacts if item["name"] == name])

    def test_uses_actual_inherited_producer_not_an_upload_from_an_unrelated_attempt(self):
        selected = self.select([self.job(1), self.job(3), self.job(5)],
                               [self.artifact(i) for i in range(1, 6)])
        self.assertEqual(selected["id"], 1003)
        self.assertEqual(selected["run_attempt"], 3)

    def test_artifact_finalized_during_post_steps_still_belongs_to_the_producing_job(self):
        producer = self.job(4)
        producer["steps"][0].update(started_at="2026-12-30T21:44:11Z", completed_at="2026-12-30T21:44:14Z")
        producer["completed_at"] = "2026-12-30T21:44:26Z"
        artifact = self.artifact(4, created_at="2026-12-30T21:44:15Z")
        self.assertEqual(self.select([producer], [artifact])["id"], artifact["id"])
        for created in ("2026-12-30T21:44:10Z", "2026-12-30T21:44:27Z"):
            with self.subTest(created=created), self.assertRaisesRegex(ValueError, "not uploaded"):
                self.select([producer], [dict(artifact, created_at=created)])

    def test_no_fallback_when_latest_swift_execution_did_not_produce_a_valid_artifact(self):
        latest = self.artifact(4)
        bad_execution = {**self.job(4), "conclusion": "failure"}
        wrong_run = {**latest["workflow_run"], "id": 13}
        wrong_source = {**latest["workflow_run"], "head_sha": "b" * 40}
        fork = {**latest["workflow_run"], "head_repository_id": 2}
        late = (datetime.fromisoformat(self.time) + timedelta(seconds=1)).isoformat()
        for jobs, uploads, reason in [
            ([self.job(4)], [], "missing"),
            ([bad_execution], [latest], "did not succeed"),
            ([self.job(4)], [latest, latest], "ambiguous"),
            ([self.job(4)], [self.artifact(4, digest=None)], "ZIP digest"),
            ([self.job(4)], [self.artifact(4, expired=True)], "expired"),
            ([self.job(4)], [self.artifact(4, created_at=late)], "not uploaded"),
            *[([self.job(4)], [self.artifact(4, workflow_run=run)], "provenance")
              for run in (wrong_run, wrong_source, fork)],
        ]:
            with self.subTest(reason=reason, uploads=uploads), self.assertRaisesRegex(ValueError, reason):
                self.select([self.job(3), *jobs], [self.artifact(3), *uploads])


class AppArchiveTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.app = self.root / promotion.APP
        self.downloads = self.root / "downloads"
        self.downloads.mkdir()
        self.target = self.root / "restored"
        self.identity = {"source_sha": "a" * 40, "run_id": 12, "run_attempt": 3, "xcode": "27.1", "sdk": "27.1"}
        for path in [f"{promotion.APP}/Contents/Info.plist", *promotion.EXECUTABLES]:
            file = self.root / path
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_bytes(path.encode())
            file.chmod(0o751)

    def bundle(self, extra=()):
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode="w:") as bundle:
            bundle.add(self.app, arcname=promotion.APP)
            for member, body in extra:
                bundle.addfile(member, io.BytesIO(body) if body is not None else None)
        return tar.getvalue()

    def zip(self, tar=None, identity=None, extra=()):
        path = self.downloads / "21.zip"
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(promotion.TAR, self.bundle() if tar is None else tar)
            archive.writestr(promotion.IDENTITY, json.dumps(self.identity if identity is None else identity))
            for info, contents in extra:
                archive.writestr(info, contents)
        with path.open("rb") as stream:
            return {"id": 21, "digest": "sha256:" + hashlib.file_digest(stream, "sha256").hexdigest()}

    def restore(self, ref):
        promotion.restore_downloaded(self.downloads, ref, self.identity, self.target)

    def test_preserves_executable_bytes_modes_and_versioned_framework_symlinks(self):
        framework = self.app / "Contents/Frameworks/MingaCore.framework"
        version = framework / "Versions/A"
        version.mkdir(parents=True)
        (version / "MingaCore").write_bytes(b"built framework")
        (version.parent / "Current").symlink_to("A")
        (framework / "MingaCore").symlink_to("Versions/Current/MingaCore")

        self.restore(self.zip())

        executable = promotion.EXECUTABLES[0]
        self.assertEqual((self.target / executable).read_bytes(), (self.root / executable).read_bytes())
        self.assertEqual(stat.S_IMODE((self.target / executable).stat().st_mode), 0o751)
        copied_framework = self.target / framework.relative_to(self.root)
        self.assertEqual(os.readlink(copied_framework / "Versions/Current"), "A")
        self.assertEqual(os.readlink(copied_framework / "MingaCore"), "Versions/Current/MingaCore")
        self.assertEqual((copied_framework / "MingaCore").read_bytes(), b"built framework")

    def test_rejects_transport_replacement_and_build_identity_mismatches(self):
        ref = self.zip()
        replacement = {**self.identity, "sdk": "28.0"}
        self.zip(identity=replacement)
        with self.assertRaisesRegex(ValueError, "ZIP transport digest mismatch"):
            self.restore(ref)
        for change in ({"source_sha": "b" * 40}, {"run_id": 13}, {"run_attempt": 4}, replacement):
            with self.subTest(identity=change), self.assertRaisesRegex(ValueError, "source, attempt or toolchain mismatch"):
                self.restore(self.zip(identity={**self.identity, **change}))
        self.assertFalse(self.target.exists())

    def test_rejects_unsafe_zip_entries_without_extracting(self):
        with self.assertRaisesRegex(ValueError, "ZIP entries"):
            self.restore(self.zip(extra=[("../outside", "must not be written")]))
        self.assertFalse(self.target.exists())
        self.assertFalse((self.root / "outside").exists())

    def test_rejects_path_traversal_aliases_devices_and_escaping_links(self):
        resources = f"{promotion.APP}/Contents/Resources"
        for path, member_type, target, reason in [
            ("../../outside", tarfile.REGTYPE, "", "unsafe app member"),
            (f"{promotion.APP}/contents", tarfile.DIRTYPE, "", "duplicate"),
            (f"{resources}/ReLeAsE", tarfile.DIRTYPE, "", "already contains"),
            (f"{resources}/bin/Minga-MCP", tarfile.SYMTYPE, "minga", "already contains"),
            (f"{resources}/pipe", tarfile.FIFOTYPE, "", "unsupported"),
            (f"{resources}/hardlink", tarfile.LNKTYPE, promotion.EXECUTABLES[0], "unsupported"),
            (f"{resources}/absolute", tarfile.SYMTYPE, "/outside", "unsafe app symlink"),
            (f"{resources}/escaping", tarfile.SYMTYPE, "../../../outside", "escapes bundle"),
            (f"{resources}/cycle", tarfile.SYMTYPE, "cycle", "unsafe app symlink"),
        ]:
            member = tarfile.TarInfo(path)
            member.type, member.linkname = member_type, target
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, reason):
                self.restore(self.zip(tar=self.bundle([(member, None)])))
        self.assertFalse(self.target.exists())
        self.assertFalse((self.root / "outside").exists())

    def test_rejects_traversing_symlink_before_dot_dot_even_if_lexically_contained(self):
        resources = f"{promotion.APP}/Contents/Resources"
        first = tarfile.TarInfo(f"{resources}/alias")
        first.type, first.linkname = tarfile.SYMTYPE, "../.."
        escape = tarfile.TarInfo(f"{resources}/escape")
        escape.type, escape.linkname = tarfile.SYMTYPE, "alias/../Info.plist"
        with self.assertRaisesRegex(ValueError, "escapes bundle"):
            self.restore(self.zip(tar=self.bundle([(first, None), (escape, None)])))
        self.assertFalse(self.target.exists())


if __name__ == "__main__":
    unittest.main()
