"""The scenarios a filtered Storyboard run covers: `scripts/check_storyboard --only PATTERN`.

A pattern is a shell-style glob over scenario ids, matched case-sensitively, the same form a pull request's "Render
changes" list accepts (renders.py judges that list with `matches` and `PATTERN` from here, so the two agree). The
patterns resolve to the designed scenarios in docs/design/scenarios.toml; a pattern that matches none fails.

`renders.py render --only` writes the resolved selection to DIR/selection.json and passes the ids to the Elixir suite in
MINGA_STORYBOARD_ONLY. The later steps (render-macos, check-frames, audit.py) read DIR/selection.json, so they judge
only the selected scenarios. A run without --only writes no selection, and every step covers every scenario.
Python 3.11+, standard library only.
"""

import argparse
import fnmatch
import json
import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCENARIOS = ROOT / "docs" / "design" / "scenarios.toml"
FILE = "selection.json"
ENV = "MINGA_STORYBOARD_ONLY"
# The characters a scenario id or a pattern over ids may use.
PATTERN = r"[\w.*?\[\]-]+"


class Failure(Exception):
    pass


def matches(scenario_id, pattern):
    return fnmatch.fnmatchcase(scenario_id, pattern)


def designed_ids(scenarios_path=SCENARIOS):
    """The ids the renders cover: designed scenarios that are not a state of other places (Inventory.designed_ids/0)."""
    with open(scenarios_path, "rb") as handle:
        scenarios = tomllib.load(handle)["scenario"]
    return [s["id"] for s in scenarios if s.get("status") == "designed" and not s.get("state_of", False)]


def resolve(patterns, ids):
    """The ids that match any pattern, in inventory order. Fails naming each pattern that matches nothing."""
    invalid = [pattern for pattern in patterns if not re.fullmatch(PATTERN, pattern)]
    if invalid:
        raise Failure(f"not a scenario pattern: {', '.join(repr(p) for p in invalid)} (use ids and globs such as edit.modeline.*)")
    unmatched = [pattern for pattern in patterns if not any(matches(sid, pattern) for sid in ids)]
    if unmatched:
        raise Failure(f"--only {', '.join(unmatched)} matches no designed Storyboard scenario")
    return [sid for sid in ids if any(matches(sid, pattern) for pattern in patterns)]


def write(out, patterns, scenarios):
    (out / FILE).write_text(json.dumps({"patterns": patterns, "scenarios": scenarios}, indent=2) + "\n")


def load(out):
    """The selection a filtered run recorded in `out`, as {"patterns", "scenarios"}, or None for a full run."""
    path = out / FILE
    return json.loads(path.read_text()) if path.is_file() else None


def selected(selection, scenario_id):
    return selection is None or scenario_id in selection["scenarios"]


def check_built(selection, built_ids):
    """Fails when a pattern matched only scenarios that are not built, so nothing it names was rendered."""
    if selection is None:
        return
    unbuilt = [pattern for pattern in selection["patterns"]
               if not any(matches(sid, pattern) for sid in built_ids)]
    if unbuilt:
        raise Failure(f"--only {', '.join(unbuilt)} matches no built Storyboard scenario, so it renders nothing")


def note(selection, built_ids=None):
    """One line saying which scenarios a filtered run covered, so its result is not taken for a full run."""
    if selection is None:
        return None
    covered = [sid for sid in selection["scenarios"] if built_ids is None or sid in built_ids]
    return (f"Filtered run (--only {' '.join(selection['patterns'])}): covers {len(covered)} "
            f"scenario{'' if len(covered) == 1 else 's'}, not the full set: {', '.join(covered)}")


def main(argv=None):
    """Resolves the patterns and prints the selected ids, so a pattern that matches nothing fails before any build."""
    parser = argparse.ArgumentParser(description="Resolve Storyboard --only patterns to scenario ids.")
    parser.add_argument("--only", action="append", required=True, metavar="PATTERN")
    args = parser.parse_args(argv)
    try:
        ids = resolve(args.only, designed_ids())
    except Failure as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"Storyboard --only {' '.join(args.only)}: {len(ids)} designed scenario{'' if len(ids) == 1 else 's'}: {', '.join(ids)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
