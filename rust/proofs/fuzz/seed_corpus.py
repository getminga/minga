#!/usr/bin/env python3
"""Writes the fuzzer's seed corpus from the fixtures the wire and parser-core crates are tested against.

    rust/proofs/fuzz/seed_corpus.py [--target {wire,parser}] DEST

Every golden fixture payload (test/fixtures/protocol_golden/*.json) and every packet in the conformance corpus (test/conformance/corpus) becomes one file in DEST, named by the SHA-1 of its bytes as libFuzzer names its own inputs. Each BEAM packet is also written behind its 4-byte length prefix, so the stream path starts from real packets too. The seeds are built on every run and never committed, so they cannot drift from the fixtures.
"""

import argparse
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


def parser_payloads():
    fixtures = json.loads((GOLDEN / "beam_to_parser.json").read_text())
    payloads = []
    for fixture in fixtures:
        payload = base64.b64decode(fixture["payload"])
        payloads.append(payload)
        yield payload
        yield struct.pack(">I", len(payload)) + payload

    # Multi-command batched packets and multi-packet streams seed `split_commands`, `decode_packet`, and multi-step `ParserState` lifecycles.
    stream = bytearray()
    for start in range(0, len(payloads), 6):
        batch = b"".join(payloads[start : start + 6])
        framed = struct.pack(">I", len(batch)) + batch
        yield batch
        yield framed
        stream.extend(framed)
    if stream:
        yield bytes(stream)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--target", choices=("wire", "parser"), default="wire")
    parser.add_argument("dest", type=Path)
    args = parser.parse_args(argv[1:])

    args.dest.mkdir(parents=True, exist_ok=True)
    if args.target == "parser":
        sources = (parser_payloads(),)
        min_seeds = 50
    else:
        sources = (golden_payloads(), corpus_packets())
        min_seeds = 500

    seeds = {hashlib.sha1(data).hexdigest(): data for source in sources for data in source}
    for name, data in seeds.items():
        (args.dest / name).write_bytes(data)
    if len(seeds) < min_seeds:
        print(f"only {len(seeds)} seeds for {args.target}: the fixtures or the conformance corpus are missing", file=sys.stderr)
        return 1
    print(f"{len(seeds)} seeds for {args.target} in {args.dest}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
