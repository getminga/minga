# Rust proofs

This directory holds the machine-checked proofs of the Rust frontend's pure crates, and the tools setup that checks them. Today it holds the proof trial from #5399: small crates shaped like the future `minga-wire` and `minga-model` crates, proved with Aeneas and Anneal, so the real crates can be written to be provable from the start. The findings and the recommendation for which tool proves which property are in the comment on #5399.

## What is proved

**Aeneas** translates safe Rust into a pure Lean model, and the proofs in `aeneas/lean/MingaProofs/` are Lean theorems about that model.

- `Frame.lean`: decoding a `begin_frame` payload never panics, never indexes past the end of the bytes and never overflows, for every byte slice (`frame.decode_begin_frame.never_panics`). Decoding what `encode_begin_frame` wrote gives back the same message (`frame.begin_frame_roundtrip`). The decoder also accepts exactly the 13-byte payloads that start with opcode `0x10` (`frame.decode_begin_frame.spec`).
- `Splice.lean`: splicing rows into a slice gives the same list as `take start ++ inserted ++ drop (start + delete)`, or `OutOfRange` when `start + delete` is past the end, and never panics (`splice.splice_rows.spec`).
- `Codec.lean`: the byte cursor and the big-endian `u32` reader and writer the two proofs above build on.
- `Audit.lean` fails the build if any headline theorem depends on an axiom other than Lean's three standard ones, so a `sorry` or a native-code `bv_decide` cannot slip in.

The Rust they check is `aeneas/trial/`. The translation in `aeneas/lean/MingaProofs/Trial/` is generated on every run and is not committed, because it belongs to the code: when the Rust changes, the unchanged proofs are checked against the new translation.

`aeneas/imbl_trial/` is the same row splice over `imbl::Vector`. Aeneas cannot see inside `imbl`, so it is not proved; its test checks that it returns the same rows as the proved `Vec` splice for every input up to six rows.

**Anneal** verifies Rust against a Lean specification of its compiled MIR and prints a receipt. `anneal/status/` proves that `status_is_current` returns `true` exactly when the status carries the current generation and the awaited frame sequence, always returns, and has no undefined behavior, for every input. The specification is `anneal/status/proof/Spec.lean` and the proof is `anneal/status/proof/Proof.lean`.

## Running the proofs

The tool versions are pinned in `tools.env`, and CI runs the same commands in the "Rust proofs (Aeneas)" and "Rust proofs (Anneal)" jobs.

```sh
rust/proofs/check install   # the pinned stable Rust, Aeneas with its Charon, Charon's rustc nightly, elan, cargo-anneal and its toolchain
rust/proofs/check tests     # the trial crates' Rust tests, including the imbl equivalence test
rust/proofs/check aeneas    # translate the trial crate to Lean and check the Lean proofs
rust/proofs/check anneal    # verify the Anneal proof and print its receipt
```

The tools install under `~/.local/share/minga-proof-tools` (set `MINGA_PROOF_TOOLS` to move them), the Anneal toolchain under `~/.cache/anneal`, and Lean and Mathlib through elan and Lake. Together they take about 17 GB, most of it Mathlib's build cache and the Anneal toolchain. Both tools run on x86-64 Linux; Anneal runs nowhere else.

To change a tool version, update `tools.env`, and for Aeneas also `aeneas/lean/lakefile.toml`, `aeneas/lean/lean-toolchain` and `aeneas/lean/lake-manifest.json` (run `lake update` in `aeneas/lean`). `rust/proofs/check aeneas` fails if the Lean pins disagree with `tools.env`.
