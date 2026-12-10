#!/usr/bin/env python3
"""Writes the fuzzer's seed corpus from the fixtures the wire crate is already tested against.

    rust/proofs/fuzz/seed_corpus.py DEST

Every golden fixture payload (test/fixtures/protocol_golden/*.json) and every packet in the conformance corpus (test/conformance/corpus) becomes one file in DEST, named by the SHA-1 of its bytes as libFuzzer names its own inputs. Each BEAM packet is also written behind its 4-byte length prefix, so the stream path starts from real packets too. The seeds are built on every run and never committed, so they cannot drift from the fixtures.
"""

import base64
import hashlib
import json
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
GOLDEN = ROOT / "test/fixtures/protocol_golden"
CORPUS = ROOT / "test/conformance/corpus"


def golden_payloads():
    for name in ("manifest.json", "beam_to_frontend.json", "frontend_to_beam.json"):
        for fixture in json.loads((GOLDEN / name).read_text()):
            payload = base64.b64decode(fixture["payload"])
            yield payload
            # A manifest payload is a body with no opcode, so it never frames as a packet.
            if name == "beam_to_frontend.json":
                yield struct.pack(">I", len(payload)) + payload


def corpus_packets():
    for transcript in sorted(CORPUS.glob("*/*.json")):
        for step in json.loads(transcript.read_text()).get("steps", []):
            packets = [step["payload_base64"]] if "payload_base64" in step else []
            for encoded in packets + step.get("after_commands_base64", []):
                packet = base64.b64decode(encoded)
                yield packet
                yield struct.pack(">I", len(packet)) + packet


def main(argv):
    if len(argv) != 2:
        print(__doc__, file=sys.stderr)
        return 2
    dest = Path(argv[1])
    dest.mkdir(parents=True, exist_ok=True)
    seeds = {hashlib.sha1(data).hexdigest(): data for source in (golden_payloads(), corpus_packets()) for data in source}
    for name, data in seeds.items():
        (dest / name).write_bytes(data)
    if len(seeds) < 500:
        print(f"only {len(seeds)} seeds: the fixtures or the conformance corpus are missing", file=sys.stderr)
        return 1
    print(f"{len(seeds)} seeds in {dest}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
