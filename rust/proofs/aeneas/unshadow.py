#!/usr/bin/env python3
"""Rename a parameter that hides a module of the crate in the Lean that Aeneas writes.

Aeneas names a Lean parameter after the Rust one. When a parameter is named like a module, as in
`fn skip_body(cursor, framing: Framing)` in the module `framing`, Lean reads `framing.Framing.Fixed` in that function as
a field of the parameter and the file does not build. This renames the parameter to `<name>_` inside that one definition
and changes nothing else, so the function still says what Aeneas made it say.
"""

import re
import sys

MODULES = ("codec", "framing", "generated", "hand", "outbound")


def unshadow(block: str) -> tuple[str, int]:
    renamed = 0
    for module in MODULES:
        if not re.search(rf"\(({module}) : ", block) or f"{module}." not in block:
            continue
        # A bare use of the parameter: not part of a longer name, and not the head of a path into the module.
        bare = re.compile(rf"(?<![\w.:]){module}(?![\w.:])")
        head, body = block.split("\n", 1) if block.startswith("def ") else ("", block)
        body, count = bare.subn(f"{module}_", body)
        block = f"{head}\n{body}" if head else body
        renamed += count
    return block, renamed


def main() -> int:
    path = sys.argv[1]
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    blocks = re.split(r"(?m)^(?=def )", text)
    total = 0
    out = []
    for block in blocks:
        block, count = unshadow(block)
        total += count
        out.append(block)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("".join(out))
    print(f"unshadow: renamed {total} uses of a parameter that hid a module")
    return 0


if __name__ == "__main__":
    sys.exit(main())
