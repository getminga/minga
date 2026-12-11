#!/usr/bin/env python3
"""Repairs the place where the pinned Aeneas writes Lean for rust/minga-model that Lean does not accept.

    model_fixups.py Types.lean Funs.lean

`rust/proofs/check aeneas` runs this on the translation before Lean reads it. The repair changes how a definition is written and not what it means, and it fails this script when it finds nothing to repair, so a repair that a new Aeneas or a change to the Rust has made unnecessary is noticed and removed. A repair that went wrong cannot prove anything false: the proofs are checked against the repaired file, and a definition Lean cannot read fails the build.

1. The instance of archery's `SharedPointerKind` for `ArcK` binds the type parameter of each method as an explicit argument, where the trait's own declaration makes it implicit. The binders are made implicit. No translated function calls a method of this instance; it is passed to `OrdMap::new` and `OrdMap::clone`, which are axioms.
"""

import re
import sys


def fail(message):
    sys.exit(f"model_fixups.py: {message}")


def main(_types_path, funs_path):
    with open(funs_path) as handle:
        funs = handle.read()
    # A declaration and its doc comment are one block; blocks are separated by a blank line.
    blocks = funs.split("\n\n")
    implicit = 0
    for index, block in enumerate(blocks):
        if re.search(r"\ndef\n  archery\.shared_pointer\.kind\.arc\.ArcK\.Insts\.\w*SharedPointerKind\n  :", block):
            blocks[index], count = re.subn(r"fun \(T : Type\) =>", "fun {T : Type} =>", block)
            implicit += count
    if implicit == 0:
        fail("the `implicit` repair found nothing to repair; if the translation no longer needs it, remove it")
    with open(funs_path, "w") as handle:
        handle.write("\n\n".join(blocks))
    print(f"model_fixups.py: made {implicit} binders implicit")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        fail("usage: model_fixups.py Types.lean Funs.lean")
    main(sys.argv[1], sys.argv[2])
