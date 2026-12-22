# The reference model of the committed frontend state

This crate (`minga-reference`) is the spec for `rust/minga-model`, the state crate of the Rust GTK frontend. It holds a deliberately simple model of the state a frontend commits frame by frame, a generator of frame sequences, and a harness that drives any other implementation beside the model and compares the two after every frame.

It is a spec, so the spec rule in `rust/AGENTS.md` applies: it lands before the code it checks, the person who writes the state crate does not edit it, and the CI job "Spec and code stay apart" fails a pull request that changes this directory together with `rust/minga-model/src`. If you think a rule here is wrong, say so to the owner; do not change the rule in the pull request that changes the code.

The crate depends only on `minga-wire`. It must never depend on `minga-model`. The state crate takes it as a dev-dependency.

## What is in it

| Module | What it holds |
| --- | --- |
| `state` | The two neutral forms, as plain data with `Vec`s and whole copies and nothing shared: `Committed`, and `Conversation` for the agent conversation. |
| `frame` | One frame as the commands between `begin_frame` and `commit_frame`, how a packet splits into frames, and the three statuses. |
| `reference` | `decide`, the one function that says what a frame does, and `Reference`, which holds the committed state. |
| `window`, `rows` | What each of the four window commands does to a window, and the rules for rows, splices, hidden rows and resident stores. |
| `semantics` | What a `gui_resident_semantics` (0xA9) does to the semantics a resident window holds beside its rows. |
| `conversation` | What `gui_agent_transcript` (0x86), `gui_subagent_peek_transcript` (0xB0), `gui_subagent_peek` (0xAF) and `gui_agent_chat` (0x78) do to the agent conversation, and which of them the macOS decoder refuses. |
| `harness` | The `FrameModel` and `ConversationModel` traits and the comparison with the reference. |
| `generate` | The generator of valid and invalid frame sequences. |
| `generate_conversation` | The generator that adds agent conversation commands, valid and invalid, to those sequences, and the builders for them. |
| `gutter` | What a `gui_gutter` (0x7B) that repeats a section means, and builders for gutters that do. |
| `bugs` | One test per state-related bug configuration in `specs/frame-protocol/bugs/`, and the `frame_model_tests!` macro. |
| `conversation_rules` | One test per rule of the agent conversation, and the `conversation_model_tests!` macro. |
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

### The agent conversation is a second, opt-in step

The chat chrome, the main transcript and the subagent peek are compared through a second trait and a second macro. They are apart from the first so that a state type which does not hold the conversation yet still implements `FrameModel`, builds the same `Committed`, and passes `frame_model_tests!` with no change: nothing in `FrameModel`, `Committed` or the nine tests above changed when the conversation was added, and the frames those tests generate carry no conversation command.

A state type opts in with one method and one line:

```rust
impl minga_reference::harness::ConversationModel for MyState {
    fn conversation(&self) -> Conversation { /* the chat, the transcript and the peek as plain data */ }
}

minga_reference::conversation_model_tests!(MyState);
```

`ConversationModel` has `FrameModel` as its supertrait and adds only `conversation`. `apply` is the same `apply`: a frame changes the committed state and the conversation together, or neither. The macro puts its tests in a module named `agent_conversation`, so both macros can be used in one file.

It expands to eleven tests: the nine rule tests of `conversation_rules`, `matches_the_reference_on_generated_conversation_frames` (400 generated sequences of 60 frames that carry conversation commands, with the committed state and the conversation compared after every frame) and `replays_the_conformance_corpus_with_the_conversation`. A failure of the generated comparison is shrunk by removing whole frames and then single commands, so the report usually holds two to four frames with one or two commands each.

`tests/conversation.rs` runs the eleven tests on the reference. `tests/conversation_broken_copies.rs` runs the conversation harness on seven copies of the reference with one deliberate mistake each, checks that the generated comparison and a named rule test catch each, and checks that `frame_model_tests!`'s own generated comparison catches none of them. `tests/conversation_generator.rs` checks that the generator reaches every rule in "The agent conversation" below.

## The state

`Committed` holds four things, and a frame replaces all of it or none of it:

- **The frame identity:** the generation and `frame_seq` of the committed frame, or nothing before the first frame. The last applied `frame_seq` a status reports is this `frame_seq`, or 0.
- **The theme:** one colour per slot, the last `gui_theme` applied.
- **The fonts:** every font a `register_font` has registered, by id.
- **The retained windows:** by window id. Each has its content epoch, its store mode (windowed, resident, or wrapped resident), its rows, its hidden rows, its cursor and `scroll_left`, and the sections 0x03 to 0x0A (selection, search matches, diagnostic ranges, document highlights, annotations, pane geometry, cursorline, scroll presentation). A resident window may also hold semantics, which is what the last `gui_resident_semantics` left: its revisions, its row count and boundary row ids, the cursor, cursorline and selection, the guide configuration, and one indent-guide level per row.

Lists are kept in ascending id order so two states are equal exactly when they hold the same things.

`Conversation` is the second neutral form, and it holds three things:

- **The chat:** what the last applied `gui_agent_chat` said, one field per section, with the value an absent section takes. A hidden chat is always `Chat::default()`.
- **The main transcript:** whether a full replace has seeded it, its epoch, its `truncated` flag, and its messages in order, each with its id and its body exactly as the wire crate decoded it. A transcript that is not seeded is always `HeldTranscript::default()`.
- **The subagent peek:** nothing while no pane is open, and otherwise the token of the pane's child and the child's transcript, in the same form as the main one.

A new process holds `Conversation::default()`: a hidden chat, a transcript that is not seeded, and no peek.

## What one frame does

`reference::decide` checks a frame in this order. The first check that fails decides the frame, and a frame that fails changes nothing: not the windows, not the theme, not the fonts, not the `frame_seq`, and not the chat, the transcript or the peek.

1. **Generation.** A frame whose generation is lower than the committed one is dropped. No status is sent, whatever else is wrong with the frame.
2. **The transaction is whole.** A frame that carries an agent conversation command the macOS decoder refuses is a frame that did not decode: it is rejected with `decode_failure`, however it ends (see "Values the macOS decoder refuses"). A frame cut short by the end of its packet or by another `begin_frame` is rejected with `truncation`. A frame with a command that did not decode is rejected with `decode_failure`. A frame whose `commit_frame` names another `frame_seq` is rejected with `commit_sequence_mismatch`.
3. **The frame is new.** A `frame_seq` that is not greater than the committed one is rejected with `frame_sequence_not_increasing`, in the committed generation and in a newer one.
4. **The base is the committed frame in this generation.** A delta (`base_frame_seq` not 0) is rejected with `base_sequence_mismatch` unless its generation and base sequence match the committed frame. A newer generation starts with a keyframe. This is the same rule as `NoWrongBase` in `specs/frame-protocol/FrameProtocol.tla`.
5. **Every command stages.** The frame works on its own copy of the state. A keyframe's copy starts with no windows, whatever is retained and whatever kind the retained windows were, and with no subagent peek; the theme and the fonts are kept, because a font registration is sent once per connection, and so are the chat and the main transcript. Commands are staged in order, and the first fault stops the frame. A transcript update that does not fit is such a fault, with `transcript_desync`.
6. **The finished state is valid.** A keyframe must have carried a `gui_theme` (`missing_theme`), even when a theme is committed. A `gui_theme` in the frame must have all 78 required slots (`incomplete_theme`). Every window a `gui_gutter`, `gui_indent_guides` or `gui_text_presentation` names must be held (a missing reference, for the lowest such id). Every resident window must be a valid final store (`invalid_retained_rows`). The semantics of every window that holds some must describe its rows, and no window may still owe a `gui_resident_semantics` (`invalid_retained_rows`, see "Resident rows and their semantics"). Every span must name font 0 or a registered font (`missing_font_resource`).

A frame that passes is published: the copy becomes the committed state under the frame's generation and `frame_seq`, and `frame_applied` is the answer. `frame_applied` is built in that one place and nowhere else. One thing happens to the copy on the way: when the frame's last `gui_agent_chat` leaves the chat hidden, the main transcript it publishes is one that is not seeded.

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

## Repeated gutter sections

The reference holds no gutter contents (see "Not modelled"), but what a `gui_gutter` (0x7B) says when it repeats a section is decided here, because the core and every frontend must read the same bytes the same way. The authority is the Rust wire crate's generated decoder, `decode_gui_gutter` in `rust/minga-wire/src/generated/decode.rs`: one loop that reads each section into its field as it goes. `rust/proofs/aeneas` proves it returns on every input (`Total.lean`, `prove_total`) and reads back what the encoder writes (`WireRoundTripSections.lean`, `prove_sectioned_round_trips`); the round trip covers commands that send each section once, because the encoder writes nothing else, so the repeat behaviour is a property of the decoder's code rather than of a theorem. `gutter::meaning` states the same rule apart from that decoder, by reading each section alone and folding the results, and `tests/rules.rs` holds the decoder to it.

- **A section that repeats takes its last value**, for sections 0x01 (window), 0x02 (config), 0x03 (dense entries), 0x04 (resident header), 0x06 (authorship revision), 0x09 (cursor diagnostic), 0x0A (diagnostic overview header) and 0x0D (authorship labels). A second copy replaces the first whole. 0x03 and 0x0D are lists, but a second copy replaces the list; it does not add to it.
- **A chunk adds its entries after the ones before it**, for sections 0x05 (resident overrides), 0x07 (authored regions added), 0x08 (authored regions removed), 0x0B (diagnostic overview marks) and 0x0C (review row marks). These are the sections `docs/protocol_schema.toml` marks `repeatable`, and `docs/GUI_PROTOCOL.md` says they repeat "as needed".
- **The checks read the command as this rule reads it.** Every rule `docs/GUI_PROTOCOL.md` gives for a gutter (dense and resident entries do not mix, a retain carries no override or region sections, an authorship snapshot has base 0, a patch names the committed revision as its base, an overview retain carries no marks) is checked against the one value each section ends with and the whole of each chunked list. The first copy of a repeated section is never checked and never committed. So a repeat cannot commit anything a single copy could not: a gutter whose first authorship revision would be refused alone and whose last one is valid is applied with the last one, and a gutter whose last copy is invalid is refused.
- **A repeated section is not a decode failure.** A frame is never refused because a section repeats. The BEAM's encoder sends each of the sections in the first list at most once, so this is a rule about what a frontend accepts, not something the BEAM relies on.

`gutter::repeated_authorship` builds a valid resident gutter whose authorship revision and label table come twice, the first copies a retain with no base and a stale label, and `tests/rules.rs` checks that a keyframe carrying it is applied and that the command says the last copies. `gutter::every_section_twice` sends every section twice for the reading rule alone.

This was one place where the reference did not follow macOS when the rule was written, at `104990989` (#5841). At that commit the Swift staging decoder refused a second 0x03, 0x04, 0x06, 0x09, 0x0A or 0x0D as malformed (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Editor.swift` at `104990989`, the `gui_gutter` section loop in `decodeGUIGutterCommand`), and the macOS core's stream refused a second 0x06 or 0x0D before it decoded (`repeated_gutter_singleton` in `rust/minga-macos-core/src/stream.rs` at `104990989`), both answered with `decode_failure`. #5845 later removed both refusals, and #5973 deleted the Swift decoder. The reference follows the wire crate's decoder instead, because it is the proved one, the Rust core already decodes with it, and the refusals guard against nothing: the committed gutter comes only from the decoded command, which the checks above hold to every protocol rule.

## The agent conversation

The authority is `docs/GUI_PROTOCOL.md` first ("0x78", "0x86", "0xAF", "0xB0") and the macOS frontend second. Where they differ the reference follows macOS, and "Where the protocol docs and macOS differ" lists each case. The Swift files, with the short names used below:

| Short name | File |
| --- | --- |
| `AgentChatState.swift` | `macos/Sources/Views/Agent/AgentChatState.swift` |
| `PreparedFrameTransaction.swift` | `macos/Sources/Renderer/PreparedFrameTransaction.swift` |
| `CommandDispatcher.swift` | `macos/Sources/Renderer/CommandDispatcher.swift` |
| `ProtocolDecoder+Agent.swift` | `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolDecoder+Agent.swift` at `5a2ad7c4f`. #5953 deleted it when the shared Rust core took over decoding the agent conversation, so read it with `git show 5a2ad7c4f:<path>`. |
| `AgentToolCallCard.swift` | `macos/Sources/Views/Agent/AgentToolCallCard.swift` |

Line numbers are as of the commit this was written against, `5a2ad7c4f`. The other four files still exist, but their lines have moved since, so read them at that commit too.

### Transcripts: `gui_agent_transcript` (0x86)

`conversation::apply_transcript` is the rule for one update against one held transcript. The main transcript and the child's are two stores, and the same rule serves both.

- **A full replace sets the transcript.** It always fits. The transcript is then seeded, with the update's epoch, its `truncated` flag and its messages in order, which may be none (`AgentChatState.swift:1044-1055`).
- **An append fits** when the transcript is seeded, the update's epoch is the held epoch, and the transcript holds at least `trim_front + base_count` messages, in that order (`AgentChatState.swift:1060-1066`). The sum is taken without wrapping.
- **An append that fits is applied in this order:** drop the first `trim_front` messages; of what remains keep the first `base_count`; drop everything after them; add the update's messages at the end, in order. The epoch is kept and the `truncated` flag is the update's (`AgentChatState.swift:407-425` and `:1067-1082`).
- **So the streaming patch is not a search by id.** The BEAM patches the last message by sending a `base_count` that stops before it and the message again. A front trim is `trim_front`. A truncation alone is an append with no messages and a `base_count` below what remains. A patch for a message that is not last drops the messages after it unless the append sends them again, which the BEAM always does (`lib/minga/frontend/adapter/gui/agent_transcript_encoder.ex`, `select_delta`). A message whose id is already among the kept ones is added at the end all the same, and the transcript then holds that id twice.
- **An update that does not fit rejects the whole frame** with `transcript_desync`, reason 11 (`PreparedFrameTransaction.swift:1038-1040`, and `:129` for the reason). Like every rejection it changes nothing. The BEAM recovers with a keyframe that carries a full replace, which fits whatever is held.
- **Updates are staged in order against what the frame has staged so far**, so a second update in a frame is applied to what the first left, and when the second does not fit the first is not kept (`PreparedFrameTransaction.swift:1019-1036`).
- **A keyframe keeps the main transcript.** It is not retained window state, and the BEAM sends appends in keyframes (`PreparedFrameTransaction.swift:461`).
- **A hidden chat drops the main transcript.** When a frame passes and its last `gui_agent_chat` leaves the chat hidden, the published main transcript is not seeded, wherever in the frame the transcript commands were: macOS publishes the transcript first and then runs the chat command, which empties it (`CommandDispatcher.swift:766-777` and `:1356-1358`, `AgentChatState.swift:1138-1142`). While the frame stages, its updates are still checked against the transcript as it was. The BEAM relies on this: it forgets what it sent when the chat hides, and sends a full replace when the chat is shown again (`agent_transcript_encoder.ex`, the `visible?: false` clause of `encode/2`). A frame with no `gui_agent_chat` never drops the transcript, even while the chat is hidden.

### The subagent peek: `gui_subagent_peek` (0xAF) and `gui_subagent_peek_transcript` (0xB0)

- **The reference reads one thing from 0xAF:** the token of its first pane, or that it has no pane (`conversation::peek_token`).
- **A 0xAF with the token of the open pane keeps the child transcript.** Any other 0xAF drops it: another token is another child, which starts with a transcript that is not seeded, and no pane closes the peek (`PreparedFrameTransaction.swift:645-654`).
- **A 0xB0 with no pane open does not fit**, a full replace included, and rejects the frame with `transcript_desync` (`PreparedFrameTransaction.swift:656-660`).
- **With a pane open, a 0xB0 is applied to the child transcript by the transcript rule.** So a new child's first update must be a full replace, even when its epoch and message ids are those of the child before it (`docs/GUI_PROTOCOL.md` "0xB0").
- **Order inside the frame counts.** A 0xB0 before the 0xAF that changes the child is applied to the old child and then dropped with it.
- **A keyframe starts with no peek** (`PreparedFrameTransaction.swift:462-467`), so a keyframe that shows a child carries its 0xAF and a full replace.
- **A hidden chat does not touch the peek.**

### The chat: `gui_agent_chat` (0x78)

`conversation::chat_of` reads one command into a `Chat`.

- **One command is the whole chat.** Nothing of the chat held before it survives, and a second `gui_agent_chat` in a frame replaces the first (`PreparedFrameTransaction.swift:621-629` and `:1045-1052`, where the command is staged under one key).
- **An absent section takes its default** (`ProtocolDecoder+Agent.swift:12-38`): hidden, status 0, an empty model, thinking level and title, an empty prompt of one line and one visible row with the cursor at 0, 0 and mode 0, no input focus, no completion, no attachments, no question card, no stop, queue or continue target, prompt presentation 0, a live conversation (no lifecycle), no composer hints, no context usage.
- **A section that repeats takes its last value**, for sections 0x01, 0x02, 0x03, 0x08, 0x09, 0x0A, 0x0F, 0x10, 0x12 and 0x13 (`ProtocolDecoder+Agent.swift:40-300`, one loop that assigns as it goes).
- **The completion (0x07) takes the last visible one.** A hidden completion sets nothing, so it does not take back a visible one earlier in the same command (`ProtocolDecoder+Agent.swift:78-103`).
- **Sections 0x0B, 0x0C, 0x0D, 0x0E and 0x11 may not repeat.** A second question card, stop target, prompt presentation, queue target or continue target is refused, so a repeated section never grants a target (`ProtocolDecoder+Agent.swift:130`, `:198`, `:204`, `:212`, `:241`).
- **The pending approval banner (0x04) is read and dropped** (`CommandDispatcher.swift:1348`). Approvals are transcript messages of body 0x09.
- **A chat is visible when its last header's `visible` byte is not 0** (`ProtocolDecoder+Agent.swift:50`). A command with no sections, with no header, or with a header that says 0 is hidden.
- **A hidden chat is `Chat::default()`**, whatever else the command carried (`CommandDispatcher.swift:1356-1358`, `AgentChatState.swift:1121-1137`). macOS leaves the status, model, thinking level, prompt and completion of a hidden chat as they were. Nothing reads them while the chat is hidden and the next visible chat sets all of them, so they are not state.
- **Everything else is held as sent:** the status byte, the mode byte, a lifecycle's reason and remedy strings. A status the vocabulary lacks is not a fault.

### Values the macOS decoder refuses

The wire crate decodes these commands and leaves their values to the model (`rust/minga-wire/src/hand/agent_conversation.rs`). The macOS decoder checks some of them while it decodes, so on macOS a bad one is a frame that did not decode, answered with `decode_failure` (`CommandDispatcher.swift:984` and `:996`). The reference does the same: `conversation::is_refused` is checked as part of check 2, before the frame's end, its `frame_seq` and its base are looked at, because a command that does not decode hides everything after it. In the reference only the generation check comes before it, which is the reference's own order and not macOS's: see "Where the protocol docs and macOS differ" for the frames macOS answers with nothing.

In a `gui_agent_chat` with at least one section, visible or not (`conversation::chat_is_refused`):

- a second 0x0B, 0x0C, 0x0D, 0x0E or 0x11;
- a question card (0x0B) with offer 0; with no steps or more than four; with `step` past the step count, or not 0 on a card of one step; with a step header over 64 bytes, a prompt or a typed answer over 4,096, a submit label or queue note over 128; with more than eight options, an option label that is empty or over 256 bytes, or a description over 4,096; with `highlight` past the option count; that is editing while not focused or while `highlight` is not the typed answer; or whose cursor is past the end of the typed answer, counted in Unicode scalar values (`ProtocolDecoder+Agent.swift:130-187`);
- a stop target (0x0C) or a continue target (0x11) with an empty session id or request id (`:198`, `:241`);
- a queue target (0x0E) with an empty session id or request id, or sequence 0 (`:212-216`);
- a lifecycle (0x0F) whose remedy is retry or set up provider and whose action label is empty (`:264-265`).

In a `gui_agent_transcript` or a `gui_subagent_peek_transcript`, for any message (`conversation::message_is_refused`):

- a message id of 0 on bodies 0x0B to 0x0F, which carry an offer the frontend echoes with the id (`:704`, `:711`, `:724`);
- a folder recovery offer of all zero in body 0x0D (`:714`);
- in the source link of bodies 0x0E and 0x0F, an offer of all zero, an empty label, or a retained-output offer of all zero (`:727`, `:730`, `:741`);
- in an approval card (0x09), an empty tool call id, session id or request id (`:991`), an action with an empty key (`:1037`), or an action whose decision is 0 (`:1050-1058`).

Two bytes the wire crate leaves unchecked are never a reason to refuse, because macOS refuses neither, and both are held as sent:

- **A tool call's `state`** may be any byte. macOS keeps it and draws a state it does not know as working (`ProtocolDecoder+Agent.swift:791`, `AgentToolCallCard.swift:42`).
- **An approval card's `status`** may be any byte. macOS does not read it (`ProtocolDecoder+Agent.swift:985` starts reading after it). The reference holds it so that a later meaning needs no change to the neutral form.

Also accepted, because macOS accepts them: a message id of 0 on bodies 0x01 to 0x0A, a retained-output offer of all zero in bodies 0x0B and 0x0C (`:707`), and a prompt presentation of 0, which is the same as none (`:204-205`, `:302`).

### Where the protocol docs and macOS differ

The reference follows macOS in each.

- **"Upsert by id."** The docs say an append upserts each message by id, where a matching id patches in place. macOS never looks at ids: it keeps `base_count` messages and replaces everything after them. The two agree on everything the BEAM sends, because the BEAM sends every message after `base_count` again. They differ on an append whose message has an id among the kept ones (macOS holds the id twice, an upsert would patch it) and on what happens to messages after `base_count` that are not sent again (macOS drops them).
- **When an append does not fit.** The docs name one case, a store shorter than `trim_front + base_count`. macOS has three: that one, an append before any full replace, and an append for another epoch.
- **What a desync does.** The docs say the frontend drops the delta and waits for the next full replace. macOS rejects the whole frame with `transcript_desync`, and the BEAM recovers with a keyframe.
- **A hidden chat drops the transcript.** The docs for 0x78 and 0x86 do not say so. macOS does it and the BEAM's encoder depends on it.
- **A prompt presentation of 0.** The docs call the id nonzero. macOS accepts 0 and treats it as none.
- **A repeated question card.** The docs say it "must not grant an answer target". macOS refuses the whole command, and with it the frame, and does the same for the other four sections that name a target.

There are two places where the reference does not do what macOS does, both about frames the BEAM never sends.

- **A decode failure in a frame that is not new.** macOS sends no status for a frame that fails to decode, a refused conversation value included, when its `frame_seq` is not greater than the committed one in the committed generation (`CommandDispatcher.swift:1028-1033`, `admitCorrelatedFailure`), or when it has already answered a decode failure for that generation and `frame_seq` or a later one (`:1035-1040`). The reference answers `decode_failure` in both cases, because check 2 comes before check 3 and the reference keeps no memory of the failures it has answered. Either way the frame changes nothing. The state crate is held to the reference's answer.
- **A lifecycle kind outside 1 to 3.** macOS reads a lifecycle section (0x0F) whose kind it does not know as no lifecycle, and keeps the one an earlier 0x0F of the same command set (`ProtocolDecoder+Agent.swift:269-274`). The wire crate refuses to decode such a section (`rust/minga-wire/src/hand/gui_agent_chat.rs`, `read_lifecycle`), so here the frame did not decode and the answer is `decode_failure`.

## Decisions the state crate inherits

The ticket asked the reference to decide these and write them down.

- **Sections 0x03 to 0x0A on a row delta (A1 and A2).** They are replaced, not merged. A section the delta carries replaces the window's; a section it leaves out is emptied (no selection, no matches, no diagnostics, no highlights, no annotations, no cursorline, no scroll presentation). A selection of type 0 is no selection. Pane geometry (0x08) is the one exception: a delta that leaves it out keeps the window's geometry, and the kept geometry must still count the new rows. This is what the macOS frontend does.
- **Hidden rows (0x0D) on a row delta** follow the same rule: absent means none hidden.
- **The content epoch on a delta.** A delta for another epoch rejects the whole frame with `window_epoch_mismatch`. The text for 0xA0 in `docs/GUI_PROTOCOL.md` says a client ignores such a delta; the macOS frontend rejects the frame, the corpus (`recovery/stale_epoch_after_recovery`) expects reason 8, and the reference follows them.
- **Reasons for content faults.** Every fault in a 0x80, an A1 or a legacy A2 snapshot is `invalid_retained_rows`, and every fault in an A2 splice is `invalid_row_splice`. The macOS decoder reports a few of these as `decode_failure` because it checks them while decoding; the Rust wire crate does not check them, so here they are content faults. The agent conversation is the other way round: its value checks have no content reason of their own, so they keep the reason macOS gives them, `decode_failure`, and the place macOS gives them, before the frame is looked at.
- **Fonts.** A font may be registered anywhere in the frame that first uses it. The rule is about the finished state: every span names font 0 or a registered font.
- **Repeated chat sections, unchecked tool-call state, and approval-card status bytes.** These are decided in "The agent conversation": a repeated section takes its last value or is refused, by section; a tool call's state and an approval card's status are held as sent, whatever their value. A model that has not opted in to `ConversationModel` is not held to any of it, and must keep the conversation out of the `Committed` it reads back.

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
| 11 `transcript_desync` | Implemented, check 5: a `gui_agent_transcript` or `gui_subagent_peek_transcript` that does not fit the transcript the frame has staged. |
| 12 `decode_failure` | Implemented, for a frame whose bytes did not decode (`FrameEnd::DecodeFailure`), and for a frame with an agent conversation command the macOS decoder refuses. The harness cannot hand a model an undecodable command, so it says so in the frame's end. |
| 13 `out_of_transaction_command` | Not modelled. The trait applies frames, and a command outside a frame never reaches it. Refusing such commands is the job of the code that splits packets into frames. |
| 14 `invalid_row_splice` | Implemented. |
| 15 `resource_policy` | Not modelled. The limits (frame bytes, counts, memory) are a policy of the app, not a property of the committed state. |
| 255 `unknown` | Not modelled. A frontend never sends it; it is what a decoder reports for a reason it does not know. |

Every rejection here has disposition 1 (retryable), which is what the corpus records for each of these reasons. The other dispositions are not modelled.

## Not modelled

- **Commands outside a frame**, and reason 13 with them. `frame::split_transactions` reports them so the corpus replay can skip them.
- **The diagnostics and annotations of `gui_resident_semantics` (0xA9).** The reference keeps neither layer and checks only that a keyframe replaces both whole. It does not check that a diagnostic or an annotation lies inside the rows, that range replacements are ordered and inside the rows, or how retained entries move when rows are spliced. The macOS frontend rejects a frame for the first two. The generator therefore only sends a whole replacement with no entries (in a keyframe) or retains both layers (in a delta), so the reference and a frontend that checks them never disagree on a generated frame, and the state crate needs its own tests for these two layers. Everything else of 0xA9 is modelled.
- **An 0xA9 with a version that is not 1 or a mode that is not 0 or 1.** The wire crate refuses to decode it (`rust/minga-wire/src/hand/gui_resident_semantics.rs`), so a frame that carries one is a frame that did not decode, and the reference answers `decode_failure`. The macOS frontend decodes those values and rejects the frame in its semantics store with `invalid_retained_rows`. The reason code differs and the outcome does not: the frame changes nothing and the BEAM sends a keyframe. The generator never produces such a header.
- **The contents of `gui_gutter`, `gui_indent_guides` and `gui_text_presentation`**, beyond the window they name. That includes the macOS rule that a resident window's gutter must agree with its rows. What a repeated gutter section means is decided all the same, in "Repeated gutter sections".
- **Window sections 0x0C and 0x0E to 0x12:** accessibility, file identity, review source, review frame, and the Minga cursors. They are decoded and ignored.
- **The overlay delta's accessibility cursor.**
- **`gui_subagent_peek` (0xAF) beyond its pane's token.** The steps, the rectangles and the pane's other fields are not in the neutral form. macOS also refuses a 0xAF with more than one pane, a parent or pane window of 0, an empty token, or a sibling list that does not name the pane (`ProtocolDecoder+Agent.swift:372` and `:379-381`); the reference does not, and the generator only sends panes macOS accepts.
- **Chat sections 0x14 (pending model change) and 0x15 (thinking options).** `docs/GUI_PROTOCOL.md` defines them and macOS reads them, but the wire crate's `gui_agent_chat` decoder skips them as unknown sections, so they never reach a model. They need a wire crate change before they can be modelled.
- **The legacy pending approval banner (chat section 0x04)**, which macOS reads and drops.
- **Text encoding in the conversation.** Text is bytes here, and the generator only sends valid UTF-8. macOS refuses a transcript whose text is not UTF-8 and reads a chat model, prompt or thinking level that is not UTF-8 as empty; neither is decided here. The question card's cursor rule counts scalar values after a lossy decode.
- **The resource limits on a transcript.** macOS rejects a frame whose transcript is too heavy with `resource_policy`; see "Resource limits" below.
- **`gui_agent_queue`, `gui_agent_help` and `gui_conversation_rect`,** and every other agent command that is not one of the four named above.
- **Peek transcripts in the corpus.** The conformance corpus holds no 0xB0, so the subagent peek is checked by the rule tests and the generated frames only.
- **The running row count of a spliced `gui_resident_semantics` (0xA9).** The reference refuses a delta whose final row count is over 65,536, and while it splices it compares only the rows rebuilt so far with that limit. macOS compared the whole running count after every splice (`macos/Packages/MingaProtocol/Sources/MingaProtocol/ResidentRowStore.swift:409-411` at `5a2ad7c4f`; #5968 deleted the file when the shared Rust core took over the editor windows). So macOS refuses an update whose count passes 65,536 partway through and comes back under it by the end, and the reference accepts it. The difference is harmless: the BEAM sends no such update, the generator makes none, and either answer leaves a valid store.
- **Every command that is not named above:** chrome, popups, the status bar, `set_font` and the rest. A frame is never rejected for them and they are not in the neutral form.
- **Text encoding.** Row text is bytes here. What a frontend does with text that is not UTF-8 is not decided here.
- **`input_seq`** on `commit_frame`.
- **Resource limits**, and reason 15.
- **Threads and ordering between them:** the reader, the slot that keeps the newest frame, admission, the outbox, and the connection's lifetime. The bug configurations `rust-full-slot-drops-newest`, `rust-reader-reads-ahead`, `rust-reconnect-shares-old-connection` and `4666-slow-reader-ends-connection` are about those and have no test here.

## The corpus replay

`corpus::replay` runs every transcript in `test/conformance/corpus`. A packet that is a whole transaction is applied as it is, and its status must be the `transaction_result` the corpus recorded, which is `applied` for all but the recovery cases, whose rejection reason or missed window must match too. A packet that is one bare window command, from the transcripts written before frame transactions, is put in a transaction of its own and must apply, except where the corpus says the store rejects it. A bare command for a wrapped resident window also gets the `gui_resident_semantics` its transaction would have carried, because the pairing is a rule about transactions and these transcripts have none. After each step the committed rows, hidden rows, content epochs and frame identity are compared with what the corpus expects. Steps that are input, native events or side channels are skipped.

`corpus::replay_conversation` is the same replay with the conversation compared after every frame as well. The corpus records nothing about the conversation a frontend must hold, so the reference is the only expectation there. What it adds to the generated frames is real bytes: the corpus's whole transactions carry 34 `gui_agent_chat`, `gui_agent_transcript` and `gui_subagent_peek` commands as the BEAM's encoders wrote them, read by the wire crate's decoders, where the generator builds decoded values directly because the wire crate has no encoders for them. The reference applies every one of those frames, which is also why `frame_model_tests!` still passes for a model that ignores the conversation.

## Where the checked code is listed

`sources.txt` lists the code this reference checks, `rust/minga-model/src`. `src/sources.txt` and `tests/sources.txt` repeat it, because `scripts/check_spec_code_paths.py` treats each directory directly under `rust/reference/` as its own unit and reads the list inside it. `tests/rules.rs` fails if the three lists differ.
