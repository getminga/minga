# The reference model of the committed frontend state

This crate (`minga-reference`) is the spec for `rust/minga-model`, the state crate of the Rust GTK frontend. It holds a deliberately simple model of the state a frontend commits frame by frame, a generator of frame sequences, and a harness that drives any other implementation beside the model and compares the two after every frame.

It is a spec, so the spec rule in `rust/AGENTS.md` applies: it lands before the code it checks, the person who writes the state crate does not edit it, and the CI job "Spec and code stay apart" fails a pull request that changes this directory together with `rust/minga-model/src`. If you think a rule here is wrong, say so to the owner; do not change the rule in the pull request that changes the code.

The crate depends only on `minga-wire`. It must never depend on `minga-model`. The state crate takes it as a dev-dependency.

## What is in it

| Module | What it holds |
| --- | --- |
| `state` | The neutral form: the committed state as plain data, with `Vec`s and whole copies and nothing shared. |
| `frame` | One frame as the commands between `begin_frame` and `commit_frame`, how a packet splits into frames, and the three statuses. |
| `reference` | `decide`, the one function that says what a frame does, and `Reference`, which holds the committed state. |
| `window`, `rows` | What each of the four window commands does to a window, and the rules for rows, splices, hidden rows and resident stores. |
| `semantics` | What a `gui_resident_semantics` (0xA9) does to the semantics a resident window holds beside its rows. |
| `harness` | The `FrameModel` trait and the comparison with the reference. |
| `generate` | The generator of valid and invalid frame sequences. |
| `bugs` | One test per state-related bug configuration in `specs/frame-protocol/bugs/`, and the `frame_model_tests!` macro. |
| `corpus` | The replay of `test/conformance/corpus`. |
| `build` | Builders for window commands, which go through the real decoder. |

## How the state crate uses it

Implement `FrameModel` for the state type, in a test:

```rust
impl minga_reference::harness::FrameModel for MyState {
    fn new() -> Self { /* nothing committed, nothing retained */ }
    fn apply(&mut self, frame: &Frame) -> Option<Status> { /* whole or not at all */ }
    fn committed(&self) -> Committed { /* the committed state as plain data */ }
}

minga_reference::frame_model_tests!(MyState);
```

The macro expands to nine tests: the seven bug-configuration tests, `matches_the_reference_on_generated_frames` (400 generated sequences of 60 frames, compared after every frame) and `replays_the_conformance_corpus`. When the generated comparison fails it prints the seed, the frame where the two parted, what differed, and the frames that lead there, after removing every frame the failure does not need.

`tests/reference.rs` runs the same nine tests on the reference. `tests/broken_copies.rs` runs the harness on eleven copies of the reference with one deliberate mistake each, and checks that each is caught. `tests/generator.rs` checks that the generator reaches every rule below. `tests/rules.rs` pins the rules one by one.

## The state

`Committed` holds four things, and a frame replaces all of it or none of it:

- **The frame identity:** the generation and `frame_seq` of the committed frame, or nothing before the first frame. The last applied `frame_seq` a status reports is this `frame_seq`, or 0.
- **The theme:** one colour per slot, the last `gui_theme` applied.
- **The fonts:** every font a `register_font` has registered, by id.
- **The retained windows:** by window id. Each has its content epoch, its store mode (windowed, resident, or wrapped resident), its rows, its hidden rows, its cursor and `scroll_left`, and the sections 0x03 to 0x0A (selection, search matches, diagnostic ranges, document highlights, annotations, pane geometry, cursorline, scroll presentation). A resident window may also hold semantics, which is what the last `gui_resident_semantics` left: its revisions, its row count and boundary row ids, the cursor, cursorline and selection, the guide configuration, and one indent-guide level per row.

Lists are kept in ascending id order so two states are equal exactly when they hold the same things.

## What one frame does

`reference::decide` checks a frame in this order. The first check that fails decides the frame, and a frame that fails changes nothing: not the windows, not the theme, not the fonts, not the `frame_seq`.

1. **Generation.** A frame whose generation is lower than the committed one is dropped. No status is sent, whatever else is wrong with the frame.
2. **The transaction is whole.** A frame cut short by the end of its packet or by another `begin_frame` is rejected with `truncation`. A frame with a command that did not decode is rejected with `decode_failure`. A frame whose `commit_frame` names another `frame_seq` is rejected with `commit_sequence_mismatch`.
3. **The frame is new.** A `frame_seq` that is not greater than the committed one is rejected with `frame_sequence_not_increasing`, in the committed generation and in a newer one.
4. **The base is the committed frame.** A delta (`base_frame_seq` not 0) whose base is not the committed `frame_seq`, or that arrives before any frame is committed, is rejected with `base_sequence_mismatch`.
5. **Every command stages.** The frame works on its own copy of the state. A keyframe's copy starts with no windows, whatever is retained and whatever kind the retained windows were; the theme and the fonts are kept, because a font registration is sent once per connection. Commands are staged in order, and the first fault stops the frame.
6. **The finished state is valid.** A keyframe must have carried a `gui_theme` (`missing_theme`), even when a theme is committed. A `gui_theme` in the frame must have all 78 required slots (`incomplete_theme`). Every window a `gui_gutter`, `gui_indent_guides` or `gui_text_presentation` names must be held (a missing reference, for the lowest such id). Every resident window must be a valid final store (`invalid_retained_rows`). The semantics of every window that holds some must describe its rows, and no window may still owe a `gui_resident_semantics` (`invalid_retained_rows`, see "Resident rows and their semantics"). Every span must name font 0 or a registered font (`missing_font_resource`).

A frame that passes is published: the copy becomes the committed state under the frame's generation and `frame_seq`, and `frame_applied` is the answer. `frame_applied` is built in that one place and nowhere else.

A **missing reference** is a command that needs a window the frame does not hold, or a ref entry for a row the window does not hold with that row id and content hash. In a delta it is answered with `window_ref_miss` for that window, and the BEAM replaces the window on the same base. In a keyframe it is a rejection with `missing_window_reference` (reason 7).

This is one place where the reference does not do what the macOS frontend does. macOS answers a missing reference with `window_ref_miss` in a keyframe too (`macos/Sources/Renderer/CommandDispatcher.swift`, where a `missingWindowReference` rejection is turned into the miss whatever the base). The reference rejects instead for two reasons. A reference miss asks the BEAM to replace one window on the same base, and a keyframe has no base and already carries every window, so there is nothing to replace on. And the TLA+ model only lets the Rust client answer a delta with a miss (`ClientApply("refmiss")` requires `f.b # 0`), so a miss for a keyframe would be a behaviour no check has explored. The BEAM recovers from the rejection with a new keyframe.

Every status carries the generation and `frame_seq` of the frame it answers. A rejection and a reference miss also carry the committed `frame_seq` as it was before the frame, and every rejection has the retryable disposition.

## Window commands

- **`gui_window_content` (0x80)** replaces the window whole, or adds it. Nothing of a window that had the same id survives, whatever its epoch or store mode was, so this is how a window switches kind inside a delta frame. Header flag 0x04 makes an unwrapped resident store and 0x08 a wrapped one. It is `invalid_retained_rows` when the header or the row section is missing, when both resident flags are set, when the scroll presentation is for another window or epoch, or when the rows or hidden rows are not valid for the store mode.
- **`gui_window_viewport_delta` (0xA1)** carries a complete row snapshot of refs and full rows for a retained window with the same content epoch. Another epoch is `window_epoch_mismatch`. A wrapped resident store takes no snapshot (`invalid_retained_rows`).
- **`gui_window_rows_delta` (0xA2)** carries splices (section 0x0B) or the legacy snapshot (section 0x02), exactly one of them. Faults in the splice form are `invalid_row_splice`; faults in the snapshot form are `invalid_retained_rows`.
- **`gui_window_overlay_delta` (0xA0)** sets the cursor and the cursorline of a retained window with the same content epoch, and on a resident window the document highlights (its hover source). It keeps the rows and the hidden rows.

## Resident rows and their semantics

A resident window has two stores: its rows, and the semantics `gui_resident_semantics` (0xA9) sends for them. A frame must leave the two describing the same rows, so some row commands oblige the frame to carry an 0xA9 for the same window after them. Every fault here is `invalid_retained_rows`. The rules are the macOS frontend's (`PreparedFrameTransaction.swift`).

- **A wrapped resident window is never committed without semantics.** A `gui_window_content` with the wrapped flag owes a keyframe 0xA9 (mode 0) later in the same frame. A `gui_window_rows_delta` that splices a wrapped window owes a delta 0xA9 (mode 1) whose splices match the row splices one for one: the same start, the same delete count, and an insert count equal to the number of inserted entries. A second spliced row delta for the window before that 0xA9 is invalid. A splice section with no splices changes no rows and owes nothing. An 0xA9 for a wrapped window that owes nothing must have no splices.
- **An unwrapped resident window owes semantics only once it has had some.** If the window held semantics when the frame began, or got some earlier in the frame, every `gui_window_content`, `gui_window_viewport_delta` and `gui_window_rows_delta` for it owes an 0xA9 of either mode. A window that never had semantics owes none.
- **A keyframe owes nothing to what was retained.** It starts with no windows and no semantics, so a window id that held semantics may come back as an unwrapped resident window with none. This is #3886: a frontend that remembered the old semantics refused that keyframe and every keyframe after it. In a delta the same change is refused, and this is the "delta that switches a window's kind" of the TLA+ model's `ContentValid`.
- **A windowed window has no semantics.** A `gui_window_content` that makes a window windowed drops them and owes nothing.
- **An 0xA9 names a window the frame holds**, which is resident. A window that is missing makes the frame invalid; it is not a missing reference.
- **An 0xA9 must be valid for the rows as staged** (`semantics::apply_semantics`): the window's content epoch, its row count (at most 65,536), the row ids of its first and last rows, a revision greater than 0, a tab width greater than 0, ascending guide columns, and a cursor, cursorline and selection inside the rows. A keyframe has base revision 0, a row revision greater than 0, no splices, one guide replacement covering every row, and whole diagnostics and annotations. A delta needs held semantics of the same epoch at exactly its base revision, a greater result revision, a row revision that is the held one plus 1 when it has splices and the held one when it has none, splices that are ordered, apart and not empty and that turn the held row count into the new one, and guide replacements that leave every row with a level.
- **At the end of the frame** the semantics of every window describe its rows (epoch, row count, first and last row id), and no window still owes an 0xA9.

`reference::decide_with` takes a `Pairing` argument that turns these rules off. It has two users: one broken copy in `tests/broken_copies.rs`, and the corpus replay, which uses it only to see whether a bare command lands in a wrapped store before it builds the frame, and then judges that frame with the rules on.

Rules for rows:

- **Refs resolve against the base.** Every ref of a command is resolved against the window's rows as they were before that command, by row id and content hash. A ref keeps the retained row exactly, so a ref may name a row an earlier splice of the same command deletes.
- **Splices.** `base_row_count` must be the window's row count. Splices are in ascending order and do not touch: each starts after the end of the one before it. Deleted ranges lie inside the base. The result must have `result_row_count` rows.
- **Valid rows.** A normal row counts 1 source line, a fold header 1 or more, and a virtual line, a block decoration and a wrap continuation 0. Row ids are unique in a window. In a windowed store `buf_line` never goes down. An unwrapped resident store has no wrap continuation and no fold header of more than one line.
- **Resident source lines.** In a resident store the committed `buf_line` of every row is derived from the source-line counts, whatever the row was sent with.
- **Hidden rows.** Only an unwrapped resident store may carry the section (0x0D). Ranges hide at least one row, never row 0, are ascending with a visible row between them, and lie inside the store. A row command that leaves the section out shows every row again.
- **Resident stores** need pane geometry whose row and line totals match the rows, and an anchor that names a row that is not hidden. A wrapped one also needs a scroll presentation with the wrapped flag whose anchor equals the geometry's.

## Decisions the state crate inherits

The ticket asked the reference to decide these and write them down.

- **Sections 0x03 to 0x0A on a row delta (A1 and A2).** They are replaced, not merged. A section the delta carries replaces the window's; a section it leaves out is emptied (no selection, no matches, no diagnostics, no highlights, no annotations, no cursorline, no scroll presentation). A selection of type 0 is no selection. Pane geometry (0x08) is the one exception: a delta that leaves it out keeps the window's geometry, and the kept geometry must still count the new rows. This is what the macOS frontend does.
- **Hidden rows (0x0D) on a row delta** follow the same rule: absent means none hidden.
- **The content epoch on a delta.** A delta for another epoch rejects the whole frame with `window_epoch_mismatch`. The text for 0xA0 in `docs/GUI_PROTOCOL.md` says a client ignores such a delta; the macOS frontend rejects the frame, the corpus (`recovery/stale_epoch_after_recovery`) expects reason 8, and the reference follows them.
- **Reasons for content faults.** Every fault in a 0x80, an A1 or a legacy A2 snapshot is `invalid_retained_rows`, and every fault in an A2 splice is `invalid_row_splice`. `decode_failure` is only for a frame the wire crate could not decode. The macOS decoder reports a few of these as `decode_failure` because it checks them while decoding; the Rust wire crate does not check them, so here they are content faults.
- **Fonts.** A font may be registered anywhere in the frame that first uses it. The rule is about the finished state: every span names font 0 or a registered font.
- **Repeated chat sections, unchecked tool-call state, and approval-card status bytes.** The reference holds no agent chat content, so it places no rule on them: a frame is never rejected for them here, and they are not in the neutral form. The state crate must still keep whatever it does with them out of the committed state the trait reads back, and the ticket for the chat surface owns their policy.

## Every rule and reason: implemented or not modelled

Validation rules of `specs/frame-protocol/FrameProtocol.tla`:

| Rule in the model | Here |
| --- | --- |
| `Outcome`: `fHas /\ f.g < fGen` is a drop | Implemented, check 1. |
| `Outcome`: `fHas /\ f.s <= fSeq` is a reject (macOS and Rust) | Implemented, check 3. |
| `Outcome`: `f.b # 0 /\ ~(fHas /\ f.b = fSeq)` is a reject | Implemented, check 4. |
| `Outcome`: `~ContentValid(f)` is a reject | Implemented as checks 5 and 6. |
| `ContentValid`: a delta that switches a window's kind is rejected (`Shape(f.iid) = Shape(fIid)`) | Implemented: a delta cannot give new rows to a window that holds resident semantics without new semantics, and cannot bring rows that do not fit the retained store mode. `bug_3886_keyframes_rejected_forever` has both. |
| `ContentValid`: a keyframe starts from an empty set (`KeyframeStartsEmpty`) | Implemented, check 5. |
| `Publish` replaces the whole committed frame; `MarkRejected` changes nothing (`RejectPublishesNothing`) | Implemented: the state is written in one place. |
| `ClientApply("refmiss")`: a valid delta may be answered with a reference miss, which changes nothing | Implemented for deltas. A keyframe gets a rejection instead. |
| `Applied(g, s)`, `Rejected(g, s, fSeq)`, `RefMiss(g, s, fSeq)` carry the frame's numbers and the committed `frame_seq` | Implemented. |
| `ClientAcknowledge`: the status comes from the result of the apply (`AckAfterPublish`) | Implemented as far as a state can: `apply` returns the status of what it did. That the status is queued only after the publish and before the frame's effects is the GTK crate's ordering, not modelled. |
| A Rust process that starts again has nothing committed (the restart cases, `rust-keeps-pipes-across-manager-restart.cfg`) | Implemented as `FrameModel::new`: a new state holds nothing. Ending the process when the manager restarts is the GTK crate's job. |
| The reader, the one-frame slot, admission, the writer, credit, leases, recovery requests and every BEAM-side action | Not modelled. They are about threads, pipes and the BEAM, and this crate models one state applying one frame at a time. |

`ContentValid` in the model is an abstraction: a delta whose "shape" differs from the committed one is rejected, and a keyframe never is for what was retained. The real rule behind it is the pairing in "Resident rows and their semantics".

`frame_rejected` reasons the wire crate can encode (`FrameRejectionReason`):

| Reason | Here |
| --- | --- |
| 1 `truncation` | Implemented, check 2. |
| 2 `commit_sequence_mismatch` | Implemented, check 2. |
| 3 `frame_sequence_not_increasing` | Implemented, check 3. |
| 4 `base_sequence_mismatch` | Implemented, check 4. |
| 5 `missing_theme` | Implemented, check 6. |
| 6 `incomplete_theme` | Implemented, check 6. |
| 7 `missing_window_reference` | Implemented, for a keyframe. In a delta the same fault is `window_ref_miss`. |
| 8 `window_epoch_mismatch` | Implemented, the three delta commands. |
| 9 `invalid_retained_rows` | Implemented. |
| 10 `missing_font_resource` | Implemented, check 6. |
| 11 `transcript_desync` | Not modelled. It is about the agent transcript (0x86), and no agent chat content is in the neutral form. |
| 12 `decode_failure` | Implemented, for a frame whose bytes did not decode (`FrameEnd::DecodeFailure`). The harness cannot hand a model an undecodable command, so it says so in the frame's end. |
| 13 `out_of_transaction_command` | Not modelled. The trait applies frames, and a command outside a frame never reaches it. Refusing such commands is the job of the code that splits packets into frames. |
| 14 `invalid_row_splice` | Implemented. |
| 15 `resource_policy` | Not modelled. The limits (frame bytes, counts, memory) are a policy of the app, not a property of the committed state. |
| 255 `unknown` | Not modelled. A frontend never sends it; it is what a decoder reports for a reason it does not know. |

Every rejection here has disposition 1 (retryable), which is what the corpus records for each of these reasons. The other dispositions are not modelled.

## Not modelled

- **Commands outside a frame**, and reason 13 with them. `frame::split_transactions` reports them so the corpus replay can skip them.
- **The diagnostics and annotations of `gui_resident_semantics` (0xA9).** The reference keeps neither layer and checks only that a keyframe replaces both whole. It does not check that a diagnostic or an annotation lies inside the rows, that range replacements are ordered and inside the rows, or how retained entries move when rows are spliced. The macOS frontend rejects a frame for the first two. The generator therefore only sends a whole replacement with no entries (in a keyframe) or retains both layers (in a delta), so the reference and a frontend that checks them never disagree on a generated frame, and the state crate needs its own tests for these two layers. Everything else of 0xA9 is modelled.
- **An 0xA9 with a version that is not 1 or a mode that is not 0 or 1.** The wire crate refuses to decode it (`rust/minga-wire/src/hand/gui_resident_semantics.rs`), so a frame that carries one is a frame that did not decode, and the reference answers `decode_failure`. The macOS frontend decodes those values and rejects the frame in its semantics store with `invalid_retained_rows`. The reason code differs and the outcome does not: the frame changes nothing and the BEAM sends a keyframe. The generator never produces such a header.
- **The contents of `gui_gutter`, `gui_indent_guides` and `gui_text_presentation`**, beyond the window they name. That includes the macOS rule that a resident window's gutter must agree with its rows.
- **Window sections 0x0C and 0x0E to 0x12:** accessibility, file identity, review source, review frame, and the Minga cursors. They are decoded and ignored.
- **The overlay delta's accessibility cursor.**
- **All agent chat content**, the transcript, and reason 11.
- **Every command that is not named above:** chrome, popups, the status bar, `set_font` and the rest. A frame is never rejected for them and they are not in the neutral form.
- **Text encoding.** Row text is bytes here. What a frontend does with text that is not UTF-8 is not decided here.
- **`input_seq`** on `commit_frame`.
- **Resource limits**, and reason 15.
- **Threads and ordering between them:** the reader, the slot that keeps the newest frame, admission, the outbox, and the connection's lifetime. The bug configurations `rust-full-slot-drops-newest`, `rust-reader-reads-ahead`, `rust-reconnect-shares-old-connection` and `4666-slow-reader-ends-connection` are about those and have no test here.

## The corpus replay

`corpus::replay` runs every transcript in `test/conformance/corpus`. A packet that is a whole transaction is applied as it is, and its status must be the `transaction_result` the corpus recorded, which is `applied` for all but the recovery cases, whose rejection reason or missed window must match too. A packet that is one bare window command, from the transcripts written before frame transactions, is put in a transaction of its own and must apply, except where the corpus says the store rejects it. A bare command for a wrapped resident window also gets the `gui_resident_semantics` its transaction would have carried, because the pairing is a rule about transactions and these transcripts have none. After each step the committed rows, hidden rows, content epochs and frame identity are compared with what the corpus expects. Steps that are input, native events or side channels are skipped.

## Where the checked code is listed

`sources.txt` lists the code this reference checks, `rust/minga-model/src`. `src/sources.txt` and `tests/sources.txt` repeat it, because `scripts/check_spec_code_paths.py` treats each directory directly under `rust/reference/` as its own unit and reads the list inside it. `tests/rules.rs` fails if the three lists differ.
