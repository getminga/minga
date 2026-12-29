"""A pull request does not change a spec and the code that spec checks (#5400)."""

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/check_spec_code_paths.py"
SPEC = importlib.util.spec_from_file_location("check_spec_code_paths", SCRIPT)
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)


GIT_ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TEMPLATE_DIR="")


class CheckSpecCodePathsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.write("specs/frame/sources.txt", "# the code this model describes\nlib/renderer.ex\nlib/renderer/**\ndocs/PROTOCOL.md\nmacos/Sources/A.swift\n")
        self.write("specs/frame/Frame.tla", "")
        self.write("specs/bare/Bare.tla", "")
        self.write("rust/proofs/wire/sources.txt", "rust/wire/src/**\n")

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def conflicts(self, *changed):
        return check.conflicts(list(changed), self.root)

    def test_a_spec_alone_is_fine(self):
        self.assertEqual({}, self.conflicts("specs/frame/Frame.tla", "specs/frame/bugs/x.cfg"))

    def test_code_alone_is_fine(self):
        self.assertEqual({}, self.conflicts("lib/renderer.ex", "rust/wire/src/lib.rs"))

    def test_a_spec_with_the_elixir_code_it_lists_fails(self):
        self.assertEqual({"specs/frame": ["lib/renderer/state.ex"]}, self.conflicts("specs/frame/Frame.tla", "lib/renderer/state.ex"))

    def test_changing_the_source_list_is_a_spec_change(self):
        self.assertEqual({"specs/frame": ["lib/renderer.ex"]}, self.conflicts("specs/frame/sources.txt", "lib/renderer.ex"))

    def test_a_spec_with_listed_documentation_is_fine(self):
        self.assertEqual({}, self.conflicts("specs/frame/Frame.tla", "docs/PROTOCOL.md"))

    def test_a_spec_with_the_swift_code_it_lists_fails(self):
        self.assertEqual({"specs/frame": ["macos/Sources/A.swift"]}, self.conflicts("specs/frame/Frame.tla", "macos/Sources/A.swift"))

    def test_listed_swift_code_alone_is_fine(self):
        self.assertEqual({}, self.conflicts("macos/Sources/A.swift"))

    def test_code_the_spec_does_not_list_is_fine(self):
        self.assertEqual({}, self.conflicts("specs/frame/Frame.tla", "lib/unrelated.ex", "rust/wire/src/lib.rs", "macos/Sources/B.swift"))

    def test_a_spec_without_a_source_list_checks_nothing(self):
        self.assertEqual({}, self.conflicts("specs/bare/Bare.tla", "lib/renderer.ex"))

    def test_a_proof_with_the_rust_it_lists_fails(self):
        self.assertEqual({"rust/proofs/wire": ["rust/wire/src/decode.rs"]}, self.conflicts("rust/proofs/wire/Decode.lean", "rust/wire/src/decode.rs"))

    def test_a_proof_unit_without_a_source_list_checks_all_rust(self):
        self.assertEqual({"rust/proofs/model": ["rust/model/src/lib.rs"]}, self.conflicts("rust/proofs/model/Store.lean", "rust/model/src/lib.rs"))

    def test_a_reference_model_with_any_rust_fails_and_with_elixir_does_not(self):
        self.assertEqual({"rust/reference/store": ["rust/gtk/src/main.rs"]}, self.conflicts("rust/reference/store/model.rs", "rust/gtk/src/main.rs"))
        self.assertEqual({}, self.conflicts("rust/reference/store/model.rs", "lib/renderer.ex"))

    def test_a_file_directly_in_a_root_is_its_own_unit(self):
        self.assertEqual({"rust/proofs/README.md": ["rust/gtk/src/main.rs"]}, self.conflicts("rust/proofs/README.md", "rust/gtk/src/main.rs"))

    def test_spec_files_are_never_counted_as_code(self):
        self.assertEqual({}, self.conflicts("rust/proofs/wire/Decode.lean", "rust/reference/store/model.rs"))
        self.assertEqual({}, self.conflicts("specs/frame/Frame.tla", "rust/proofs/wire/x.rs"))

    def test_shrinking_the_source_list_does_not_free_the_dropped_file(self):
        git = lambda *a: subprocess.run(["git", *a], cwd=self.root, check=True, capture_output=True, env=GIT_ENV)
        git("init", "-q", "-b", "main")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "base")
        dropped = ["lib/renderer.ex", "macos/Sources/A.swift"]
        changed = ["specs/frame/sources.txt", *dropped, "macos/Sources/B.swift"]
        self.write("specs/frame/sources.txt", "macos/Sources/B.swift\n")
        self.assertEqual({"specs/frame": ["macos/Sources/B.swift"]}, self.conflicts(*changed))
        self.assertEqual({"specs/frame": [*dropped, "macos/Sources/B.swift"]}, check.conflicts(changed, self.root, "HEAD"))
        (self.root / "specs/frame/sources.txt").unlink()
        self.assertEqual({"specs/frame": dropped}, check.conflicts(changed, self.root, "HEAD"))

    def test_the_rust_fallback_covers_workspace_root_files(self):
        self.assertEqual({"rust/proofs/model": ["rust/build.rs"]}, self.conflicts("rust/proofs/model/Store.lean", "rust/build.rs"))

    def test_a_golden_fixture_with_a_hand_decoder_fails(self):
        self.assertEqual(
            {"test/fixtures/protocol_golden": ["rust/minga-wire/src/hand/window.rs"]},
            self.conflicts("test/fixtures/protocol_golden/beam_to_frontend.json", "rust/minga-wire/src/hand/window.rs"),
        )

    def test_the_golden_generator_with_any_rust_file_fails(self):
        self.assertEqual(
            {"test/fixtures/protocol_golden": ["rust/minga-gtk/src/main.rs", "rust/Cargo.lock"]},
            self.conflicts("test/support/protocol_golden/messages/window.ex", "rust/minga-gtk/src/main.rs", "rust/Cargo.lock"),
        )
        self.assertIn("test/fixtures/protocol_golden", self.conflicts("test/support/protocol_golden.ex", "rust/minga-wire/src/lib.rs"))
        self.assertIn("test/fixtures/protocol_golden", self.conflicts("test/support/mix/tasks/protocol.golden.ex", "rust/minga-wire/src/lib.rs"))

    def test_a_golden_fixture_with_generated_sources_and_the_harness_is_fine(self):
        self.assertEqual(
            {},
            self.conflicts(
                "test/fixtures/protocol_golden/manifest.json",
                "test/support/protocol_golden/wire.ex",
                "rust/minga-wire/src/generated/golden.rs",
                "rust/minga-wire/src/generated/decode.rs",
                "rust/minga-wire/src/golden_tests.rs",
            ),
        )

    def test_a_golden_fixture_with_the_beam_code_that_writes_it_is_fine(self):
        self.assertEqual({}, self.conflicts("test/fixtures/protocol_golden/beam_to_frontend.json", "lib/minga/frontend/adapter/gui/window_encoder.ex", "go/internal/protocol/x.go"))

    def test_a_golden_fixture_with_the_golden_spec_is_fine(self):
        self.assertEqual(
            {},
            self.conflicts("test/fixtures/protocol_golden/beam_to_frontend.json", "rust/minga-wire/src/golden_tests/spec.rs", "rust/minga-wire/src/test_support.rs"),
        )

    def test_the_golden_spec_with_a_hand_decoder_fails(self):
        self.assertEqual(
            {"test/fixtures/protocol_golden": ["rust/minga-wire/src/hand/window.rs"]},
            self.conflicts("rust/minga-wire/src/golden_tests/spec.rs", "rust/minga-wire/src/hand/window.rs"),
        )
        self.assertIn("test/fixtures/protocol_golden", self.conflicts("rust/minga-wire/src/test_support.rs", "rust/minga-wire/src/hand/window.rs"))

    def test_a_golden_fixture_with_rust_documentation_is_fine(self):
        self.assertEqual({}, self.conflicts("test/fixtures/protocol_golden/manifest.json", "rust/AGENTS.md", "rust/minga-wire/README.md"))

    def test_the_golden_lists_with_a_hand_decoder_are_fine(self):
        self.assertEqual({}, self.conflicts("rust/minga-wire/src/golden_tests.rs", "rust/minga-wire/src/hand/window.rs"))

    def test_a_hand_decoder_without_a_golden_fixture_is_fine(self):
        self.assertEqual({}, self.conflicts("rust/minga-wire/src/hand/window.rs", "rust/minga-wire/src/golden_tests.rs"))


if __name__ == "__main__":
    unittest.main()
