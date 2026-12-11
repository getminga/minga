#!/usr/bin/env python3
"""Fails when a module of `minga_model::pure` is neither translated nor excluded here by name.

`aeneas/model.charon` names the modules of `rust/minga-model/src/pure/` that are translated to Lean, one `--start-from` line each, and `ModelAudit.lean` audits each of those. A module that is on neither list would be Rust with no theorem that nobody decided to leave out, so `rust/proofs/check aeneas` runs this before it translates, in both its full and its `model` part.

    model_modules.py PURE_DIR MODEL_CHARON MODEL_AUDIT
        Exits 1 and names each module of PURE_DIR that MODEL_CHARON does not start from and EXCLUDED does not list, each entry of either list that is no longer a module, each module that is on both, and each translated module that MODEL_AUDIT (ModelAudit.lean) has no `audit_total` line for.
    model_modules.py --self-test
        Checks the check itself on made-up modules, including that an unlisted one fails by name.
"""

import sys
import tempfile
from pathlib import Path

# The modules of `pure` that are deliberately not translated, each with the reason. A module leaves this list in the pull request that adds it to model.charon and proves it.
EXCLUDED = {
    "chat": "the agent chat chrome: its Lean needs models of `Arc::make_mut`, `Arc::deref` and the derived `Clone` and `==` of the wire crate's chat messages, and Aeneas writes the impls of the recursive chat types as definitions Lean cannot show to terminate",
    "conversation_text": "the UTF-8 checks of conversation text: it walks the wire crate's chat and transcript messages, which need the same external models as `chat`",
    "transcript": "the transcript rules: they work on `imbl::Vector` through `Arc`, which Aeneas cannot see inside",
}

PREFIX = "minga_model::pure"


def pure_modules(pure_dir):
    """The modules of `pure`: each `name.rs` beside `mod.rs`, and each directory with a `mod.rs`."""
    names = set()
    for entry in Path(pure_dir).iterdir():
        if entry.is_file() and entry.suffix == ".rs" and entry.name != "mod.rs":
            names.add(entry.stem)
        elif entry.is_dir() and (entry / "mod.rs").is_file():
            names.add(entry.name)
    return names


def translated_modules(charon_flags):
    """The modules model.charon starts from, and whether it starts from the whole of `pure`."""
    names = set()
    whole = False
    for line in Path(charon_flags).read_text().splitlines():
        parts = line.split()
        if len(parts) != 2 or parts[0] != "--start-from":
            continue
        if parts[1] == PREFIX:
            whole = True
        elif parts[1].startswith(PREFIX + "::"):
            names.add(parts[1][len(PREFIX) + 2 :].split("::")[0])
    return names, whole


def audited_modules(audit_file):
    """The modules of `pure` that ModelAudit.lean runs `audit_total` or `audit_total_except` over."""
    names = set()
    for line in Path(audit_file).read_text().splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[0] == "audit_total" and parts[1].startswith("minga_model.pure."):
            names.add(parts[1][len("minga_model.pure.") :])
        elif (
            len(parts) >= 4
            and parts[0] == "audit_total_except"
            and parts[1].startswith("minga_model.pure.")
            and parts[2] == "except"
        ):
            names.add(parts[1][len("minga_model.pure.") :])
    return names


def problems(pure_dir, charon_flags, audit_file, excluded=None):
    excluded = EXCLUDED if excluded is None else excluded
    modules = pure_modules(pure_dir)
    translated, whole = translated_modules(charon_flags)
    found = []
    if whole:
        translated = modules
    for name in sorted(modules - translated - set(excluded)):
        found.append(
            f"`{PREFIX}::{name}` ({Path(pure_dir) / name}) is not translated: add `--start-from {PREFIX}::{name}` to "
            f"aeneas/model.charon and prove it, or list it in EXCLUDED in aeneas/model_modules.py with the reason it is left out"
        )
    for name in sorted(translated - modules):
        found.append(f"aeneas/model.charon starts from `{PREFIX}::{name}`, which is not a module of {pure_dir}")
    for name in sorted(set(excluded) - modules):
        found.append(f"EXCLUDED in aeneas/model_modules.py lists `{name}`, which is not a module of {pure_dir}")
    for name in sorted(set(excluded) & translated):
        found.append(f"`{PREFIX}::{name}` is translated by aeneas/model.charon and also listed in EXCLUDED: take it off one")
    for name in sorted((translated & modules) - audited_modules(audit_file)):
        found.append(f"`{PREFIX}::{name}` is translated but {audit_file} has no `audit_total minga_model.pure.{name}` line, so nothing checks that its functions have theorems")
    return found


def self_test():
    with tempfile.TemporaryDirectory() as scratch:
        pure = Path(scratch) / "pure"
        pure.mkdir()
        for name in ("mod", "rows", "chat"):
            (pure / f"{name}.rs").write_text("")
        flags = Path(scratch) / "model.charon"
        flags.write_text("# a comment\n--start-from minga_model::pure::rows\n--start-from minga_model::model::Model::apply\n")
        audit = Path(scratch) / "ModelAudit.lean"
        audit.write_text("-- a comment\naudit_total minga_model.pure.rows\naudit_total minga_model.alloc\n")
        excluded = {"chat": "left out"}
        assert problems(pure, flags, audit, excluded) == [], "a translated and an excluded module pass"

        audit.write_text("-- a comment\naudit_total_except minga_model.pure.rows except helper\naudit_total minga_model.alloc\n")
        assert problems(pure, flags, audit, excluded) == [], "audit_total_except counts as audited"
        audit.write_text("-- a comment\naudit_total minga_model.pure.rows\naudit_total minga_model.alloc\n")

        (pure / "fake_module.rs").write_text("")
        unlisted = problems(pure, flags, audit, excluded)
        assert len(unlisted) == 1 and "minga_model::pure::fake_module" in unlisted[0], unlisted
        (pure / "fake_module.rs").unlink()

        (pure / "nested").mkdir()
        (pure / "nested" / "mod.rs").write_text("")
        assert any("pure::nested" in line for line in problems(pure, flags, audit, excluded)), "a directory module counts"
        (pure / "nested" / "mod.rs").unlink()

        assert any("`gone`" in line for line in problems(pure, flags, audit, {**excluded, "gone": "x"})), "a stale exclusion fails"
        assert any("also listed" in line for line in problems(pure, flags, audit, {**excluded, "rows": "x"})), "both lists fails"
        audit.write_text("audit_total minga_model.alloc\n")
        assert any("no `audit_total minga_model.pure.rows`" in line for line in problems(pure, flags, audit, excluded)), "an unaudited module fails"
        audit.write_text("audit_total minga_model.pure.rows\n")
        flags.write_text("--start-from minga_model::pure::rows\n--start-from minga_model::pure::missing\n")
        assert any("pure::missing" in line for line in problems(pure, flags, audit, excluded)), "a stale start fails"
        flags.write_text("--start-from minga_model::pure\n")
        assert any("also listed" in line for line in problems(pure, flags, audit, excluded)), "the whole of pure covers every module"
    print("model_modules.py: self-test passed")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return 0
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    found = problems(argv[0], argv[1], argv[2])
    for line in found:
        print(f"model_modules.py: {line}", file=sys.stderr)
    if found:
        return 1
    translated, _ = translated_modules(argv[1])
    print(f"model_modules.py: {len(translated)} modules of `pure` translated and audited, {len(EXCLUDED)} left out by name: {', '.join(sorted(EXCLUDED))}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
