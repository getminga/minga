import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import ci_conformance_beam as beam


SOURCE = "1" * 40
REPO = "getminga/minga"


class ConformanceBuildReuseTest(unittest.TestCase):
    def test_reuse_requires_the_actual_base_and_only_plain_native_tests_to_change(self):
        swift = b"macos/Tests/MingaTests/FocusTests.swift"
        cases = [
            (SOURCE, b":100644 100644 a b M\0" + swift + b"\0", True),
            (SOURCE, b":000000 100644 a b A\0" + swift + b"\0", True),
            (SOURCE, b":100644 120000 a b T\0" + swift + b"\0", False),
            (SOURCE, b":100644 100644 a b M\0lib/mix/tasks/conformance.gen.ex\0", False),
            (SOURCE, b":100644 100644 a b M\0test/conformance/corpus/index.json\0", False),
            (SOURCE, b":100644 100644 a b M\0macos/Tests/MingaTests/fixture.json\0", False),
            ("2" * 40, b":100644 100644 a b M\0" + swift + b"\0", False),
        ]
        for parent, diff, allowed in cases:
            with self.subTest(parent=parent, diff=diff):
                with patch.object(beam, "run", return_value=parent), patch.object(beam.subprocess, "check_output", return_value=diff):
                    self.assertEqual(beam.same_beam_inputs(SOURCE), allowed)

    def test_artifact_must_belong_to_a_successful_main_run_of_the_base(self):
        run = {"id": 12, "head_branch": "main", "head_sha": SOURCE, "path": beam.WORKFLOW,
               "event": "schedule", "status": "completed", "conclusion": "success",
               "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO}}
        artifact = {"id": 34, "name": f"minga-test-ebin-{SOURCE}", "expired": False,
                    "digest": "sha256:" + "a" * 64,
                    "workflow_run": {"id": 12, "head_branch": "main", "head_sha": SOURCE}}
        cases = [({}, {}, True), ({"event": "pull_request"}, {}, False),
                 ({"conclusion": "failure"}, {}, False), ({"head_sha": "2" * 40}, {}, False),
                 ({"head_repository": {"full_name": "fork/minga"}}, {}, False),
                 ({}, {"expired": True}, False), ({}, {"digest": None}, False),
                 ({}, {"workflow_run": {**artifact["workflow_run"], "id": 56}}, False)]
        for run_patch, artifact_patch, accepted in cases:
            with self.subTest(run=run_patch, artifact=artifact_patch):
                current = {**artifact, **artifact_patch}
                def response(path):
                    if "/artifacts?" in path:
                        return {"artifacts": [current]}
                    return {**run, **run_patch}

                with patch.object(beam, "api", side_effect=response):
                    self.assertEqual(list(beam.main_artifacts(REPO, SOURCE)), [(current, 12)] if accepted else [])

    def test_newer_no_op_runs_do_not_hide_an_existing_qualified_archive(self):
        main = {"head_branch": "main", "head_sha": SOURCE, "path": beam.WORKFLOW,
                "event": "schedule", "status": "completed", "conclusion": "success",
                "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO}}
        artifact = {"id": 34, "name": f"minga-test-ebin-{SOURCE}", "expired": False,
                    "digest": "sha256:" + "a" * 64,
                    "workflow_run": {"id": 12, "head_branch": "main", "head_sha": SOURCE}}

        def response(path):
            if "/workflows/" in path:
                return {"workflow_runs": [{**main, "id": n} for n in range(17, 12, -1)]}
            if path.endswith("/runs/12"):
                return {**main, "id": 12}
            if f"/actions/artifacts?name={artifact['name']}&" in path:
                return {"artifacts": [artifact]}
            return {"artifacts": []}

        with patch.object(beam, "api", side_effect=response):
            self.assertEqual(list(beam.main_artifacts(REPO, SOURCE)), [(artifact, 12)])

    def test_only_intact_archive_with_the_expected_build_identity_is_installed(self):
        identity = {"source": SOURCE, "checkout": "/home/runner/work/minga/minga", "image_version": "1"}
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr(beam.ARCHIVE, b"compiled payload")
            archive.writestr(beam.IDENTITY, json.dumps(identity))
        payload = data.getvalue()
        digest = "sha256:" + hashlib.sha256(payload).hexdigest()
        with tempfile.TemporaryDirectory() as scratch:
            output = Path(scratch) / beam.ARCHIVE
            cases = [(digest, {**identity, "image_version": "2"}, "different compiler or workspace"),
                     ("sha256:" + "a" * 64, identity, "artifact digest"), (digest, identity, None)]
            for expected_digest, expected_identity, message in cases:
                with self.subTest(message=message), patch.object(beam.subprocess, "run", side_effect=lambda *_, stdout, **__: stdout.write(payload)):
                    artifact = {"id": 34, "digest": expected_digest}
                    if message:
                        with self.assertRaisesRegex(ValueError, message):
                            beam.download(REPO, artifact, expected_identity, output)
                        self.assertFalse(output.exists())
                    else:
                        beam.download(REPO, artifact, expected_identity, output)
                        self.assertEqual(output.read_bytes(), b"compiled payload")


if __name__ == "__main__":
    unittest.main()
