# Rust proofs

This directory holds the machine-checked proofs of the Rust frontend's pure crates, the fuzz target that covers what the proofs do not reach, and the tools setup that runs both. It started as the proof trial from #5399, whose crates are still here. Since #5461 it also checks the real wire crate, `rust/minga-wire`.

## What is proved about `minga-wire`

**Aeneas** translates safe Rust into a pure Lean model, and the proofs in `aeneas/lean/MingaProofs/` are Lean theorems about that model. In the model an index past the end of a slice, an arithmetic overflow and a panic all make a function fail, and a theorem of the form `f x ⦃ r => P r ⦄` holds only when `f x` returns a value. So "returns a value on every input" rules out all three at once, and it is what "never panics and never reads past the end" means below.

`rust/proofs/check aeneas` translates the crate on every run and checks the proofs against that translation. The translation is not committed, because it belongs to the code: when the Rust changes, the unchanged proofs are checked against the new translation, and a proof that no longer holds fails the build.

| Theorem family | File | What is proved | What is assumed |
| --- | --- | --- | --- |
| Byte readers | `WireCodec.lean` | For every cursor, including one whose public `pos` is past the end: `read_u8`, `read_u16`, `read_u24`, `read_u32`, `read_u64`, `read_bytes`, `read_string8/16/32`, `skip`, `window`, `remaining`, `is_at_end` and `Cursor::new` return a value and leave `bytes` unchanged. A read that succeeds had all its bytes inside the slice and moved `pos` by exactly its width. A read that fails reports `UnexpectedEnd` and leaves `pos` no further than the end. A window is the same bytes cut off `len` past `pos`. | Nothing beyond the Aeneas model. |
| Packet framing | `WireFraming.lean` | For every stream and offset, `next_packet` returns a value, and a packet it returns starts four bytes after the offset, ends inside the stream and is at most 64 MiB. For every stream, `split_packets` returns a value and every packet it returns lies inside the stream. For every cursor, `next_section` returns a value, and a section it returns is a window of the cursor's bytes with the cursor moved past it by at least three bytes and not past the end. | Nothing beyond the Aeneas model. |
| Closed enums | `WireDecode.lean` | Every function in `generated/enums.rs` (`from_wire`, `to_wire` and the derived impls) returns a value on every input: 105 functions. | Nothing beyond the Aeneas model. |
| Generated decoders | `WireDecode.lean` | Every translated function in `generated/decode.rs` returns a value on every cursor: every enum reader, structure decoder, counted array loop, section decoder and opcode-body decoder, 269 functions. The theorems have no precondition. | The two standard-library models below. |

The generated families are not listed by hand. `prove_total` in `Total.lean` finds every translated function under a namespace, states its theorem and proves it from the theorems of the functions it calls, so a decoder a schema change adds is proved on the next run or the run fails naming it. `Audit.lean` then fails the build if any function in those families has no theorem, or if any theorem rests on an axiom other than Lean's three standard ones (`propext`, `Classical.choice`, `Quot.sound`). That rules out `sorry`, `bv_decide`, `native_decide` and a dependence on an untranslated function. No proof uses any of them.

### Assumptions

Everything the wire proofs take on trust is in `aeneas/lean/MingaProofs/Wire/FunsExternal.lean`, which is hand-written and committed.

- **The Aeneas model of Rust.** Aeneas's translation and its Lean library of the standard library (`Vec::push`, slice indexing, integer arithmetic and so on) say what the Rust does. In that model a `Vec` holds at most `usize::MAX` elements and `push` fails beyond that, where real Rust aborts on allocation failure first. The decoder proofs show a counted array never pushes more elements than its count.
- **Two standard-library functions Aeneas has no model of**, defined in `FunsExternal.lean`: `Option::<T>::default()` is `None`, and `Vec::<T>::default()` is the empty vector. The derived `Default` impls the decoders start from use them. (`Option::clone` and `Option::eq` are also defined there because the derived `Clone` and `PartialEq` impls refer to them; no proved function calls them.)
- **Nothing is assumed about untranslated functions of the crate.** They are axioms in `FunsExternal.lean` with no stated property, so a theorem that depended on one would fail the audit.

### What is not proved yet, and why

`aeneas/wire.charon` lists everything left out of the translation. The proofs for these wait on the code being reshaped, which the spec rule (`rust/AGENTS.md`) puts in a separate pull request from this directory. Until then the fuzz target below is their only cover.

**Aeneas rejects these functions as written.** Its loop translation accepts a function with one loop that is the last fallible step, whose body returns early at most once; the generated `read_array_*` functions have that shape and all translate.

| Function | Aeneas's error |
| --- | --- |
| `framing::known_end` | "Could not match the contexts": each arm of the `match framing` borrows the cursor, and the arms are joined before `cursor.pos` is read. |
| `framing::skip_sections` | "Early returns inside of loops are not supported yet": three early returns in the loop body after one before the loop. |
| `generated::decode::decode_gui_picker`, `decode_gui_gutter`, `decode_gui_surface_layout` | The same error, from the generator's sectioned-decoder template: one early return per section inside the loop. |
| `hand::gui_config_state::decode`, `gui_file_tree::decode`, `gui_indent_guides::decode`, `gui_menu_bar::decode`, `gui_status_bar::decode`, `gui_theme::decode`, `gui_window_content::decode`, `gui_window_rows_delta::decode`, `gui_window_viewport_delta::decode`, `gui_picker_preview::size_line`, `set_font_fallback::size`, `window_rows::read_splices` | The same error. |
| `hand::gui_agent_chat::read_completion_list` | "Returns inside of nested loops are not supported yet": a fallible read after the loop. |
| `hand::gui_split_separators::decode` | "Breaks to outer loops are not supported yet": two loops in one function. |
| `hand::gui_observatory::decode` | "found a loan and its corresponding borrow in the same region abstraction", in the `match id` that borrows `message` field by field inside the loop. |

**These translate, but their translation is exponential in size**, because each `if` that falls through to the next statement doubles what follows it:

| Function | Size |
| --- | --- |
| `generated::encode::encode_gui_gutter` (13 optional sections) | 410 MB of extracted code |
| `generated::encode::encode_gui_picker` | 21 MB |
| `hand::gui_resident_semantics::decode` (a run of `if flags & X != 0`) | 36 MB |

**Not translated because of what they call or how much memory they need:**

- `generated::command` (`decode_command`, `command_end`, `encode_command`) calls every function above, so nothing about it can be proved until they translate. `decode_command` alone takes about two minutes and 9 GB to translate.
- `framing::next_command` and `framing::split_commands` are translated but not proved, because they call `command_end`.
- The rest of `hand/` and `generated/encode.rs` translate today, but are left out until the functions above do, so the proofs land module by module with the audit covering each whole module.
- `outbound/` is left out for good. The crate has no decoder for a frontend-to-BEAM message, so there is nothing to round-trip, and translating `GuiAction::encode` alone needs more than 12 GB. Its encoders are checked against the BEAM's own decoder by the golden fixtures.
- The byte writers in `codec.rs` (`write_*`, `patch_len16`, `patch_len32`) translate but are not proved yet. They are the base of the encode-then-decode proofs, which wait on `generated/encode.rs`.

No encode-then-decode theorem is proved yet for the wire crate.

## The fuzz target

`fuzz/` is a `cargo fuzz` target, `decode`, for everything above that is not proved, and for everything that is. `fuzz/src/lib.rs` reads each input three ways so every decoder sees arbitrary bytes whether or not the framing around them is valid: as a stream (`split_packets`, then every packet), as one packet (`split_commands`, then `decode_command` on each command), and as an opcode byte and a body behind a correct length prefix. It also calls the offset-taking entry points at an offset in the middle, at the end and at `usize::MAX`.

A panic anywhere in the crate crashes the fuzzer, which is built with debug assertions and overflow checks. The harness also asserts what a frontend relies on when a call succeeds: packets and commands lie inside their input and follow one another, a decoded command ends where its framing says, and a command that has an encoder encodes to bytes that decode and encode to the same bytes again.

The seed corpus is built on every run by `fuzz/seed_corpus.py` from the golden fixture payloads (`test/fixtures/protocol_golden/`) and the packets in `test/conformance/corpus`, so it cannot drift from the fixtures. CI runs the target for `FUZZ_SECONDS` (300 seconds, set in `tools.env`) in the "Rust wire fuzz" job on every pull request that touches `rust/minga-wire`, the harness or the fixtures. A crash fails the job and uploads the input.

## The trial crates

The trial from #5399 is still checked, and its findings are in the comment on that ticket.

- `Frame.lean`: decoding a `begin_frame` payload never panics, never indexes past the end of the bytes and never overflows, for every byte slice (`frame.decode_begin_frame.never_panics`). Decoding what `encode_begin_frame` wrote gives back the same message (`frame.begin_frame_roundtrip`). The decoder also accepts exactly the 13-byte payloads that start with opcode `0x10` (`frame.decode_begin_frame.spec`).
- `Splice.lean`: splicing rows into a slice gives the same list as `take start ++ inserted ++ drop (start + delete)`, or `OutOfRange` when `start + delete` is past the end, and never panics (`splice.splice_rows.spec`).
- `Codec.lean`: the byte cursor and the big-endian `u32` reader and writer the two proofs above build on.

The Rust they check is `aeneas/trial/`. `aeneas/imbl_trial/` is the same row splice over `imbl::Vector`. Aeneas cannot see inside `imbl`, so it is not proved; its test checks that it returns the same rows as the proved `Vec` splice for every input up to six rows.

**Anneal** verifies Rust against a Lean specification of its compiled MIR and prints a receipt. `anneal/status/` proves that `status_is_current` returns `true` exactly when the status carries the current generation and the awaited frame sequence, always returns, and has no undefined behavior, for every input. The specification is `anneal/status/proof/Spec.lean` and the proof is `anneal/status/proof/Proof.lean`. It stays the single Anneal canary.

## Running the checks

The tool versions are pinned in `tools.env`, and CI runs the same commands in the "Rust proofs (Aeneas)", "Rust proofs (Anneal)" and "Rust wire fuzz" jobs.

```sh
rust/proofs/check install   # the pinned stable Rust, Aeneas with its Charon, Charon's rustc nightly, elan, cargo-anneal and its toolchain, cargo-fuzz
rust/proofs/check tests     # the trial crates' Rust tests, including the imbl equivalence test
rust/proofs/check aeneas    # translate minga-wire and the trial crate to Lean and check the Lean proofs
rust/proofs/check anneal    # verify the Anneal proof and print its receipt
rust/proofs/check fuzz      # build the seed corpus and fuzz the decoders for FUZZ_SECONDS; `check fuzz 3600` runs for an hour
```

`check aeneas` fails if Aeneas cannot translate a function that `aeneas/wire.charon` does not leave out. That is deliberate: such a function would otherwise become an axiom nobody wrote down. To see whether a change to the wire crate still translates, run `rust/proofs/check aeneas`. A function `aeneas/wire.charon` leaves out is not looked at, so to try a reshape of one of those, run Charon and Aeneas by hand without its line: `charon cargo --preset=aeneas --dest-file wire.llbc` in `rust/minga-wire` (add `--opaque` for the three exponential functions above and for `minga_wire::outbound`, or it runs out of memory), then `aeneas -backend lean -dest out -split-files wire.llbc`, both from `~/.local/share/minga-proof-tools/aeneas-*`. Every `[Error]` line names a function Aeneas rejected.

When you write a proof, `prove_total_report ns` in a scratch Lean file lists the functions under `ns` that `prove_total` cannot prove yet without stopping at the first.

The tools install under `~/.local/share/minga-proof-tools` (set `MINGA_PROOF_TOOLS` to move them), the Anneal toolchain under `~/.cache/anneal`, and Lean and Mathlib through elan and Lake. Together they take about 17 GB, most of it Mathlib's build cache and the Anneal toolchain. The proof tools run on x86-64 Linux; Anneal runs nowhere else.

To change a tool version, update `tools.env`, and for Aeneas also `aeneas/lean/lakefile.toml`, `aeneas/lean/lean-toolchain` and `aeneas/lean/lake-manifest.json` (run `lake update` in `aeneas/lean`). `rust/proofs/check aeneas` fails if the Lean pins disagree with `tools.env`.
