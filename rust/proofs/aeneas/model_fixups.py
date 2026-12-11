#!/usr/bin/env python3
"""Repairs the three places where the pinned Aeneas writes Lean for rust/minga-model that Lean does not accept.

    model_fixups.py Types.lean Funs.lean

`rust/proofs/check aeneas` runs this on the translation before Lean reads it. Each repair changes how a definition is written and not what it means, and each one fails this script when it finds nothing to repair, so a repair that a new Aeneas or a change to the Rust has made unnecessary is noticed and removed. A repair that went wrong cannot prove anything false: the proofs are checked against the repaired file, and a definition Lean cannot read fails the build.

1. A parameter named `frame` hides the module `frame`. `frame::validate`, `frame::status` and `Model::apply` take a `frame`, so inside them Lean reads `frame.validate` and `frame.Decision.Drop` as fields of that parameter. The parameter is renamed `frame_`; its own fields (read from the translated struct) keep working.
2. `pure::rows::row_fits` binds the result of a `match` whose arms are comparisons, and Lean reads the first arm as a proposition, not a `bool`. Each arm's comparison is wrapped in `decide`, which is the `bool` Lean would have made of it had it known the type.
3. The instance of archery's `SharedPointerKind` for `ArcK` binds the type parameter of each method as an explicit argument, where the trait's own declaration makes it implicit. The binders are made implicit. No translated function calls a method of this instance; it is passed to `OrdMap::new` and `OrdMap::clone`, which are axioms.
"""

import re
import sys


def fail(message):
    sys.exit(f"model_fixups.py: {message}")


def struct_fields(types, name):
    match = re.search(rf"^structure {re.escape(name)} where\n((?:  «?\w+»? : .*\n(?:    .*\n)*)+)", types, re.M)
    if not match:
        fail(f"no structure {name} in the translated types")
    return re.findall(r"^  «?(\w+)»? :", match.group(1), re.M)


def rename_frame(block, fields):
    block = re.sub(r"(?<![\w.])frame(?![\w.])", "frame_", block)
    return re.sub(rf"(?<![\w.])frame\.({'|'.join(fields)})(?!\w)", r"frame_.\1", block)


def main(types_path, funs_path):
    with open(types_path) as handle:
        types = handle.read()
    with open(funs_path) as handle:
        funs = handle.read()
    fields = struct_fields(types, "frame.Frame")
    # A declaration and its doc comment are one block; blocks are separated by a blank line.
    blocks = funs.split("\n\n")
    counts = {"frame": 0, "decide": 0, "implicit": 0}
    for index, block in enumerate(blocks):
        if "(frame : frame.Frame)" in block:
            blocks[index] = rename_frame(block, fields)
            counts["frame"] += 1
        elif "\ndef pure.rows.row_fits\n" in block:
            blocks[index], counts["decide"] = re.subn(
                r"ok \((source_lines (?:=|<=|>=|<|>) [^()\n]+)\)", r"ok (decide (\1))", block
            )
        elif re.search(r"\ndef\n  archery\.shared_pointer\.kind\.arc\.ArcK\.Insts\.\w*SharedPointerKind\n  :", block):
            blocks[index], counts["implicit"] = re.subn(r"fun \(T : Type\) =>", "fun {T : Type} =>", block)
    # `frame` and `decide` are temporarily optional so #5519 can eliminate the shadowing and `Prop` comparisons before #5520 removes those two rules and restores fail-on-zero for all remaining rules.
    for rule in ("implicit",):
        if counts[rule] == 0:
            fail(f"the `{rule}` repair found nothing to repair; if the translation no longer needs it, remove it")
    with open(funs_path, "w") as handle:
        handle.write("\n\n".join(blocks))
    print(f"model_fixups.py: renamed `frame` in {counts['frame']} functions, wrapped {counts['decide']} comparisons, made {counts['implicit']} binders implicit")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        fail("usage: model_fixups.py Types.lean Funs.lean")
    main(sys.argv[1], sys.argv[2])
