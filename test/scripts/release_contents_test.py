#!/usr/bin/env python3
"""Behavioral checks of the packaged-resource and architecture consumer."""

import base64
from contextlib import redirect_stderr, redirect_stdout
import gzip
from io import StringIO
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/check-release-contents"
CHECKER = runpy.run_path(str(SCRIPT))
CHECK = CHECKER["main"]
OTP = json.loads(SCRIPT.with_name("release_erts_sources.json").read_text())["otp"]
ERTS = OTP["erts_version"]
BEAM = f"erts-{ERTS}/bin/beam.smp"
NATIVE_HELPERS = (
    "minga-mcp", "minga-parser", "minga-hook-runner", "minga-shell-output-reader",
    "minga-lsp-guard", "minga-run", "minga-atomic-save", "minga-read-file",
    "minga-prepare-image",
)


def header(target):
    os_name, arch = target.split("_", 1)
    if os_name == "linux":
        data = bytearray(64)
        data[:6] = b"\x7fELF\x02\x01"
        struct.pack_into("<H", data, 18, {"x86_64": 62, "aarch64": 183}[arch])
        return data
    cpu = {"x86_64": 0x01000007, "aarch64": 0x0100000C}[arch]
    # One LC_BUILD_VERSION command: platform macOS, minimum 26.0.
    build_version = struct.pack("<IIIIII", 0x32, 24, 1, 26 << 16, 26 << 16, 0)
    return b"\xcf\xfa\xed\xfe" + struct.pack("<IIIIIII", cpu, 0, 2, 1, len(build_version), 0, 0) + build_version


def fat_header(targets, endian=">", wide=False):
    """Build a small universal fixture with real thin slice headers."""
    record_format = endian + ("IIQQII" if wide else "IIIII")
    record_size = struct.calcsize(record_format)
    magic = 0xCAFEBABF if wide else 0xCAFEBABE
    result = bytearray(struct.pack(endian + "II", magic, len(targets)))
    offset = 8 + record_size * len(targets)
    slices = []
    for target in targets:
        contents = header(target)
        cpu, subtype = struct.unpack("<II", contents[4:12])
        fields = (cpu, subtype, offset, len(contents), 2)
        if wide:
            fields += (0,)
        result.extend(struct.pack(record_format, *fields))
        slices.append(contents)
        offset += len(contents)
    return result + b"".join(slices)


def reference_beam(name, code=b"code"):
    atoms = b"Elixir." + name.encode()
    functions = struct.pack(">I", 1) + bytes(20)
    chunks = [
        (b"Code", code), (b"AtU8", atoms), (b"StrT", b""), (b"ImpT", b"imports"),
        (b"ExpT", b"exports"), (b"FunT", functions + b"uniq"), (b"Docs", b"unused"),
    ]
    body = b"BEAM" + b"".join(
        struct.pack(">4sI", tag, len(data)) + data + bytes(-len(data) % 4)
        for tag, data in chunks
    )
    beam = b"FOR1" + struct.pack(">I", len(body)) + body
    digest = hashlib.md5(
        atoms + code + b"importsexports" + functions + bytes(4), usedforsecurity=False
    ).hexdigest()
    return beam, digest


HELP_BEAMS = {
    name: reference_beam(name)
    for name in ("Minga.API", "Minga.Config", "Minga.Extension.Editor", "MingaEditor.Extension.Picker")
}
EXTENSION_EXAMPLES = {
    "Minga.Extension.Editor.command/3": {"declare_command": "# Declare an extension command"},
    "MingaEditor.Extension.Picker.open/3": {"pick_note_file": "# Pick a note file"},
}
SOURCE_TREE = SCRIPT.parents[1]
SDK_VERSION = re.search(r'^  @version "([^"]+)"$', (SOURCE_TREE / "sdk/mix.exs").read_text(), re.M)[1]
HELP_SOURCE_FILES = ("mix.exs", "sdk/mix.exs", "docs/EXTENSION_API.md", "sdk/README.md")
PUBLIC_GUIDE = "guide:minga/extension-api"
PUBLIC_SDK_ONLY_API = "t:Minga.SDK.Policy.mode/0"


def help_reference(version="0.1.0", *, format_version=2):
    callables = {
        "Minga.API.content/1": ["Minga.API.content/0"],
        "Minga.API.cursor/1": ["Minga.API.cursor/0"],
        "Minga.API.message/2": ["Minga.API.message/1"],
        "Minga.API.move_to/3": ["Minga.API.move_to/2"],
        "Minga.API.open/2": ["Minga.API.open/1"],
        "Minga.Config.bind/4": [],
        "Minga.Config.bind/5": [],
        "Minga.Config.command/3": [],
    }
    if format_version == 2:
        callables.update({entry_id: [] for entry_id in EXTENSION_EXAMPLES})
    entries = []
    origins = set()
    for entry_id, aliases in callables.items():
        origin = entry_id.rsplit(".", 1)[0]
        origins.add(origin)
        command = entry_id.endswith(".command/3")
        extension = entry_id in EXTENSION_EXAMPLES
        entry = {
            "id": entry_id, "aliases": aliases, "kind": "macro" if command else "function",
            "origin": origin, "context": "command" if origin == "Minga.API" else "config",
            "signature": [entry_id], "spec": [], "summary": "Fixture", "markdown": "Fixture",
            "search_phrases": [], "examples": {"count_nonblank": "# Example A"} if command else {},
        }
        if extension:
            entry.update(context="extension", examples=EXTENSION_EXAMPLES[entry_id].copy(),
                         prerequisite="Restart Minga to install or change extension code")
        entries.append(entry)
    modules = [{"module": name, "digest": digest}
               for name, (_, digest) in HELP_BEAMS.items() if name in origins]
    return {"format_version": format_version, "app_version": version, "modules": modules, "entries": entries}


def full_help_reference(version="0.1.0"):
    reference = help_reference(version)
    reference.update(format_version=3, sdk_version=SDK_VERSION)
    for entry in reference["entries"]:
        entry["sources"] = ["minga", "minga_sdk"] if entry["context"] == "extension" else ["minga"]
    for entry_id, kind, origin, sources, examples in (
        ("Minga.API.findings/3", "function", "Minga.API", ["minga"],
         {"unfinished_comments": "# Find unfinished comments"}),
        (PUBLIC_GUIDE, "guide", "minga", ["minga"], {}),
        ("guide:minga_sdk/readme", "guide", "minga_sdk", ["minga_sdk"], {}),
        ("Minga.SDK.Policy", "module", "Minga.SDK.Policy", ["minga_sdk"], {}),
        (PUBLIC_SDK_ONLY_API, "type", "Minga.SDK.Policy", ["minga_sdk"], {}),
    ):
        entry = {
            "id": entry_id, "kind": kind, "origin": origin, "sources": sources,
            "aliases": [], "markdown": "Fixture", "examples": examples,
        }
        if kind == "guide":
            entry.update(markdown="", guide_headings=[["fixture"]],
                         guide_body=base64.b64encode(gzip.compress(b"# Fixture\n", mtime=0)).decode())
        reference["entries"].append(entry)
    reference["entries"].sort(key=lambda entry: entry["id"])
    return reference


def help_entry(reference, entry_id):
    return next(entry for entry in reference["entries"] if entry["id"] == entry_id)


def write_help_reference(app, reference):
    contents = reference if isinstance(reference, bytes) else json.dumps(reference).encode()
    priv = app / "priv"
    priv.mkdir(parents=True, exist_ok=True)
    (priv / "help-reference.json").write_bytes(contents)
    (app / "help-reference.sha256").write_bytes(hashlib.sha256(contents).hexdigest().encode() + b"\n")


def write_help_inventory(app, reference, source=SOURCE_TREE, source_files=HELP_SOURCE_FILES):
    write_help_reference(app, reference)
    identities = [{key: row[key] for key in ("id", "kind", "aliases", "sources")} for row in reference["entries"]]
    inventory = {
        "format_version": 3, "app_version": reference["app_version"], "sdk_version": SDK_VERSION,
        "entries": identities, "sha256": (app / "help-reference.sha256").read_text().strip(),
        "source_files": {path: hashlib.sha256((source / path).read_bytes()).hexdigest() for path in source_files},
    }
    contents = json.dumps(inventory).encode()
    (app / "help-reference.inventory.json").write_bytes(contents)
    return hashlib.sha256(contents).hexdigest()


def write_help_fixture(app, version):
    ebin = app / "ebin"
    ebin.mkdir(parents=True, exist_ok=True)
    for name, (beam, _) in HELP_BEAMS.items():
        (ebin / f"Elixir.{name}.beam").write_bytes(beam)
    return write_help_inventory(app, full_help_reference(version))


def write_help_source(source, format_version=3):
    builder = source / "lib/minga/help/reference/builder.ex"
    builder.parent.mkdir(parents=True)
    builder.write_text("fixture\n")
    (source / "lib/minga/help/reference.ex").write_text(f"  @format_version {format_version}\n")
    if format_version == 3:
        for path in HELP_SOURCE_FILES:
            destination = source / path
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes((SOURCE_TREE / path).read_bytes())
    return source


def commit_fixture_source(source, message, *, parent=None):
    subprocess.run(["git", "add", "-f", "."], cwd=source, check=True)
    tree = subprocess.check_output(["git", "write-tree"], cwd=source, text=True).strip()
    ancestry = ("-p", parent) if parent else ()
    return subprocess.check_output(
        ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.test",
         "-c", "commit.gpgsign=false", "commit-tree", tree, *ancestry, "-m", message],
        cwd=source, text=True,
    ).strip()


class ReleaseContentsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.release = self.root / "release"
        self.priv = self.release / "lib/minga-0.1.0/priv"
        self.target = "linux_x86_64"
        self.fixture(self.target)

    def put(self, path, content=b"fixture\n", executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)
        if executable:
            path.chmod(0o755)
        return path

    def fixture(self, target):
        self.put(self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so", header(target))
        self.put(self.release / BEAM, header(target), True)
        self.put(self.release / "bin/minga", b"#!/bin/sh\n", True)
        self.put(self.release / "launchers/minga", b"#!/bin/sh\n", True)
        self.put(self.release / "releases/start_erl.data", f"{ERTS} 0.1.0\n".encode())
        self.put(self.release / "releases/0.1.0/start.boot")
        for name in ("minga-renderer-go", *NATIVE_HELPERS):
            self.put(self.priv / name, header(target), True)
        for name in ("tutor.txt", "tree_sitter/api.h", "tree_sitter/parser.h", "queries/elixir/highlights.scm"):
            self.put(self.priv / name)
        self.help_inventory_sha256 = write_help_fixture(self.priv.parent, "0.1.0")

    @property
    def reference_path(self):
        return self.priv / "help-reference.json"

    @property
    def reference_digest_path(self):
        return self.priv.parent / "help-reference.sha256"

    def help_source(self, format_version=2):
        return write_help_source(self.root / f"reference-v{format_version}-source", format_version)

    def run_checker(self, *args, success=True, cli=False, cwd=None, trust_help=True):
        argv = [str(SCRIPT), str(self.release), "--target", self.target]
        if trust_help:
            argv += ["--help-inventory-sha256", self.help_inventory_sha256]
        argv += list(map(str, args))
        if cli or cwd is not None:
            result = subprocess.run([sys.executable, *argv], capture_output=True, text=True, timeout=10, cwd=cwd)
        else:
            out, err = StringIO(), StringIO()
            with patch.object(sys, "argv", argv), redirect_stdout(out), redirect_stderr(err):
                status = CHECK()
            result = subprocess.CompletedProcess(argv, status, out.getvalue(), err.getvalue())
        if success:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        return result

    def test_rejects_stale_bundled_extension_source(self):
        for name in ("git_porcelain", "git_extended"):
            with self.subTest(name=name):
                leaked = self.put(self.priv / "extensions" / name / "lib/extension.ex")
                rejected = self.run_checker(success=False)
                self.assertIn("Unexpected source in packaged extensions", rejected.stderr)
                leaked.unlink()
                leaked.parent.rmdir()
                leaked.parent.parent.rmdir()

    def test_requires_bundled_sources_only_when_selected_source_ships_them(self):
        old_source = self.root / "older-source"
        self.put(old_source / "extensions/git_porcelain/lib/minga_git_porcelain.ex")
        rejected = self.run_checker("--source-tree", old_source, success=False)
        self.assertIn("Missing bundled extension source: git_porcelain", rejected.stderr)
        self.put(self.priv / "extensions/git_porcelain/lib/minga_git_porcelain.ex")
        self.run_checker("--source-tree", old_source)

    def test_requires_help_reference_only_when_selected_source_ships_it(self):
        self.reference_path.unlink()
        self.reference_digest_path.unlink()
        self.run_checker("--source-tree", self.root / "older-source", cli=True)

        args = ("--source-tree", self.help_source())
        rejected = self.run_checker(*args, success=False, cli=True, trust_help=False)
        self.assertIn("help-reference.json", rejected.stderr)
        write_help_reference(self.priv.parent, help_reference())
        self.run_checker(*args, cli=True, trust_help=False)

        self.reference_digest_path.unlink()
        rejected = self.run_checker(*args, success=False)
        self.assertIn("help-reference.sha256", rejected.stderr)
        self.put(self.reference_digest_path, b"corrupt digest\n")
        rejected = self.run_checker(*args, success=False)
        self.assertIn("Invalid packaged Help reference digest", rejected.stderr)

    def test_refuses_replaced_example_with_the_original_help_reference_digest(self):
        args = ("--source-tree", self.help_source())
        write_help_reference(self.priv.parent, help_reference())
        self.run_checker(*args)
        modified = help_reference()
        help_entry(modified, "Minga.Config.command/3")["examples"]["count_nonblank"] = "# Example B"
        self.put(self.reference_path, json.dumps(modified).encode())
        rejected = self.run_checker(*args, success=False)
        self.assertIn("Packaged Help reference digest mismatch", rejected.stderr)

    def test_refuses_a_matching_reference_and_receipt_from_a_different_code_build(self):
        args = ("--source-tree", self.help_source())
        write_help_reference(self.priv.parent, help_reference())
        self.run_checker(*args)
        reference = help_reference()
        beam, digest = reference_beam("Minga.Config", code=b"different code")
        reference["modules"][1]["digest"] = digest
        write_help_reference(self.priv.parent, reference)

        rejected = self.run_checker(*args, success=False)
        self.assertIn("Packaged Help reference code digest mismatch", rejected.stderr)

        self.put(self.priv.parent / "ebin" / "Elixir.Minga.Config.beam", beam)
        self.run_checker(*args)

    def test_refuses_invalid_help_reference_even_when_its_digest_matches(self):
        args = ("--source-tree", self.help_source())
        missing_entry = help_reference()
        missing_entry["entries"].remove(help_entry(missing_entry, "Minga.Config.command/3"))
        missing_alias = help_reference()
        missing_alias["entries"][0]["aliases"] = []
        missing_example = help_reference()
        help_entry(missing_example, "Minga.Config.command/3")["examples"] = {}
        unsorted_entries = help_reference()
        unsorted_entries["entries"].reverse()
        invalid = (
            (b"{invalid", "Malformed packaged Help reference"),
            ({**help_reference(), "format_version": True}, "format version"),
            (help_reference("0.9.0"), "version does not match"),
            (missing_entry, "Minga.Config.command/3"),
            (missing_alias, "Minga.API.content/1"),
            (missing_example, "missing the count_nonblank command example"),
            (unsorted_entries, "not sorted by ID"),
        )
        for document, diagnostic in invalid:
            with self.subTest(diagnostic=diagnostic):
                write_help_reference(self.priv.parent, document)
                rejected = self.run_checker(*args, success=False)
                self.assertIn(diagnostic, rejected.stderr)

    def test_requires_the_help_reference_format_of_the_selected_source(self):
        v1_args = ("--source-tree", self.help_source(format_version=1))
        v2_args = ("--source-tree", self.help_source())
        self.run_checker(*v2_args, success=False)
        write_help_reference(self.priv.parent, help_reference())
        self.run_checker(*v2_args)
        incompatible = self.run_checker(*v1_args, success=False)
        self.assertIn("format version", incompatible.stderr)

        write_help_reference(self.priv.parent, help_reference(format_version=1))
        self.run_checker(*v1_args, trust_help=False)
        incompatible = self.run_checker(*v2_args, success=False)
        self.assertIn("format version", incompatible.stderr)

    def test_requires_extension_entries_lifecycle_metadata_and_code_in_format_two(self):
        args = ("--source-tree", self.help_source())
        picker = "MingaEditor.Extension.Picker.open/3"
        missing_picker = help_reference()
        missing_picker["entries"].remove(help_entry(missing_picker, picker))
        missing_prerequisite = help_reference()
        help_entry(missing_prerequisite, picker).pop("prerequisite")
        missing_picker_example = help_reference()
        help_entry(missing_picker_example, picker)["examples"] = {}
        missing_beam_digest = help_reference()
        missing_beam_digest["modules"].pop()
        for document, diagnostic in (
            (missing_picker, picker),
            (missing_prerequisite, "Invalid packaged Help reference entry"),
            (missing_picker_example, "missing the pick_note_file example"),
            (missing_beam_digest, "Invalid packaged Help reference module digests"),
        ):
            with self.subTest(diagnostic=diagnostic):
                write_help_reference(self.priv.parent, document)
                rejected = self.run_checker(*args, success=False)
                self.assertIn(diagnostic, rejected.stderr)

        write_help_reference(self.priv.parent, help_reference())
        beam = self.priv.parent / "ebin" / "Elixir.MingaEditor.Extension.Picker.beam"
        beam.unlink()
        rejected = self.run_checker(*args, success=False)
        self.assertIn(beam.name, rejected.stderr)

    def test_reports_omitted_public_guide_or_sdk_api_even_with_a_new_checksum(self):
        self.run_checker()
        for entry_id in (PUBLIC_GUIDE, PUBLIC_SDK_ONLY_API):
            with self.subTest(entry_id=entry_id):
                modified = full_help_reference()
                modified["entries"].remove(help_entry(modified, entry_id))
                write_help_reference(self.priv.parent, modified)
                rejected = self.run_checker(success=False)
                self.assertIn(f"missing public entries: {entry_id}", rejected.stderr)

    def test_rejects_changed_docs_even_when_coverage_and_checksum_match(self):
        reference = full_help_reference()
        help_entry(reference, PUBLIC_GUIDE)["markdown"] = "Replaced guide prose"
        write_help_reference(self.priv.parent, reference)
        rejected = self.run_checker(success=False)
        self.assertIn("bytes differ from the build inventory", rejected.stderr)

    def test_rejects_jointly_forged_help_reference_checksum_and_inventory(self):
        self.run_checker()
        reference = full_help_reference()
        reference["entries"].remove(help_entry(reference, PUBLIC_SDK_ONLY_API))
        write_help_inventory(self.priv.parent, reference)

        missing = self.run_checker(success=False, trust_help=False)
        self.assertIn("requires --help-inventory-sha256", missing.stderr)
        forged = self.run_checker(success=False)
        self.assertIn("differs from the selected build's verified inventory", forged.stderr)

    def test_stale_release_cannot_omit_an_entirely_new_selected_sdk_module(self):
        source = self.help_source(format_version=3)
        subprocess.run(["git", "init", "-q", "--object-format=sha1", str(source)], check=True)
        previous = commit_fixture_source(source, "Previous Help source")
        self.run_checker("--source-revision", previous, cwd=source)

        new_module = "Minga.SDK.FreshModule"
        new_file = "sdk/lib/fresh_module.ex"
        self.put(source / new_file, b'defmodule Minga.SDK.FreshModule do\n  @moduledoc "New public docs."\nend\n')
        current = commit_fixture_source(source, "New public SDK module", parent=previous)
        reference = full_help_reference()
        reference["entries"].append({
            "id": new_module, "origin": new_module, "kind": "module", "sources": ["minga_sdk"],
            "aliases": [], "markdown": "New public docs.", "examples": {},
        })
        reference["entries"].sort(key=lambda row: row["id"])
        self.help_inventory_sha256 = write_help_inventory(
            self.root / "current-build", reference, source, (*HELP_SOURCE_FILES, new_file),
        )

        stale = self.run_checker("--source-revision", current, cwd=source, success=False)
        self.assertIn("differs from the selected build's verified inventory", stale.stderr)

        write_help_inventory(self.priv.parent, reference, source, (*HELP_SOURCE_FILES, new_file))
        self.run_checker("--source-revision", current, cwd=source)

    def test_rejects_invalid_or_unbounded_guide_even_with_matching_build_evidence(self):
        valid = gzip.compress(b"# Fixture\n", mtime=0)
        for content, reason in (
            (valid[:-1], "expected one complete gzip stream"),
            (valid + valid, "expected one complete gzip stream"),
            (gzip.compress(b"\xff", mtime=0), "utf-8"),
            (gzip.compress(b"x" * (8 * 1024 * 1024 + 1), mtime=0), "expanded guide exceeds size limit"),
        ):
            with self.subTest(reason=reason):
                reference = full_help_reference()
                help_entry(reference, PUBLIC_GUIDE)["guide_body"] = base64.b64encode(content).decode()
                self.help_inventory_sha256 = write_help_inventory(self.priv.parent, reference)
                rejected = self.run_checker(success=False)
                self.assertIn(f"Invalid packaged Help guide {PUBLIC_GUIDE}", rejected.stderr)
                self.assertIn(reason, rejected.stderr)

    def test_help_inventory_requires_the_sdk_version_from_the_selected_source(self):
        source = self.help_source(format_version=3)
        self.run_checker("--source-tree", source)
        sdk_mix = source / "sdk/mix.exs"
        sdk_mix.write_text(sdk_mix.read_text().replace(f'@version "{SDK_VERSION}"', '@version "0.0.0"'))
        rejected = self.run_checker("--source-tree", source, success=False)
        self.assertIn("version does not match Minga and SDK sources", rejected.stderr)

    def test_rejects_intact_help_from_a_build_with_older_guide_prose(self):
        source = self.help_source(format_version=3)
        subprocess.run(["git", "init", "-q", "--object-format=sha1", str(source)], check=True)

        previous = commit_fixture_source(source, "Previous Help source")
        guide = source / "docs/EXTENSION_API.md"
        guide.write_bytes(guide.read_bytes() + b"\nAn updated public note.\n")
        current = commit_fixture_source(source, "Updated Help guide", parent=previous)

        self.run_checker("--source-revision", previous, cwd=source)
        for options in (("--source-tree", source), ("--source-revision", current)):
            with self.subTest(options=options):
                rejected = self.run_checker(*options, cwd=source, success=False)
                self.assertIn("Help input differs from selected source: docs/EXTENSION_API.md", rejected.stderr)

    def test_shared_sdk_doc_requires_host_beam_but_sdk_only_doc_does_not(self):
        self.run_checker()
        beam = self.priv.parent / "ebin" / "Elixir.MingaEditor.Extension.Picker.beam"
        beam.unlink()
        rejected = self.run_checker(success=False)
        self.assertIn(beam.name, rejected.stderr)

    def test_requires_the_run_helper_only_when_selected_source_builds_it(self):
        (self.priv / "minga-run").unlink()
        rejected = self.run_checker(success=False)
        self.assertIn("minga-run", rejected.stderr)
        self.run_checker("--source-tree", self.root / "older-source")

    def test_atomic_save_is_required_for_sources_that_declare_it(self):
        (self.priv / "minga-atomic-save").unlink()
        old_source = self.root / "older-source"
        manifest = old_source / "rust/minga-helpers/Cargo.toml"
        old_bins = b'[[bin]]\nname = "minga-run"\n'
        self.put(manifest, old_bins)
        self.run_checker("--source-tree", old_source)

        self.put(manifest, old_bins + b'[[bin]]\nname = "minga-atomic-save"\n')
        rejected = self.run_checker("--source-tree", old_source, success=False)
        self.assertIn("minga-atomic-save", rejected.stderr)

    def test_requires_helpers_declared_in_the_selected_commit_not_the_checkout(self):
        (self.priv / "minga-atomic-save").unlink()
        source = self.root / "source"
        subprocess.run(["git", "init", "-q", str(source)], check=True)
        manifest = source / "rust/minga-helpers/Cargo.toml"
        old_bins = b'[[bin]]\nname = "minga-run"\n'

        def commit_manifest():
            return subprocess.check_output(
                ["git", "commit-tree", subprocess.check_output(
                    ["git", "write-tree"], cwd=source, text=True
                ).strip(), "-m", "fixture"],
                cwd=source, text=True,
                env={
                    **os.environ,
                    "GIT_AUTHOR_NAME": "Fixture", "GIT_AUTHOR_EMAIL": "fixture@example.test",
                    "GIT_COMMITTER_NAME": "Fixture", "GIT_COMMITTER_EMAIL": "fixture@example.test",
                },
            ).strip()

        self.put(manifest, old_bins)
        subprocess.run(["git", "add", "rust/minga-helpers/Cargo.toml"], cwd=source, check=True)
        old = commit_manifest()
        self.put(manifest, old_bins + b'[[bin]]\nname = "minga-atomic-save"\n')
        subprocess.run(["git", "add", "rust/minga-helpers/Cargo.toml"], cwd=source, check=True)
        new = commit_manifest()
        self.put(manifest, old_bins)

        def check(revision):
            return subprocess.run([
                sys.executable, str(SCRIPT), str(self.release), "--target", self.target,
                "--source-revision", revision,
            ], cwd=source, capture_output=True, text=True, timeout=10)

        older = check(old)
        self.assertEqual(older.returncode, 0, older.stderr)
        newer = check(new)
        self.assertNotEqual(newer.returncode, 0)
        self.assertIn("minga-atomic-save", newer.stderr)

    def test_requires_the_mcp_helper_only_when_selected_source_builds_it(self):
        (self.priv / "minga-mcp").unlink()
        rejected = self.run_checker(success=False)
        self.assertIn("minga-mcp", rejected.stderr)
        self.run_checker("--source-tree", self.root / "older-source")

    def test_accepts_all_four_actual_native_header_targets(self):
        for target in ("linux_x86_64", "linux_aarch64", "macos_x86_64", "macos_aarch64"):
            with self.subTest(target=target):
                self.fixture(target)
                self.target = target
                self.run_checker()

    def test_universal_erts_and_otp_nif_accept_both_selected_macos_cpus(self):
        for endian in (">", "<"):
            for wide in (False, True):
                universal = fat_header(("macos_x86_64", "macos_aarch64"), endian, wide)
                for target in ("macos_x86_64", "macos_aarch64"):
                    with self.subTest(endian=endian, wide=wide, target=target):
                        self.fixture(target)
                        self.target = target
                        self.put(self.release / BEAM, universal, True)
                        self.put(self.release / "lib/crypto-5.8/priv/lib/crypto.so", universal)
                        self.put(self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so", universal)
                        self.run_checker()

    def test_universal_membership_applies_to_standalone_native_helpers(self):
        self.target = "macos_aarch64"
        self.fixture(self.target)
        universal = fat_header(("macos_x86_64", "macos_aarch64"))
        for name in ("minga-renderer-go", *NATIVE_HELPERS):
            self.put(self.priv / name, universal, True)
        self.run_checker()

    def test_big_endian_actual_macho_slice_headers_are_verified(self):
        self.target = "macos_aarch64"
        self.fixture(self.target)
        path = self.release / BEAM
        thin = header(self.target)
        big_endian = struct.pack(">14I", *struct.unpack("<14I", thin))
        self.put(path, big_endian, True)
        self.run_checker()
        for endian in (">", "<"):
            for wide in (False, True):
                universal = fat_header((self.target,), endian, wide)
                universal[-32:] = big_endian
                self.put(path, universal, True)
                self.run_checker()

    def test_macos_opposite_cpu_required_components_and_nif_fail(self):
        self.target = "macos_aarch64"
        self.fixture(self.target)
        paths = [self.release / BEAM,
                 *(self.priv / name for name in NATIVE_HELPERS),
                 self.release / "lib/crypto-5.8/priv/lib/crypto.so"]
        for path in paths:
            for contents in (header("macos_x86_64"), fat_header(("macos_x86_64",))):
                with self.subTest(path=path, universal=len(contents) > 32):
                    self.put(path, contents, True)
                    self.run_checker(success=False)
            self.put(path, header(self.target), True)

    def test_universal_membership_requires_matching_actual_slice_cpu_and_subtype(self):
        self.target = "macos_aarch64"
        self.fixture(self.target)
        for endian in (">", "<"):
            for wide in (False, True):
                for field, replacement in ((8, 0x0100000C), (12, 1)):
                    with self.subTest(endian=endian, wide=wide, field=field):
                        forged = fat_header(("macos_x86_64",), endian, wide)
                        struct.pack_into(endian + "I", forged, field, replacement)
                        self.put(self.release / BEAM, forged, True)
                        result = self.run_checker(success=False)
                        self.assertIn("slice CPU declaration", result.stderr)

    def test_universal_tables_and_slices_are_strictly_bounded(self):
        self.target = "macos_aarch64"
        self.fixture(self.target)
        for endian in (">", "<"):
            for wide in (False, True):
                valid = fat_header(("macos_x86_64", "macos_aarch64"), endian, wide)
                record_size = 32 if wide else 20
                offset_format = endian + ("Q" if wide else "I")
                variants = {}
                variants["truncated-header"] = valid[:4]
                variants["duplicate-architecture"] = fat_header((self.target, self.target), endian, wide)
                variants["truncated-table"] = valid[:8 + record_size + 1]
                variants["truncated-slice"] = valid[:-1]
                for name, position, value, fmt in (
                    ("empty-count", 4, 0, endian + "I"),
                    ("excess-count", 4, 0xFFFFFFFF, endian + "I"),
                    ("slice-over-table", 16, 8, offset_format),
                    ("slice-past-file", 16, len(valid) + 4, offset_format),
                    ("size-past-file", 24 if wide else 20, len(valid), offset_format),
                    ("short-slice", 24 if wide else 20, 31, offset_format),
                    ("invalid-alignment", 32 if wide else 24, 64, endian + "I"),
                    ("unsupported-cpu", 8, 7, endian + "I"),
                ):
                    malformed = valid.copy()
                    struct.pack_into(fmt, malformed, position, value)
                    variants[name] = malformed
                overlap = valid.copy()
                struct.pack_into(offset_format, overlap, 8 + record_size + 8, 8 + 2 * record_size)
                variants["overlapping-slices"] = overlap
                misaligned = valid.copy()
                struct.pack_into(endian + "I", misaligned, 32 if wide else 24, 5)
                variants["misaligned-slice"] = misaligned
                if wide:
                    reserved = valid.copy()
                    struct.pack_into(endian + "I", reserved, 36, 1)
                    variants["nonzero-reserved"] = reserved
                load_commands = valid.copy()
                struct.pack_into("<II", load_commands, 8 + 2 * record_size + 16, 1, 32)
                variants["load-commands-past-slice"] = load_commands
                # Even an unselected slice must be a valid 64-bit Mach-O.
                for name, magic in (("elf-slice", b"\x7fELF"),
                                    ("nested-fat-slice", b"\xca\xfe\xba\xbe"),
                                    ("32-bit-slice", b"\xce\xfa\xed\xfe")):
                    malformed = valid.copy()
                    start = 8 + 2 * record_size
                    malformed[start:start + 4] = magic
                    variants[name] = malformed
                for name, contents in variants.items():
                    with self.subTest(endian=endian, wide=wide, malformed=name):
                        self.put(self.release / BEAM, contents, True)
                        self.run_checker(success=False)

    def test_missing_required_resources_and_executables_fail(self):
        paths = [*(self.priv / name for name in NATIVE_HELPERS), self.priv / "tutor.txt",
                 self.priv / "tree_sitter/api.h", self.priv / "queries/elixir/highlights.scm",
                 self.release / "releases/0.1.0/start.boot", self.release / "bin/minga"]
        for path in paths:
            with self.subTest(path=path):
                contents = path.read_bytes()
                mode = path.stat().st_mode
                path.unlink()
                self.run_checker(success=False)
                self.put(path, contents)
                path.chmod(mode)

    def test_wrong_native_component_is_not_proved_by_filename(self):
        for path in (self.release / BEAM, *(self.priv / name for name in NATIVE_HELPERS)):
            with self.subTest(path=path):
                self.put(path, header("linux_aarch64"), True)
                self.run_checker(success=False)
                self.put(path, header(self.target), True)

    def test_wrong_os_and_non_native_executable_fail(self):
        path = self.priv / "minga-parser"
        for contents in (header("macos_x86_64"), b"#!/bin/sh\nexit 0\n", b"\x7fELF"):
            with self.subTest(contents=contents):
                self.put(path, contents, True)
                self.run_checker(success=False)

    def test_missing_sqlite_nif_fails(self):
        (self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so").unlink()
        self.run_checker(success=False)

    def test_all_other_native_libraries_are_checked(self):
        path = self.put(self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so", header("linux_aarch64"))
        self.run_checker(success=False)
        self.put(path, b"not a native library")
        self.run_checker(success=False)
        self.put(path, header(self.target))
        self.run_checker()

    def test_duplicate_erts_or_application_version_fails(self):
        path = self.put(self.release / "erts-17.0/bin/beam.smp", header(self.target), True)
        self.run_checker(success=False)
        path.unlink()
        path.parent.rmdir()
        path.parent.parent.rmdir()
        self.put(self.release / "lib/minga-0.0.9/priv/tutor.txt")
        self.run_checker(success=False)

    def test_leaked_scripts_and_escaping_symlinks_fail(self):
        scripts = self.release / "scripts"
        scripts.mkdir()
        self.run_checker(success=False)
        scripts.rmdir()
        (self.release / "external").symlink_to(self.root / "outside")
        self.run_checker(success=False)

    def test_standalone_public_launcher_must_be_executable(self):
        launcher = self.release / "launchers/minga"
        launcher.chmod(0o644)
        result = self.run_checker(success=False)
        self.assertIn("launchers/minga", result.stderr)
        launcher.unlink()
        result = self.run_checker(success=False)
        self.assertIn("launchers/minga", result.stderr)

    def app_fixture(self):
        self.target = "macos_aarch64"
        app = self.root / "Minga.app"
        destination = app / "Contents/Resources/release"
        destination.parent.mkdir(parents=True)
        self.release.rename(destination)
        self.release = destination
        self.priv = destination / "lib/minga-0.1.0/priv"
        self.fixture(self.target)
        self.put(destination / "bin/minga_macos", b"#!/bin/sh\n", True)
        (destination / "launchers/minga").unlink()
        self.put(app / "Contents/Info.plist", plistlib.dumps({"CFBundleShortVersionString": "0.1.0", "CFBundleExecutable": "Minga", "LSMinimumSystemVersion": "26.0"}))
        for name in ("Resources/default.metallib", "Resources/Assets.car", "Resources/Fonts/font.ttf"):
            self.put(app / "Contents" / name)
        for name in ("minga", "minga-headless"):
            self.put(app / "Contents/Resources/bin" / name, b"#!/bin/sh\n", True)
        for name in ("MacOS/Minga", "Resources/bin/minga-ipc", "Resources/bin/minga-mcp"):
            self.put(app / "Contents" / name, header(self.target), True)
        return app

    def test_gui_accepts_universal_erts_and_otp_nif_for_selected_arm_cpu(self):
        app = self.app_fixture()
        universal = fat_header(("macos_x86_64", "macos_aarch64"))
        self.put(self.release / BEAM, universal, True)
        self.put(self.release / "lib/crypto-5.8/priv/lib/crypto.so", universal)
        self.run_checker("--app", app)

    def test_gui_resources_and_ipc_target_are_required(self):
        app = self.app_fixture()
        self.run_checker("--app", app)
        helper = app / "Contents/Resources/bin/minga-ipc"
        self.put(helper, header("macos_x86_64"), True)
        self.run_checker("--app", app, success=False)
        self.put(helper, header(self.target), True)
        (app / "Contents/Resources/default.metallib").unlink()
        self.run_checker("--app", app, success=False)

    def test_gui_version_must_match_embedded_release(self):
        app = self.app_fixture()
        self.put(app / "Contents/Info.plist", plistlib.dumps({"CFBundleShortVersionString": "0.0.9", "CFBundleExecutable": "Minga", "LSMinimumSystemVersion": "26.0"}))
        self.run_checker("--app", app, success=False)

    def test_rolling_gui_requires_both_matching_bundle_versions(self):
        app = self.app_fixture()
        version = "0.1.0-dev.123"
        self.priv.parent.rename(self.priv.parent.with_name(f"minga-{version}"))
        self.priv = self.release / "lib" / f"minga-{version}" / "priv"
        self.help_inventory_sha256 = write_help_fixture(self.priv.parent, version)
        (self.release / "releases/0.1.0").rename(self.release / "releases" / version)
        self.put(self.release / "releases/start_erl.data", f"{ERTS} {version}".encode())
        info_path = app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        info["CFBundleVersion"] = "123"
        self.put(info_path, plistlib.dumps(info))
        self.run_checker("--app", app, "--rolling-version", version)
        self.run_checker("--app", app, "--rolling-version", "0.1.0-dev.124", success=False)
        info["CFBundleVersion"] = "124"
        self.put(info_path, plistlib.dumps(info))
        self.run_checker("--app", app, "--rolling-version", version, success=False)

    def test_gui_minimum_os_cannot_drop_supported_macos_26_0(self):
        app = self.app_fixture()
        info_path = app / "Contents/Info.plist"
        info = plistlib.loads(info_path.read_bytes())
        for minimum in ("15.0", "26.1", "27.0", "unknown"):
            with self.subTest(minimum=minimum):
                info["LSMinimumSystemVersion"] = minimum
                self.put(info_path, plistlib.dumps(info))
                self.run_checker("--app", app, success=False)

    def runtime_receipt(self):
        os_name, arch = self.target.split("_", 1)
        is_linux = os_name == "linux"
        minimum = None if is_linux else "26.0"
        interpreters = {"x86_64": "/lib64/ld-linux-x86-64.so.2", "aarch64": "/lib/ld-linux-aarch64.so.1"}
        receipt = {"version": 2, "kind": "local-source-build", "os": os_name, "arch": arch,
                   "otp_version": OTP["version"], "erts_version": ERTS, "minimum_macos": minimum,
                   "abi": {"interpreter": interpreters[arch] if is_linux else None,
                           "external_dependencies": [], "minimum_macos": minimum}}
        if is_linux:
            receipt["build_environment"] = {"kind": "native-ubuntu", "host_arch": arch, "os_id": "ubuntu",
                                            "os_version": "24.04", "glibc_version": "2.39", "cc_version": "gcc fixture"}
            receipt["abi"]["external_dependencies"] = [
                {"file": f"erts-{ERTS}/bin/{name}", "libraries": ["libc.so.6"]}
                for name in ("beam.smp", "erlexec")
            ]
        path = self.root / "runtime-receipt.json"
        path.write_text(json.dumps(receipt))
        return path

    def native_fixture(self, minimum="26.0"):
        os_name = {"Darwin": "macos", "Linux": "linux"}[platform.system()]
        arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64"}[platform.machine()]
        self.target = f"{os_name}_{arch}"
        self.fixture(self.target)
        source = self.put(self.root / "native.c", b'#include <stdio.h>\nint main(void) { puts("native ABI fixture"); return 0; }\n')
        binary = self.root / "native"
        command = ["cc", str(source), "-o", str(binary)]
        if os_name == "macos":
            command.append(f"-mmacosx-version-min={minimum}")
        compiled = subprocess.run(command, capture_output=True, text=True, timeout=20)
        self.assertEqual(compiled.returncode, 0, compiled.stderr)
        sqlite = self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so"
        for path in [self.release / BEAM, self.release / f"erts-{ERTS}/bin/erlexec",
                     *(self.priv / name for name in NATIVE_HELPERS)]:
            shutil.copy2(binary, path)
        if os_name == "linux":
            built = subprocess.run(["cc", "-shared", "-fPIC", str(source), "-o", str(sqlite)],
                                   capture_output=True, text=True, timeout=20)
            self.assertEqual(built.returncode, 0, built.stderr)
        else:
            shutil.copy2(binary, sqlite)

    def test_runtime_receipt_uses_the_selected_source_otp_pin(self):
        self.native_fixture()
        receipt_path = self.runtime_receipt()
        receipt = json.loads(receipt_path.read_text())
        receipt["otp_version"] = "29.1.2"
        receipt_path.write_text(json.dumps(receipt))
        self.run_checker("--runtime-receipt", receipt_path, success=False)

        source_tree = self.root / "qualified-source"
        pins_path = source_tree / "scripts/release_erts_sources.json"
        pins = json.loads((Path(__file__).resolve().parents[2] / "scripts/release_erts_sources.json").read_text())
        pins["otp"]["version"] = receipt["otp_version"]
        self.put(pins_path, json.dumps(pins).encode())
        # Exercise the real executable and native ABI inspector together once.
        self.run_checker("--source-tree", source_tree, "--runtime-receipt", receipt_path, cli=True)

    @unittest.skipUnless(platform.system() == "Darwin", "Native Mach-O dependency checks require macOS")
    def test_relative_native_dependency_is_relocatable(self):
        self.native_fixture()
        library_dir = self.release / "lib/exqlite-0.27/priv"
        source = self.put(self.root / "library.c", b"int provided(void) { return 42; }\n")
        library = library_dir / "libprovided.dylib"
        built = subprocess.run(["cc", "-dynamiclib", "-mmacosx-version-min=26.0", str(source),
                                "-Wl,-install_name,@loader_path/libprovided.dylib", "-o", str(library)],
                               capture_output=True, text=True, timeout=20)
        self.assertEqual(built.returncode, 0, built.stderr)
        consumer = self.put(self.root / "consumer.c", b"extern int provided(void); int consume(void) { return provided(); }\n")
        linked = subprocess.run(["cc", "-dynamiclib", "-mmacosx-version-min=26.0", str(consumer), str(library),
                                 "-o", str(library_dir / "sqlite3_nif.so")], capture_output=True, text=True, timeout=20)
        self.assertEqual(linked.returncode, 0, linked.stderr)
        self.run_checker("--runtime-receipt", self.runtime_receipt())
        library.unlink()
        self.run_checker("--runtime-receipt", self.runtime_receipt(), success=False)

    @unittest.skipUnless(platform.system() == "Darwin", "Native Mach-O deployment checks require macOS")
    def test_runtime_cannot_drop_macos_26_support(self):
        self.native_fixture(minimum="27.0")
        self.run_checker("--runtime-receipt", self.runtime_receipt(), success=False)

    @unittest.skipUnless(platform.system() == "Darwin", "Native Mach-O deployment checks require macOS")
    def test_every_packaged_macos_binary_must_support_macos_26(self):
        self.native_fixture(minimum="27.0")
        newer = (self.root / "native").read_bytes()
        self.native_fixture()
        listener = self.put(self.release / "lib/file_system-1.1.1/priv/mac_listener", newer, True)
        helper = self.put(self.priv / "minga-parser", newer, True)
        result = self.run_checker("--runtime-receipt", self.runtime_receipt(), success=False)
        self.assertIn(str(listener.relative_to(self.release)), result.stderr)
        self.assertIn(str(helper.relative_to(self.release)), result.stderr)

    @unittest.skipUnless(platform.system() == "Darwin", "Native Mach-O deployment checks require macOS")
    def test_gui_binaries_must_support_macos_26(self):
        app = self.app_fixture()
        self.run_checker("--app", app)
        newer = bytearray(header(self.target))
        struct.pack_into("<I", newer, 44, 27 << 16)
        self.put(self.release / "lib/file_system-1.1.1/priv/mac_listener", newer, True)
        result = self.run_checker("--app", app, success=False)
        self.assertIn("mac_listener (27.0.0)", result.stderr)

    @unittest.skipUnless(platform.system() == "Darwin", "Native Mach-O dependency checks require macOS")
    def test_absolute_build_path_dependency_is_not_relocatable_even_inside_package(self):
        self.native_fixture()
        library_dir = self.release / "lib/exqlite-0.27/priv"
        source = self.put(self.root / "library.c", b"int provided(void) { return 42; }\n")
        library = library_dir / "libprovided.dylib"
        built = subprocess.run(["cc", "-dynamiclib", "-mmacosx-version-min=26.0", str(source),
                                f"-Wl,-install_name,{library}", "-o", str(library)],
                               capture_output=True, text=True, timeout=20)
        self.assertEqual(built.returncode, 0, built.stderr)
        consumer = self.put(self.root / "consumer.c", b"extern int provided(void); int consume(void) { return provided(); }\n")
        linked = subprocess.run(["cc", "-dynamiclib", "-mmacosx-version-min=26.0", str(consumer), str(library),
                                 "-o", str(library_dir / "sqlite3_nif.so")], capture_output=True, text=True, timeout=20)
        self.assertEqual(linked.returncode, 0, linked.stderr)
        self.run_checker("--runtime-receipt", self.runtime_receipt(), success=False)

    @unittest.skipUnless(platform.system() == "Linux", "Native ELF dependency checks require Linux")
    def test_ubuntu_glibc_package_requires_matching_receipt_baseline_and_elf_dependencies(self):
        self.native_fixture()
        path = self.runtime_receipt()
        self.run_checker("--runtime-receipt", path)
        receipt = json.loads(path.read_text())
        receipt["abi"]["external_dependencies"][0]["libraries"].append("libm.so.6")
        path.write_text(json.dumps(receipt))
        result = self.run_checker("--runtime-receipt", path, success=False)
        self.assertIn("inventory differs", result.stderr)
        receipt["abi"]["external_dependencies"][0]["libraries"].pop()
        receipt["build_environment"]["glibc_version"] = "2.40"
        path.write_text(json.dumps(receipt))
        result = self.run_checker("--runtime-receipt", path, success=False)
        self.assertIn("Ubuntu glibc interpreter/baseline", result.stderr)

    @unittest.skipUnless(platform.system() == "Linux", "Native ELF dependency checks require Linux")
    def test_linux_final_bytes_reject_wrong_loader_and_build_root_search_path(self):
        self.native_fixture()
        receipt = self.runtime_receipt()
        beam = self.release / BEAM
        for option, expected in (("--dynamic-linker=/tmp/private-loader.so", "unqualified glibc interpreter"),
                                 ("-rpath,/opt/build-libs", "native library search path")):
            with self.subTest(option=option):
                built = subprocess.run(["cc", str(self.root / "native.c"), f"-Wl,{option}", "-o", str(beam)],
                                       capture_output=True, text=True, timeout=20)
                self.assertEqual(built.returncode, 0, built.stderr)
                self.assertIn(expected, self.run_checker("--runtime-receipt", receipt, success=False).stderr)

    @unittest.skipUnless(platform.system() == "Linux", "Native ELF dependency checks require Linux")
    def test_linux_sqlite_nif_cannot_require_glibc_newer_than_baseline(self):
        self.native_fixture()
        sqlite = self.release / "lib/exqlite-0.27/priv/sqlite3_nif.so"
        data = sqlite.read_bytes()
        version = re.search(rb"GLIBC_2\.\d+(?:\.\d+)?\x00", data)
        self.assertIsNotNone(version)
        original = version.group()
        sqlite.write_bytes(data.replace(original, b"GLIBC_9" + original[len(b"GLIBC_2"):]))
        result = self.run_checker("--runtime-receipt", self.runtime_receipt(), success=False)
        self.assertIn("exceeds the qualified glibc ABI", result.stderr)

    def test_malformed_source_receipt_is_an_explicit_failure(self):
        path = self.put(self.root / "invalid-receipt.json", b"[]\n")
        self.run_checker("--runtime-receipt", path, success=False)

    def test_linux_rust_binaries_may_depend_on_libgcc_s(self):
        pins = json.loads((Path(__file__).resolve().parents[2] / "scripts/release_erts_sources.json").read_text())
        baseline = pins["linux_build_environment"]
        interpreter = baseline["interpreters"]["x86_64"]
        libraries = set(baseline["libraries"]) | {Path(interpreter).name}
        glibc = CHECKER["_version_triplet"](baseline["glibc_version"])
        rust_elf = (
            f"[Requesting program interpreter: {interpreter}]\n"
            " (NEEDED) Shared library: [libgcc_s.so.1]\n"
            " (NEEDED) Shared library: [libc.so.6]\n"
            "  Name: GLIBC_2.34\n"
        )
        unqualified_elf = rust_elf + " (NEEDED) Shared library: [libcrypto.so.3]\n"
        with patch.object(subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, stdout=rust_elf, stderr="")
            self.assertEqual(
                CHECKER["_check_elf_runtime"](self.priv / "minga-mcp", interpreter, libraries, glibc, 1e18),
                ["libc.so.6", "libgcc_s.so.1"],
            )
            run.return_value = subprocess.CompletedProcess([], 0, stdout=unqualified_elf, stderr="")
            with self.assertRaisesRegex(ValueError, "unqualified glibc dependency"):
                CHECKER["_check_elf_runtime"](self.priv / "minga-mcp", interpreter, libraries, glibc, 1e18)


if __name__ == "__main__":
    unittest.main()
