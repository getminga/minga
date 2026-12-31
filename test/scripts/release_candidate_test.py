"""Consumer fixtures for immutable bytes, not package/runtime qualification.

Run: python3 -m unittest discover -s test/scripts -p release_candidate_test.py
"""

import hashlib
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from io import StringIO
from pathlib import Path
from textwrap import dedent

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/release_candidate.py"
SPEC = importlib.util.spec_from_file_location("release_candidate", SCRIPT)
candidate = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(candidate)


class ReleaseCandidateTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.downloads = self.root / "downloads"
        self.downloads.mkdir()
        now = datetime.now(timezone.utc)
        self.context = {
            "repository": "getminga/minga", "source_sha": "a" * 40,
            "version": "0.1.0", "workflow_path": ".github/workflows/release.yml",
            "workflow_sha": "b" * 40, "run_id": 123, "run_attempt": 2,
            "run_started_at": (now - timedelta(minutes=1)).isoformat(),
        }
        self.created = now.isoformat()
        self.expires = (now + timedelta(days=7)).isoformat()
        self.source_tool_versions = self.root / "source.tool-versions"
        self.prepare_candidate("29.1.3")

    def write_source_pins(self, otp_version):
        self.source_tool_versions.write_text(
            f"erlang {otp_version}\nelixir 1.20.5-otp-29\n"
        )

    def prepare_candidate(self, otp_version, runtime=None, *, help_inventory_sha256=None):
        self.write_source_pins(otp_version)
        if runtime is not None:
            (self.root / "source.runtime-pins.json").write_text(json.dumps(runtime))
        self.metadata = []
        self.entries = {}
        self.builds = {}
        # Build facts cover the historical Intel payload too; only current payloads are uploaded.
        for filename, target in candidate.INTEL_PAYLOADS.items():
            tools = {"elixir": "1.20.5-otp-29", "otp": otp_version}
            ids = ["package-contents", "native-architecture", "package-boot"]
            if filename == "Minga.dmg":
                ids += ["signature", "notarization", "stapling"]
                if runtime is None:
                    tools["xcode"] = "26.3"
                else:
                    xcode = runtime["macos_build_environment"]
                    tools["xcode"] = f"Xcode {xcode['xcode_version']}\nBuild version {xcode['xcode_build']}"
            else:
                ids.append("package-runtime-abi")
                python, erts = ("3.14.10", "17.1.2") if runtime is None else (runtime["build_python_version"], runtime["otp"]["erts_version"])
                tools.update(python=python, erts=erts, host_erts_arch=target["arch"] + "-fixture",
                             erts_source={"version": 2, "kind": "local-source-build", **target,
                                          "otp_version": tools["otp"], "erts_version": erts})
            build = {
                "schema_version": 1, "context": dict(self.context),
                "filename": filename, "target": target, "toolchains": tools,
                "evidence": [{"id": identity, "result": "passed"} for identity in ids],
            }
            if help_inventory_sha256 is not None:
                build["evidence"][0]["help_inventory_sha256"] = help_inventory_sha256
            self.builds[filename] = build
            entries = [(filename, ("fixture final bytes: " + filename).encode()), (filename + ".build.json", json.dumps(build).encode())]
            if filename in candidate.PAYLOADS:
                self.add_artifact(filename, entries)
            else:
                self.entries[filename] = entries
        self.call("checksums", "--output", str(self.root / "SHA256SUMS.txt"), success=True)
        self.add_artifact("checksums", [("SHA256SUMS.txt", (self.root / "SHA256SUMS.txt").read_bytes())])
        self.call("create", "--output", str(self.root / "manifest.json"), success=True)
        self.install_manifest((self.root / "manifest.json").read_bytes())

    def install_manifest(self, data):
        self.manifest = json.loads(data)
        self.add_artifact("manifest", [("manifest.json", data)])
        self.handle_id = self.metadata[-1]["id"]
        self.handle_sha = hashlib.sha256(data).hexdigest()

    def add_artifact(self, label, entries):
        artifact = {
            "id": len(self.metadata) + 100,
            "name": candidate.artifact_name(self.context, label),
            "expired": False, "expires_at": self.expires, "created_at": self.created,
            "workflow_run": {"id": self.context["run_id"], "head_sha": self.context["workflow_sha"]},
        }
        self.metadata.append(artifact)
        self.entries[label] = entries
        self.rezip(label)

    def artifact(self, label):
        return next(item for item in self.metadata if item["name"] == candidate.artifact_name(self.context, label))

    def rezip(self, label):
        artifact = self.artifact(label)
        path = self.downloads / f'{artifact["id"]}.zip'
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", UserWarning)
            with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                for name, data in self.entries[label]:
                    archive.writestr(name, data)
        artifact["digest"] = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()

    def call(self, command, *arguments, success=False, cli=False):
        (self.root / "context.json").write_text(json.dumps(self.context))
        (self.root / "artifacts.json").write_text(json.dumps(self.metadata))
        argv = [
            command,
            "--context", str(self.root / "context.json"),
            "--artifacts", str(self.root / "artifacts.json"),
            "--source-tool-versions", str(self.source_tool_versions),
            "--downloads", str(self.downloads), *arguments,
        ]
        runtime = self.root / "source.runtime-pins.json"
        if runtime.exists():
            argv.extend(("--source-runtime-pins", str(runtime)))
        if cli:
            result = subprocess.run([sys.executable, str(SCRIPT), *argv], capture_output=True, text=True, timeout=10)
        else:
            out, err = StringIO(), StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                status = candidate.main(argv)
            result = subprocess.CompletedProcess(argv, status, out.getvalue(), err.getvalue())
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def verify(self, success=False, cli=False):
        return self.call("verify", "--manifest-artifact-id", str(self.handle_id),
                         "--manifest-sha256", self.handle_sha,
                         "--receipt", str(self.root / "receipt.json"), success=success, cli=cli)

    def reject(self, message):
        # Stale successful output must not survive any rejected invocation.
        (self.root / "receipt.json").write_text('{"result":"verified"}')
        result = self.verify()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertFalse((self.root / "receipt.json").exists())

    def replace_manifest(self):
        data = json.dumps(self.manifest).encode()
        self.entries["manifest"] = [("manifest.json", data)]
        self.rezip("manifest")
        self.handle_sha = hashlib.sha256(data).hexdigest()

    def replace_build(self, filename):
        self.entries[filename][1] = (filename + ".build.json", json.dumps(self.builds[filename]).encode())
        self.rezip(filename)

    def test_qualified_rolling_candidate_binds_separate_workflow_source_and_ci_attempt(self):
        schema = candidate.QUALIFIED_ROLLING_MANIFEST_VERSION
        manifest = self.prepare_rolling(candidate.MANIFEST_PAYLOADS[schema], schema)
        self.install_manifest(json.dumps(manifest).encode())
        self.assertNotEqual(self.context["source_sha"], self.context["workflow_sha"])
        self.verify(success=True)
        self.assertEqual(self.manifest["schema_version"], schema)

        self.builds["Minga.dmg"]["toolchains"]["xcode"] = "Xcode 26.2\nBuild version 17D123"
        self.replace_build("Minga.dmg")
        self.reject("wrong source Xcode pin")
        self.builds["Minga.dmg"]["toolchains"]["xcode"] = "Xcode 26.2\nBuild version 17C529"
        self.replace_build("Minga.dmg")

        self.context["coverage"] = {"run_id": 877, "run_attempt": 4}
        self.reject("wrong build provenance")

    def test_complete_round_trip_emits_exact_handle_and_received_byte_hashes(self):
        expected_inventory = hashlib.sha256(b"independent input inventory").hexdigest()
        self.prepare_candidate("29.1.3", help_inventory_sha256=expected_inventory)
        self.verify(success=True, cli=True)
        receipt = json.loads((self.root / "receipt.json").read_text())
        self.assertEqual(receipt["handle"], {"manifest_artifact_id": self.handle_id, "manifest_sha256": self.handle_sha})
        self.assertEqual(len(receipt["payloads"]), 4)
        self.assertEqual(self.manifest["schema_version"], 5)
        self.assertEqual([item["filename"] for item in receipt["payloads"]], [
            "Minga.dmg", "minga_macos_aarch64.tar.gz",
            "minga_linux_x86_64.tar.gz", "minga_linux_aarch64.tar.gz",
        ])
        for payload in receipt["payloads"]:
            actual = self.entries[payload["filename"]][0][1]
            self.assertEqual(payload["size"], len(actual))
            self.assertEqual(payload["sha256"], hashlib.sha256(actual).hexdigest())
        build = next(row["build"] for row in self.manifest["payloads"] if row["filename"] == "minga_linux_x86_64.tar.gz")
        contents = next(item for item in build["evidence"] if item["id"] == "package-contents")
        self.assertEqual(contents["help_inventory_sha256"], expected_inventory)
        self.assertNotIn("handle", self.manifest)
        self.assertLess((self.root / "receipt.json").stat().st_size, 8192)

    def test_manual_candidate_requires_the_source_runtime_pins(self):
        runtime = {
            "build_python_version": "3.14.11",
            "otp": {"version": "29.2.1", "erts_version": "17.1.4"},
            "macos_build_environment": {"xcode_version": "27.1", "xcode_build": "27A9275"},
        }
        self.prepare_candidate("29.2.1", runtime=runtime)
        self.verify(success=True)
        self.assertEqual(self.manifest["schema_version"], 5)

        label = "minga_linux_x86_64.tar.gz"
        tools = self.builds[label]["toolchains"]
        tools.update(python="3.14.10", erts="17.1.2")
        tools["erts_source"]["erts_version"] = "17.1.2"
        self.replace_build(label)
        self.reject("wrong Python or ERTS pin")

        (self.root / "source.runtime-pins.json").unlink()
        self.reject("missing exact source runtime pins")

    def prepare_rolling(self, names, schema):
        """Upload rolling payloads and the checksums a producer of that schema writes."""
        self.context.update(channel="homebrew", version="0.1.0-dev.10")
        if schema == candidate.QUALIFIED_ROLLING_MANIFEST_VERSION:
            self.context["coverage"] = {"run_id": 877, "run_attempt": 3}
            runtime_pins = {
                "build_python_version": "3.14.9",
                "otp": {"version": "29.1.3", "erts_version": "17.1.1"},
                "macos_build_environment": {"xcode_version": "26.2", "xcode_build": "17C529"},
            }
            runtime = self.root / "source.runtime-pins.json"
            runtime.write_text(json.dumps(runtime_pins))
            self.builds["Minga.dmg"]["toolchains"]["xcode"] = "Xcode 26.2\nBuild version 17C529"
            for name in set(names) - {"Minga.dmg"}:
                tools = self.builds[name]["toolchains"]
                tools.update(python="3.14.9", erts="17.1.1")
                tools["erts_source"]["erts_version"] = "17.1.1"
        else:
            self.context["source_sha"] = self.context["workflow_sha"]
        self.metadata.clear()
        for name in names:
            self.builds[name]["context"] = dict(self.context)
            self.add_artifact(name, [self.entries[name][0], (name + ".build.json", json.dumps(self.builds[name]).encode())])
        artifacts = dict(zip(names, self.metadata))
        runtime = self.root / "source.runtime-pins.json" if "coverage" in self.context else None
        pins = candidate.read_source_pins(self.context, self.source_tool_versions, runtime)
        checksums = candidate.checksum_bytes(candidate.payload_descriptors(self.context, artifacts, self.downloads, schema, pins))
        self.add_artifact("checksums", [("SHA256SUMS.txt", checksums)])
        artifacts["checksums"] = self.metadata[-1]
        return candidate.candidate_manifest(self.context, artifacts, self.downloads, schema, pins)

    def test_rolling_round_trip_carries_linux_and_cannot_substitute_a_stable_inventory(self):
        names = ("Minga.dmg", "minga_macos_aarch64.tar.gz", "minga_linux_x86_64.tar.gz", "minga_linux_aarch64.tar.gz")
        self.prepare_rolling(names, candidate.ROLLING_MANIFEST_VERSION)
        self.call("create", "--output", str(self.root / "manifest.json"), success=True)
        self.install_manifest((self.root / "manifest.json").read_bytes())
        self.verify(success=True)
        self.assertEqual(self.manifest["schema_version"], 4)
        self.assertEqual([item["filename"] for item in self.manifest["payloads"]], list(names))
        # Rolling and stable inventories share file names; each build's facts bind the rolling context.
        del self.context["channel"]
        self.reject("wrong build provenance")

    def test_rolling_creation_requires_the_linux_payloads(self):
        self.prepare_rolling(("Minga.dmg", "minga_macos_aarch64.tar.gz"), candidate.HOMEBREW_MANIFEST_VERSION)
        for command in ("checksums", "create"):
            with self.subTest(command=command):
                result = self.call(command, "--output", str(self.root / f"{command}.out"))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("missing, duplicate or unexpected artifacts", result.stderr)

    def test_apple_silicon_only_rolling_manifests_still_verify(self):
        manifest = self.prepare_rolling(("Minga.dmg", "minga_macos_aarch64.tar.gz"), candidate.HOMEBREW_MANIFEST_VERSION)
        self.install_manifest(json.dumps(manifest).encode())
        self.verify(success=True)
        self.assertEqual(self.manifest["schema_version"], 3)

    def test_unexpired_candidates_use_their_source_generation_pins(self):
        self.verify(success=True)
        self.write_source_pins("29.1.2")
        self.reject("wrong pinned toolchain")

        self.context["source_sha"] = "c" * 40
        self.prepare_candidate("29.1.2")
        self.verify(success=True)
        self.write_source_pins("29.1.3")
        self.reject("wrong pinned toolchain")

    def test_partial_or_ambiguous_source_pins_cannot_verify(self):
        original = self.source_tool_versions.read_text()
        self.source_tool_versions.write_text(original.replace("erlang 29.1.3\n", ""))
        self.reject("missing source toolchain pins")
        self.source_tool_versions.write_text(original + "erlang 29.1.2\n")
        self.reject("invalid or duplicate source toolchain pin")

    def test_verifies_historical_intel_inventory_without_creating_one(self):
        self.metadata.clear()
        names = list(candidate.INTEL_PAYLOADS)
        for name in names:
            self.add_artifact(name, self.entries[name])
        artifacts = dict(zip(names, self.metadata))
        pins = candidate.read_toolchains(self.source_tool_versions)
        schema = candidate.INTEL_MANIFEST_VERSION
        checksums = candidate.checksum_bytes(candidate.payload_descriptors(self.context, artifacts, self.downloads, schema, pins))
        self.add_artifact("checksums", [("SHA256SUMS.txt", checksums)])
        artifacts["checksums"] = self.metadata[-1]
        self.install_manifest(json.dumps(candidate.candidate_manifest(self.context, artifacts, self.downloads, schema, pins)).encode())
        self.verify(success=True)
        self.assertEqual(self.manifest["schema_version"], 2)
        self.assertIn("minga_macos_x86_64.tar.gz", [item["filename"] for item in self.manifest["payloads"]])
        for command in ("checksums", "create"):
            with self.subTest(command=command):
                result = self.call(command, "--output", str(self.root / f"{command}.out"))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("missing, duplicate or unexpected artifacts", result.stderr)

    def test_verifies_historical_wrapper_manifest_without_creating_one(self):
        # Reproduce the previous on-wire manifest and checksum order independently
        # of today's creator or its supported-inventory map.
        self.metadata.clear()
        descriptors = []
        for filename in ("Minga.dmg", "minga_macos_aarch64", "minga_macos_x86_64",
                         "minga_linux_x86_64", "minga_linux_aarch64"):
            native_name = filename if filename == "Minga.dmg" else filename + ".tar.gz"
            build = dict(self.builds[native_name], filename=filename)
            build["toolchains"] = {"elixir": "1.20.5-otp-29", "otp": "29.1.2",
                                   "go": "1.26.4", "native_zig": "0.16.0"}
            if native_name == filename:
                build["toolchains"]["xcode"] = "26.3"
            else:
                build["toolchains"]["wrapper_zig"] = "0.16.0"
                build["evidence"] = build["evidence"][:-1]
            payload = filename.encode()
            facts = json.dumps(build).encode()
            build_name = filename + ".build.json"
            self.add_artifact(filename, [(filename, payload), (build_name, facts)])
            descriptors.append({
                "filename": filename, "size": len(payload), "sha256": hashlib.sha256(payload).hexdigest(),
                "target": build["target"], "artifact": candidate.artifact_ref(self.metadata[-1]),
                "build": {"filename": build_name, "size": len(facts), "sha256": hashlib.sha256(facts).hexdigest(),
                          "toolchains": build["toolchains"], "evidence": build["evidence"]},
            })
        checksums = "".join(f'{row["sha256"]}  {row["filename"]}\n' for row in descriptors).encode()
        self.add_artifact("checksums", [("SHA256SUMS.txt", checksums)])
        result = self.call("create", "--output", str(self.root / "legacy.json"))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing, duplicate or unexpected artifacts", result.stderr)
        manifest = {
            "schema_version": 1, "context": self.context, "payloads": descriptors,
            "checksums": {"filename": "SHA256SUMS.txt", "size": len(checksums),
                          "sha256": hashlib.sha256(checksums).hexdigest(),
                          "artifact": candidate.artifact_ref(self.metadata[-1])},
        }
        self.install_manifest(json.dumps(manifest).encode())
        self.verify(success=True)
        receipt = json.loads((self.root / "receipt.json").read_text())
        self.assertEqual([row["filename"] for row in receipt["payloads"]], [row["filename"] for row in descriptors])
        self.manifest["schema_version"] = 2
        self.replace_manifest()
        self.reject("manifest inventory")

    def test_mixed_package_generations_fail_before_reading_payloads(self):
        artifact = self.artifact("minga_linux_x86_64.tar.gz")
        artifact["name"] = artifact["name"].removesuffix(".tar.gz")
        self.reject("artifact inventory")

    def test_native_build_must_prove_source_runtime_and_package_abi(self):
        label = "minga_linux_x86_64.tar.gz"
        build = self.builds[label]
        tools = build["toolchains"]
        receipt = tools.pop("erts_source")
        self.replace_build(label)
        self.reject("source-runtime receipt")
        tools["erts_source"] = receipt
        tools["wrapper_zig"] = "0.16.0"
        self.replace_build(label)
        self.reject("unexpected wrapper toolchain")
        del tools["wrapper_zig"]
        build["evidence"].pop()
        self.replace_build(label)
        self.reject("missing required validation evidence")

    def test_hashes_actual_raw_transport_not_api_digest_echo(self):
        path = self.downloads / f'{self.metadata[0]["id"]}.zip'
        path.write_bytes(path.read_bytes() + b"changed transport")
        self.reject("transport digest mismatch")

    def test_changed_payload_even_with_valid_new_transport_fails(self):
        label = "minga_linux_aarch64.tar.gz"
        self.entries[label][0] = (label, b"different final bytes")
        self.rezip(label)
        self.reject("payload hash mismatch")

    def test_external_manifest_hash_is_not_manifest_self_assertion(self):
        self.handle_sha = "f" * 64
        self.reject("external manifest-file hash mismatch")

    def test_external_manifest_id_cannot_select_name_substitute(self):
        self.handle_id += 1
        self.reject("external manifest artifact ID")

    def test_missing_deleted_artifact_fails(self):
        self.metadata.pop(0)
        self.reject("missing, duplicate or unexpected artifacts")

    def test_missing_download_fails_instead_of_rebuilding(self):
        (self.downloads / f'{self.metadata[0]["id"]}.zip').unlink()
        self.reject("missing raw ZIP")

    def test_expired_status_fails(self):
        self.metadata[0]["expired"] = True
        self.reject("expired")

    def test_expiry_timestamp_fails_even_if_status_is_false(self):
        self.metadata[0]["expires_at"] = "2000-01-01T00:00:00Z"
        self.reject("expired")

    def test_duplicate_artifact_id_fails(self):
        self.metadata[1]["id"] = self.metadata[0]["id"]
        self.reject("duplicate artifact ID")

    def test_duplicate_artifact_name_fails(self):
        self.metadata[1]["name"] = self.metadata[0]["name"]
        self.reject("duplicate artifact name")

    def test_unexpected_artifact_fails(self):
        self.add_artifact("surprise", [("surprise", b"not a candidate")])
        # The extra artifact gives the historical Intel inventory's count, so names decide.
        self.reject("wrong generation or artifact inventory")

    def test_mixed_attempt_name_fails(self):
        self.metadata[0]["name"] = self.metadata[0]["name"].replace("-123-2-", "-123-1-")
        self.reject("wrong generation")

    def test_old_attempt_cannot_be_relabelled_with_new_name(self):
        self.metadata[0]["created_at"] = "2000-01-01T00:00:00Z"
        self.reject("older attempt")

    def test_wrong_api_run_and_workflow_provenance_fail(self):
        for field, wrong in (("id", 999), ("head_sha", "c" * 40)):
            with self.subTest(field=field):
                run = self.metadata[0]["workflow_run"]
                original = run[field]
                run[field] = wrong
                self.reject("run/workflow provenance")
                run[field] = original

    def test_independently_pinned_source_repository_version_cannot_be_overridden(self):
        for field, wrong in (("repository", "someone/else"), ("source_sha", "d" * 40), ("version", "0.2.0")):
            with self.subTest(field=field):
                original = self.context[field]
                self.context[field] = wrong
                self.reject("build provenance/generation")
                self.context[field] = original

    def test_manifest_inventory_hashes_and_evidence_are_compared_to_received_bytes(self):
        for mutation in ("missing", "duplicate", "unexpected", "hash", "evidence", "help-digest"):
            with self.subTest(mutation=mutation):
                original = json.loads(json.dumps(self.manifest))
                if mutation == "missing":
                    self.manifest["payloads"].pop()
                elif mutation == "duplicate":
                    self.manifest["payloads"].append(self.manifest["payloads"][0])
                elif mutation == "unexpected":
                    self.manifest["unexpected"] = "not accepted"
                elif mutation == "hash":
                    self.manifest["payloads"][0]["sha256"] = "0" * 64
                elif mutation == "help-digest":
                    self.manifest["payloads"][0]["build"]["evidence"][0]["help_inventory_sha256"] = "0" * 64
                else:
                    self.manifest["payloads"][0]["build"]["evidence"][0]["id"] = "invented-check"
                self.replace_manifest()
                self.reject("manifest inventory")
                self.manifest = original

    def test_help_inventory_digest_must_be_bound_to_passing_package_contents(self):
        label = "minga_linux_x86_64.tar.gz"
        evidence = self.builds[label]["evidence"]
        evidence[0]["help_inventory_sha256"] = "not a SHA-256"
        self.replace_build(label)
        self.reject("invalid externally verified Help inventory digest")

        del evidence[0]["help_inventory_sha256"]
        evidence[1]["help_inventory_sha256"] = "0" * 64
        self.replace_build(label)
        self.reject("invalid externally verified Help inventory digest")

    def test_checksum_inventory_is_exact(self):
        self.entries["checksums"][0] = ("SHA256SUMS.txt", self.entries["checksums"][0][1] + b"0  unexpected\n")
        self.rezip("checksums")
        self.reject("checksum inventory")

    def test_missing_native_architecture_evidence_fails(self):
        label = "minga_linux_x86_64.tar.gz"
        self.builds[label]["evidence"] = [{"id": "package-contents", "result": "passed"}]
        self.replace_build(label)
        self.reject("missing required validation evidence")

    def test_failed_or_duplicate_evidence_is_not_ready(self):
        label = "Minga.dmg"
        self.builds[label]["evidence"][0]["result"] = "failed"
        self.replace_build(label)
        self.reject("failed validation evidence")
        self.builds[label]["evidence"][0]["result"] = "passed"
        self.builds[label]["evidence"].append(self.builds[label]["evidence"][0])
        self.replace_build(label)
        self.reject("duplicate or failed")

    def test_toolchain_and_target_facts_are_required(self):
        label = "minga_linux_x86_64.tar.gz"
        self.builds[label]["toolchains"]["otp"] = "29.1.2"
        self.replace_build(label)
        self.reject("wrong pinned toolchain")
        self.builds[label]["toolchains"]["otp"] = "29.1.3"
        self.builds[label]["target"] = {"os": "linux", "arch": "aarch64"}
        self.replace_build(label)
        self.reject("wrong build target")

    def test_archive_inventory_rejects_missing_duplicate_and_unexpected_members(self):
        label = "minga_linux_aarch64.tar.gz"
        original = list(self.entries[label])
        cases = [original[:1], [original[0], original[0]], original + [("secret", b"not allowed")]]
        for entries in cases:
            with self.subTest(entries=[name for name, _ in entries]):
                self.entries[label] = entries
                self.rezip(label)
                self.reject("ZIP entr")

    def test_archive_traversal_absolute_and_backslash_paths_never_write(self):
        label = "minga_linux_x86_64.tar.gz"
        for name in ("../escape", "/tmp/escape", "dir/../" + label, "dir\\" + label):
            with self.subTest(name=name):
                self.entries[label][0] = (name, b"must never be written")
                self.rezip(label)
                self.reject("unsafe or unexpected ZIP path")
                self.assertFalse((self.root / "escape").exists())

    def test_symlink_and_special_file_are_rejected_before_content_read(self):
        label = "minga_linux_x86_64.tar.gz"
        for mode in (stat.S_IFLNK | 0o777, stat.S_IFIFO | 0o600, stat.S_IFDIR | 0o755):
            with self.subTest(mode=mode):
                entry = zipfile.ZipInfo(label)
                entry.create_system = 3
                entry.external_attr = mode << 16
                self.entries[label][0] = (entry, b"../escape")
                self.rezip(label)
                self.reject("non-regular ZIP entry")

    def test_invalid_zip_with_matching_transport_digest_fails(self):
        artifact = self.metadata[0]
        path = self.downloads / f'{artifact["id"]}.zip'
        path.write_bytes(b"not a ZIP")
        artifact["digest"] = "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()
        self.reject("not a zip file")

    def test_duplicate_manifest_json_key_is_not_last_value_wins(self):
        data = b'{"schema_version":1,"schema_version":1}'
        self.entries["manifest"] = [("manifest.json", data)]
        self.rezip("manifest")
        self.handle_sha = hashlib.sha256(data).hexdigest()
        self.reject("duplicate JSON key")

    def test_missing_transport_digest_is_not_warning_only(self):
        self.metadata[0].pop("digest")
        self.reject("missing SHA256 transport digest")

    def test_manifest_numbers_cannot_be_replaced_with_json_booleans(self):
        self.manifest["schema_version"] = True
        self.replace_manifest()
        self.reject("manifest inventory")

    def test_build_from_a_different_attempt_cannot_be_combined(self):
        label = "minga_linux_aarch64.tar.gz"
        self.builds[label]["context"]["run_attempt"] = 1
        self.replace_build(label)
        self.reject("build provenance/generation")

    def select(self, metadata):
        (self.root / "context.json").write_text(json.dumps(self.context))
        (self.root / "run-artifacts.json").write_text(json.dumps(metadata))
        output = self.root / "selected.json"
        status = candidate.main(["select", "--context", str(self.root / "context.json"),
                                 "--artifacts", str(self.root / "run-artifacts.json"), "--output", str(output)])
        self.assertEqual(status, 0)
        return json.loads(output.read_text())

    def test_partial_rerun_finalizes_payloads_from_both_attempts(self):
        # The macOS job repeated later in the same generation; a stale copy, an earlier finalize and other artifacts are still listed.
        payloads = [self.artifact(label) for label in candidate.PAYLOADS]
        rerun = self.artifact("Minga.dmg")
        rerun["created_at"] = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
        # Real artifact IDs are not chronological, so the stale copy has the higher one.
        stale = {**rerun, "id": 999, "created_at": self.created, "digest": "sha256:" + "0" * 64}
        other_attempt = {**rerun, "id": 900, "name": rerun["name"].replace("-123-2-", "-123-3-")}
        unrelated = {**rerun, "id": 901, "name": "linux-gtk-123-2-amd64"}
        selected = self.select([stale, other_attempt, unrelated, *self.metadata])
        self.assertEqual({item["id"] for item in selected}, {item["id"] for item in payloads})
        self.metadata = selected
        self.call("checksums", "--output", str(self.root / "again.txt"), success=True)
        self.assertEqual((self.root / "again.txt").read_bytes(), (self.root / "SHA256SUMS.txt").read_bytes())

    def test_selection_keeps_missing_and_unexpected_payloads_fatal(self):
        complete = list(self.metadata)
        for change in ("missing", "unexpected"):
            with self.subTest(change=change):
                listing = complete[1:] if change == "missing" else [
                    *complete, {**complete[0], "id": 999, "name": candidate.artifact_name(self.context, "surprise")}]
                self.metadata = self.select(listing)
                result = self.call("checksums", "--output", str(self.root / "again.txt"))
                self.assertIn("missing, duplicate or unexpected artifacts", result.stderr)

    def test_same_named_artifacts_created_together_are_ambiguous(self):
        with self.assertRaisesRegex(candidate.CandidateError, "ambiguous"):
            candidate.select_artifacts([self.metadata[0], {**self.metadata[0], "id": 999}], self.context)

    def test_gtk_selection_takes_the_newest_upload_per_architecture(self):
        def gtk(identity, arch, created):
            return {"id": identity, "name": f"linux-gtk-123-2-{arch}", "created_at": created, "expired": False}

        amd64 = gtk(5, "amd64", "2026-12-23T03:52:00Z")
        arm64 = gtk(7, "arm64", "2026-12-23T02:57:00Z")
        stale = gtk(9, "amd64", "2026-12-23T02:56:00Z")
        self.assertEqual({item["id"] for item in candidate.select_gtk_artifacts([stale, amd64, arm64, *self.metadata], self.context)}, {5, 7})
        with self.assertRaisesRegex(candidate.CandidateError, "missing GTK"):
            candidate.select_gtk_artifacts([amd64], self.context)

    def test_generation_is_judged_by_its_newest_attempt(self):
        def attempt(conclusion, validated="original", status="completed"):
            return {"status": status, "conclusion": conclusion}, [{"name": candidate.VALIDATION_JOB, "started_at": validated}]

        success, failure = attempt("success"), attempt("failure")
        running = attempt(None, status="in_progress")
        for attempts, expected in (
            ([success], True), ([failure], False), ([failure, success], True), ([success, failure], False), ([success, running], False),
            ([success, attempt("failure", "revalidated")], True), ([failure, attempt("success", "revalidated")], False),
        ):
            with self.subTest(attempts=attempts):
                self.assertEqual(candidate.generation_succeeded(attempts), expected)
        with self.assertRaises(candidate.CandidateError):
            candidate.generation_succeeded([success, ({"status": "queued", "conclusion": None}, [])])

    def test_workflow_names_artifacts_by_the_inherited_generation(self):
        workflow = (SCRIPT.parents[1] / ".github/workflows/release.yml").read_text()
        self.assertIn(f"name: {candidate.VALIDATION_JOB}\n", workflow)
        # Only failure diagnostics are per attempt; nothing downstream reads them.
        current_attempt = [line.strip() for line in workflow.splitlines() if "${{ github.run_attempt }}" in line]
        self.assertEqual(current_attempt, ["name: diagnostic-only-${{ github.run_id }}-${{ github.run_attempt }}-${{ matrix.filename }}"])

    def test_workflow_checks_help_in_all_packaged_runtimes_when_selected_source_ships_it(self):
        workflow = (SCRIPT.parents[1] / ".github/workflows/release.yml").read_text()
        gate = re.search(
            r'^          if \[ -f "\$GITHUB_WORKSPACE/source/lib/minga/help/reference/builder\.ex" \]; then\n.*?^          fi$',
            workflow, re.MULTILINE | re.DOTALL,
        )
        self.assertIsNotNone(gate)

        env_file = self.root / "github-env"
        env = {**os.environ, "GITHUB_WORKSPACE": str(self.root), "GITHUB_ENV": str(env_file)}
        subprocess.run(["bash", "-euo", "pipefail", "-c", dedent(gate[0])], env=env, check=True)
        self.assertFalse(env_file.exists())

        marker = self.root / "source/lib/minga/help/reference/builder.ex"
        marker.parent.mkdir(parents=True)
        marker.touch()
        subprocess.run(["bash", "-euo", "pipefail", "-c", dedent(gate[0])], env=env, check=True)
        probe = env_file.read_text()
        self.assertIn("Minga.Help.Reference.load()", probe)
        self.assertIn('%{"kind" => "macro", "id" => "Minga.Config.command/3"}', probe)
        self.assertIn('{:ok, content} = Minga.Help.Reference.lookup(reference, "Minga.API.content/1")', probe)
        self.assertIn('{:ok, ^content} = Minga.Help.Reference.lookup(reference, "Minga.API.content/0")', probe)

        standalone = '"$package/bin/minga" eval '
        bundle = '"$app/Contents/Resources/release/bin/minga_macos" eval '
        lines = [line.strip() for line in workflow.splitlines() if line.strip().startswith((standalone, bundle))]
        self.assertEqual([line.split(" eval ")[0] for line in lines], [standalone.split(" eval ")[0]] * 2 + [bundle.split(" eval ")[0]])
        for line in lines:
            self.assertIn('"${HELP_REFERENCE_PROBE:-}"', line)
            self.assertIn(":erlang.system_info(:version)", line)
            self.assertIn(":crypto.hash(:sha256,", line)
            self.assertIn("Exqlite.Sqlite3.close(db)", line)

    def test_oversized_manifest_fails_before_materializing_metadata(self):
        data = b" " * (candidate.MAX_JSON + 1)
        self.entries["manifest"] = [("manifest.json", data)]
        self.rezip("manifest")
        self.handle_sha = hashlib.sha256(data).hexdigest()
        self.reject("oversized metadata member")


if __name__ == "__main__":
    unittest.main()
