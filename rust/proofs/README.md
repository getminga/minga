# Rust proofs

This directory holds the machine-checked proofs of the Rust frontend's pure crates, the fuzz target that covers what the proofs do not reach, and the tools setup that runs both. It started as the proof trial from #5399, whose crates are still here. Since #5461 it also checks the real wire crate, `rust/minga-wire`.

## What is proved about `minga-wire`

**Aeneas** translates safe Rust into a pure Lean model, and the proofs in `aeneas/lean/MingaProofs/` are Lean theorems about that model. In the model an index past the end of a slice, an arithmetic overflow and a panic all make a function fail, and a theorem of the form `f x ⦃ r => P r ⦄` holds only when `f x` returns a value. So "returns a value on every input" rules out all three at once, and it is what "never panics and never reads past the end" means below.

`rust/proofs/check aeneas` translates the crate on every run and checks the proofs against that translation. The translation is not committed, because it belongs to the code: when the Rust changes, the unchanged proofs are checked against the new translation, and a proof that no longer holds fails the build.

| Theorem family | File | What is proved | What is assumed |
| --- | --- | --- | --- |
| Byte readers | `WireCodec.lean` | For every cursor, including one whose public `pos` is past the end: `read_u8`, `read_u16`, `read_u24`, `read_u32`, `read_u64`, `read_bytes`, `read_string8/16/32`, `skip`, `window`, `remaining`, `is_at_end` and `Cursor::new` return a value and leave `bytes` unchanged. A read that succeeds had all its bytes inside the slice and moved `pos` by exactly its width. A read that fails reports `UnexpectedEnd` and leaves `pos` no further than the end. A window is the same bytes cut off `len` past `pos`. | Nothing beyond the Aeneas model. |
| Byte writers | `WireWriters.lean` | `write_u16`, `write_u24`, `write_u32`, `write_u64`, `write_bytes`, `write_count_u8/16/32` and `write_string8/16/32` return a value and grow the vector by exactly the bytes they write, whenever those bytes fit in a vector. `patch_len16` and `patch_len32` return a value on every vector and every offset, including an offset past the end, and leave the length unchanged. | That the output stays under `usize::MAX` bytes, which is a hypothesis of each writer theorem. In the model `push` fails there; real Rust aborts on allocation failure long before. |
| Packet framing | `WireFraming.lean` | For every stream and offset, `next_packet` returns a value, and a packet it returns starts four bytes after the offset, ends inside the stream and is at most 64 MiB. For every stream, `split_packets` returns a value and every packet it returns lies inside the stream. For every cursor, `next_section`, `skip_section`, `skip_sections` and `skip_body` return a value and never move the cursor past the end of its bytes. `known_end` returns a value on every packet, offset, opcode and framing, and an end it returns is past the opcode byte and its length field, and inside the packet whenever the opcode byte is. | Nothing beyond the Aeneas model. |
| Command framing | `WireCommand.lean` | For every packet and offset, `command_end` returns a value, and an end it returns for an offset inside the packet is past the offset and inside the packet. `next_command` returns a value, and a command it returns is not empty and lies inside the packet. `split_commands` returns a value on every packet, and every command it returns lies inside the packet. The two opcode tables in `generated/opcodes.rs` return a value for every byte. | Nothing beyond the Aeneas model. |
| Closed enums | `WireDecode.lean` | Every function in `generated/enums.rs` (`from_wire`, `to_wire` and the derived impls) returns a value on every input. | Nothing beyond the Aeneas model. |
| Generated decoders | `WireDecode.lean` | Every function in `generated/decode.rs` returns a value on every cursor: every enum reader, structure decoder, counted array loop, section decoder, sectioned-message decoder and opcode-body decoder, 282 functions. The theorems have no precondition. | The standard-library models below. |
| Hand-written decoders | `WireHand.lean`, `WireHandSections.lean` | Every function under `src/hand/`, 375 of them, returns a value. A decoder that takes a cursor has a theorem with no precondition, and it does not move the cursor past the end of its bytes. A helper that takes offsets into a slice (`gui_status_bar::read_agent_body`, for one) is proved for offsets inside the slice, and its callers are proved to pass such offsets. | The standard-library models below. |
| Command decoder | `WireCommand.lean` | `decode_command` returns a value on every packet and every offset, for every opcode byte: it reaches every `decode_*_command` wrapper, and each of those is proved for an offset inside the packet, which is the only way `decode_command` calls it. | The standard-library models below. |
| Encode then decode | `WireRoundTrip.lean` | For all 26 messages `encode_command` can write, and for every structure, enum and counted array inside them: if `encode_x value out` returns `Ok`, the bytes it appended to `out`, wherever they sit in a slice and whatever follows them, are read by `decode_x` as `value`, and the decoder stops just past them. Six of the 26 are proved for the values their decoder can return, which is the right statement for them; see below. | See "Limits of the encode-then-decode theorems" below. |

No family is listed by hand. `prove_total` in `Total.lean` finds every translated function under a namespace, states its theorem and proves it from the theorems of the functions it calls; `prove_command_decoders` does the same for the command wrappers and `prove_round_trips` for the encoders. So a decoder or message a schema change adds is proved on the next run, or the run fails naming it. `Audit.lean` then fails the build if any function under `codec`, `framing`, `generated::enums`, `generated::opcodes`, `generated::decode` or `hand` has no theorem, or if any theorem rests on an axiom other than Lean's three standard ones (`propext`, `Classical.choice`, `Quot.sound`). `prove_round_trips` checks the same for each theorem it writes. That rules out `sorry`, `bv_decide`, `native_decide` and a dependence on an untranslated function. The build also runs with `--wfail`, so a warning fails it.

No decoder is left untranslated. Every function of `codec.rs`, `framing.rs`, `generated/` and `hand/` is in the translation, and every decoder among them has a theorem.

### Three functions with a weaker statement

A decoder's theorem normally also says the cursor only moves forward. Three functions are proved to return a value and to keep the cursor inside its bytes, without that promise, because they set `cursor.pos` from a length they read: `hand::window_rows::decode_window_section`, `hand::gui_agent_chat::read_section_body` and `hand::gui_status_bar::decode_section`. Nothing that calls them needs the stronger statement, and the build prints their names each run.

### Assumptions

Everything the wire proofs take on trust is in `aeneas/lean/MingaProofs/Wire/FunsExternal.lean`, which is hand-written and committed, and in `aeneas/wire.charon`, which lists what is left out of the translation.

- **The Aeneas model of Rust.** Aeneas's translation and its Lean library of the standard library (`Vec::push`, slice indexing, integer arithmetic and so on) say what the Rust does. In that model a `Vec` holds at most `usize::MAX` elements and `push` fails beyond that, where real Rust aborts on allocation failure first. The decoder proofs show a counted array never pushes more elements than its count.
- **Standard-library functions Aeneas has no model of**, defined in `FunsExternal.lean`: `Option::<T>::default()` is `None`; `Vec::<T>::default()` is the empty vector; `Result::is_err` and `Result::ok` are what their names say; and `Vec::reserve` returns the vector unchanged, because the model does not track capacity. `Vec::extend_from_slice` on bytes is proved from the Aeneas library to append the slice (`WireCodec.lean`). `Option::clone` and `Option::eq` are also defined there because derived impls refer to them; no proved function calls them.
- **Two derived `==` impls are axioms with no stated property**: `PartialEq` for `Command` and for `hand::gui_config_state::OptionValue`. Their Lean does not elaborate (`wire.charon` says why), no decoder calls them, and the audit would fail any theorem that depended on one.
- **`outbound/` is not translated.** It holds the frontend-to-BEAM encoders. The crate has no decoder for those messages, so there is nothing to decode or round-trip, and translating `GuiAction::encode` alone needs more than 12 GB. The golden fixtures check its encoders against the BEAM's own decoder.
- **Formatting impls (`Debug`, `Display`, `Error`) are left out.** No decoder calls them and Aeneas has no model of `core::fmt`.

### Limits of the encode-then-decode theorems

- **They are about the runs that return `Ok`.** An encoder returns `Err(TooLarge)` when a count or length does not fit its field, and in the model it has no result when the output would pass `usize::MAX` bytes. Neither case has bytes to decode. The byte writers are proved to return while their bytes fit; the generated encoders are not separately proved to return.
- **They are at the level of the message body**: `decode_x` after `encode_x`. The step from there to `decode_command` after `encode_command`, through the opcode byte and the command framing, is not proved. The fuzz target checks it, by asserting that a decoded command which has an encoder encodes to bytes that decode to the same command.
- **Some are proved for the values the decoder can return**, stated as the hypothesis `Produced decode_x value` ("some run of `decode_x` returned `value`"). That is the right statement for them, not a gap. Each writes some fields only when an earlier field says so (`visible == 1`, for one), and the decoder gives the fields that were not written their defaults. So a value with `visible = 0` and a non-default field does not round-trip, and the theorem would be false without the hypothesis. A value that came from the decoder always satisfies it, so decode, encode, decode always gives the first decode's value. The structures are `git_toast`, `gui_act_menu`, `gui_agent_queue`, `gui_completion`, `gui_git_status`, `gutter_entry`, `gui_picker_load_status` and `gui_window_content_selection`. Anything that holds one carries the same hypothesis about itself: the array of `gutter_entry` and the two `gui_gutter` section bodies made of it, `gui_gutter` (through its `entries` and `resident_overrides` sections) and `gui_picker` (through its `load_status` section). For those the proof first shows that every such part of a value the outer decoder returned is a value the inner decoder returned (`readArray.produced`, `decode_gui_gutter.produced_entries` and the like). Of the 26 messages `encode_command` writes, six have the hypothesis: `gui_act_menu`, `gui_agent_queue`, `gui_completion`, `gui_git_status`, `gui_gutter` and `gui_picker`. The other 20 are proved for every value. The build prints the list of conditional encoders on each run.
- **The sectioned messages (`gui_gutter`, `gui_picker`, `gui_surface_layout`) are proved through their in-place patching.** Their encoders push a placeholder section count and placeholder section lengths, then overwrite them (`patch_len16`, `patch_len32`, an indexed store for the count). `codec.patch_len16.patched` and `codec.patch_len32.patched` say what the bytes are after a length is patched in, `SecAcc.finish` does the same for the count, and the section decoder and its loop are then run over those bytes. Each optional section is proved for both cases, present and absent.
- **`prove_round_trips` and `prove_sectioned_round_trips` have no exception list.** A new encoder with a decoder is proved on the next run, or the run fails naming it.

## The fuzz target

`fuzz/` is a `cargo fuzz` target, `decode`. It checks on real compiled code what the proofs show about the model, and it is the only cover for what the proofs leave out: the command-level round trip through `encode_command` and `decode_command`. `fuzz/src/lib.rs` reads each input three ways so every decoder sees arbitrary bytes whether or not the framing around them is valid: as a stream (`split_packets`, then every packet), as one packet (`split_commands`, then `decode_command` on each command), and as an opcode byte and a body behind a correct length prefix. It also calls the offset-taking entry points at an offset in the middle, at the end and at `usize::MAX`.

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

`check aeneas` fails if Aeneas cannot translate a function that `aeneas/wire.charon` does not leave out. That is deliberate: such a function would otherwise become an axiom nobody wrote down. To see whether a change to the wire crate still translates, run `rust/proofs/check aeneas`. To see Aeneas's own errors, run the two steps by hand: `charon cargo --preset=aeneas --dest-file wire.llbc` in `rust/minga-wire` with the flags from `aeneas/wire.charon` (without `--opaque minga_wire::outbound` it runs out of memory), then `aeneas -backend lean -dest out -split-files wire.llbc`, both from `~/.local/share/minga-proof-tools/aeneas-*`. Every `[Error]` line names a function Aeneas rejected.

When you write a proof, `prove_total_report ns` in a scratch Lean file lists the functions under `ns` that `prove_total` cannot prove yet without stopping at the first.

The tools install under `~/.local/share/minga-proof-tools` (set `MINGA_PROOF_TOOLS` to move them), the Anneal toolchain under `~/.cache/anneal`, and Lean and Mathlib through elan and Lake. Together they take about 17 GB, most of it Mathlib's build cache and the Anneal toolchain. The proof tools run on x86-64 Linux; Anneal runs nowhere else.

To change a tool version, update `tools.env`, and for Aeneas also `aeneas/lean/lakefile.toml`, `aeneas/lean/lean-toolchain` and `aeneas/lean/lake-manifest.json` (run `lake update` in `aeneas/lean`). `rust/proofs/check aeneas` fails if the Lean pins disagree with `tools.env`.
