//! One frame transaction as the model receives it, and the status the frontend sends back for it.

use minga_wire::Command;
use minga_wire::generated::enums::FrameRejectionReason;
use minga_wire::hand::agent_conversation::{Transcript, TranscriptUpdate};
use minga_wire::hand::begin_frame::BeginFrame;
use minga_wire::hand::commit_frame::CommitFrame;
use minga_wire::outbound::{FrameApplied, FrameRejected, WindowRefMiss};

/// The `frame_rejected` disposition every rejection here carries: retryable recovery (`docs/PROTOCOL.md`, "Frame recovery status").
pub const RETRYABLE_RECOVERY: u8 = 1;

/// How a transaction ended.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FrameEnd {
    /// Its `commit_frame` arrived.
    Commit(CommitFrame),
    /// The packet ended, or another `begin_frame` arrived, before its `commit_frame`.
    Truncated,
    /// A command after its `begin_frame` did not decode, so nothing after that point can be trusted.
    DecodeFailure,
}

/// One whole transaction: its `begin_frame`, the commands that followed, and how it ended.
///
/// The commands never include a `begin_frame` or a `commit_frame`; `Frame::new` refuses them, so no model has to decide what one would mean there.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    begin: BeginFrame,
    commands: Vec<Command>,
    end: FrameEnd,
}

impl Frame {
    /// Builds a frame, or returns `None` when `commands` holds a `begin_frame` or a `commit_frame`.
    pub fn new(begin: BeginFrame, commands: Vec<Command>, end: FrameEnd) -> Option<Frame> {
        for command in &commands {
            if matches!(command, Command::BeginFrame(_) | Command::CommitFrame(_)) {
                return None;
            }
        }
        Some(Frame {
            begin,
            commands,
            end,
        })
    }

    /// A frame that ends with a `commit_frame` for its own `frame_seq`.
    ///
    /// Panics when `commands` holds a `begin_frame` or a `commit_frame`, which is a mistake in the test that built it.
    pub fn committed(
        generation: u32,
        frame_seq: u32,
        base_frame_seq: u32,
        commands: Vec<Command>,
    ) -> Frame {
        let begin = BeginFrame {
            frame_seq,
            base_frame_seq,
            generation,
        };
        let end = FrameEnd::Commit(CommitFrame {
            frame_seq,
            input_seq: 0,
        });
        Frame::new(begin, commands, end).expect("a frame body holds no begin_frame or commit_frame")
    }

    pub fn generation(&self) -> u32 {
        self.begin.generation
    }

    pub fn frame_seq(&self) -> u32 {
        self.begin.frame_seq
    }

    pub fn base_frame_seq(&self) -> u32 {
        self.begin.base_frame_seq
    }

    /// Whether the frame depends on no earlier frame (`base_frame_seq == 0`).
    pub fn is_keyframe(&self) -> bool {
        self.begin.base_frame_seq == 0
    }

    pub fn begin(&self) -> &BeginFrame {
        &self.begin
    }

    /// The commands between `begin_frame` and the end of the transaction, in wire order.
    pub fn commands(&self) -> &[Command] {
        &self.commands
    }

    pub fn end(&self) -> &FrameEnd {
        &self.end
    }

    /// The same frame with a different end.
    pub fn with_end(&self, end: FrameEnd) -> Frame {
        Frame {
            begin: self.begin.clone(),
            commands: self.commands.clone(),
            end,
        }
    }

    /// One line that names the frame and its commands, for failure reports.
    pub fn describe(&self) -> String {
        let mut line = format!(
            "generation {} frame_seq {} base {}:",
            self.begin.generation, self.begin.frame_seq, self.begin.base_frame_seq
        );
        for command in &self.commands {
            line.push(' ');
            line.push_str(&describe_command(command));
        }
        match &self.end {
            FrameEnd::Commit(commit) if commit.frame_seq == self.begin.frame_seq => {
                line.push_str(" commit");
            }
            FrameEnd::Commit(commit) => {
                line.push_str(&format!(" commit(frame_seq {})", commit.frame_seq))
            }
            FrameEnd::Truncated => line.push_str(" TRUNCATED"),
            FrameEnd::DecodeFailure => line.push_str(" DECODE FAILURE"),
        }
        line
    }
}

fn describe_command(command: &Command) -> String {
    match command {
        Command::GuiWindowContent(content) => match &content.header {
            Some(header) => format!(
                "gui_window_content(window {} epoch {} flags {:#04x} rows {})",
                header.window_id,
                header.content_epoch,
                header.flags,
                content.rows.as_ref().map_or(0, |rows| rows.rows.len())
            ),
            None => "gui_window_content(no header)".to_string(),
        },
        Command::GuiWindowViewportDelta(delta) => match &delta.header {
            Some(header) => format!(
                "gui_window_viewport_delta(window {} epoch {} entries {})",
                header.window_id,
                header.content_epoch,
                delta.rows.as_ref().map_or(0, |rows| rows.entries.len())
            ),
            None => "gui_window_viewport_delta(no header)".to_string(),
        },
        Command::GuiWindowRowsDelta(delta) => match &delta.header {
            Some(header) => format!(
                "gui_window_rows_delta(window {} epoch {} snapshot {} splices {})",
                header.window_id,
                header.content_epoch,
                delta.rows.is_some(),
                delta
                    .row_splices
                    .as_ref()
                    .map_or("none".to_string(), |splices| splices
                        .splices
                        .len()
                        .to_string())
            ),
            None => "gui_window_rows_delta(no header)".to_string(),
        },
        Command::GuiWindowOverlayDelta(delta) => format!(
            "gui_window_overlay_delta(window {} epoch {})",
            delta.window_id, delta.content_epoch
        ),
        Command::GuiTheme(theme) => format!("gui_theme({} slots)", theme.slots.len()),
        Command::RegisterFont(font) => format!("register_font({})", font.font_id),
        Command::GuiIndentGuides(guides) => {
            format!("gui_indent_guides(window {})", guides.window_id)
        }
        Command::GuiTextPresentation(presentation) => {
            format!("gui_text_presentation(window {})", presentation.window_id)
        }
        Command::GuiAgentTranscript(update) => {
            format!("gui_agent_transcript({})", describe_transcript(update))
        }
        Command::GuiSubagentPeekTranscript(update) => {
            format!(
                "gui_subagent_peek_transcript({})",
                describe_transcript(update)
            )
        }
        Command::GuiSubagentPeek(peek) => match peek.panes.first() {
            Some(pane) => format!(
                "gui_subagent_peek(token {})",
                String::from_utf8_lossy(&pane.token)
            ),
            None => "gui_subagent_peek(no pane)".to_string(),
        },
        Command::GuiAgentChat(chat) => {
            let ids: Vec<String> = chat
                .sections
                .iter()
                .map(|section| format!("{:#04x}", section.id()))
                .collect();
            format!("gui_agent_chat(sections {})", ids.join(" "))
        }
        other => other.name().to_string(),
    }
}

fn describe_transcript(update: &Transcript) -> String {
    let ids: Vec<u32> = update.messages.iter().map(|message| message.id).collect();
    match update.update {
        TranscriptUpdate::FullReplace => format!(
            "full replace epoch {} truncated {} ids {ids:?}",
            update.epoch, update.truncated
        ),
        TranscriptUpdate::Append {
            trim_front,
            base_count,
        } => format!(
            "append epoch {} truncated {} trim_front {trim_front} base_count {base_count} ids {ids:?}",
            update.epoch, update.truncated
        ),
    }
}

/// One thing a packet holds once its commands are grouped: a whole transaction, or a command that arrived outside one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Item {
    Frame(Frame),
    /// A command with no open transaction, a stray `commit_frame` included. The reference does not model these (`README.md`).
    Outside(Box<Command>),
}

/// Groups the commands of one packet into transactions, in wire order.
///
/// A `begin_frame` opens a transaction and the next `commit_frame` closes it. A second `begin_frame` before that, or the end of the packet, ends the open transaction as `FrameEnd::Truncated`.
pub fn split_transactions(commands: Vec<Command>) -> Vec<Item> {
    let mut items = Vec::new();
    let mut open: Option<(BeginFrame, Vec<Command>)> = None;
    for command in commands {
        match command {
            Command::BeginFrame(begin) => {
                if let Some((open_begin, body)) = open.take() {
                    items.push(Item::Frame(Frame {
                        begin: open_begin,
                        commands: body,
                        end: FrameEnd::Truncated,
                    }));
                }
                open = Some((begin, Vec::new()));
            }
            Command::CommitFrame(commit) => match open.take() {
                Some((begin, body)) => items.push(Item::Frame(Frame {
                    begin,
                    commands: body,
                    end: FrameEnd::Commit(commit),
                })),
                None => items.push(Item::Outside(Box::new(Command::CommitFrame(commit)))),
            },
            other => match &mut open {
                Some((_, body)) => body.push(other),
                None => items.push(Item::Outside(Box::new(other))),
            },
        }
    }
    if let Some((begin, body)) = open {
        items.push(Item::Frame(Frame {
            begin,
            commands: body,
            end: FrameEnd::Truncated,
        }));
    }
    items
}

/// The status the frontend sends for one frame, as the outbound message it is written as.
///
/// A frame from an older generation gets no status at all, so `apply` returns `Option<Status>`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Status {
    /// The frame's state is published.
    Applied(FrameApplied),
    /// The frame changed nothing, and the BEAM recovers with a keyframe.
    Rejected(FrameRejected),
    /// A delta referred to a window or a row the frontend does not hold. The frame changed nothing, and the BEAM replaces that window on the same base.
    RefMiss(WindowRefMiss),
}

impl Status {
    /// `frame_applied` for `frame`.
    pub fn applied(frame: &Frame) -> Status {
        Status::Applied(FrameApplied {
            generation: frame.generation(),
            frame_seq: frame.frame_seq(),
        })
    }

    /// `frame_rejected` for `frame`, retryable, from a frontend whose last applied frame is `last_applied_frame_seq`.
    pub fn rejected(
        frame: &Frame,
        last_applied_frame_seq: u32,
        reason: FrameRejectionReason,
    ) -> Status {
        Status::Rejected(FrameRejected {
            generation: frame.generation(),
            frame_seq: frame.frame_seq(),
            last_applied_frame_seq,
            reason: reason.to_wire(),
            disposition: RETRYABLE_RECOVERY,
        })
    }

    /// `window_ref_miss` for `frame`.
    pub fn ref_miss(frame: &Frame, last_applied_frame_seq: u32, window_id: u16) -> Status {
        Status::RefMiss(WindowRefMiss {
            generation: frame.generation(),
            frame_seq: frame.frame_seq(),
            last_applied_frame_seq,
            window_id,
        })
    }

    pub fn is_applied(&self) -> bool {
        matches!(self, Status::Applied(_))
    }

    /// The generation of the frame the status is about.
    pub fn generation(&self) -> u32 {
        match self {
            Status::Applied(status) => status.generation,
            Status::Rejected(status) => status.generation,
            Status::RefMiss(status) => status.generation,
        }
    }

    /// The `frame_seq` of the frame the status is about.
    pub fn frame_seq(&self) -> u32 {
        match self {
            Status::Applied(status) => status.frame_seq,
            Status::Rejected(status) => status.frame_seq,
            Status::RefMiss(status) => status.frame_seq,
        }
    }

    /// The last applied `frame_seq` the status reports. `frame_applied` has no such field on the wire because the frame it names is the last applied one.
    pub fn last_applied_frame_seq(&self) -> u32 {
        match self {
            Status::Applied(status) => status.frame_seq,
            Status::Rejected(status) => status.last_applied_frame_seq,
            Status::RefMiss(status) => status.last_applied_frame_seq,
        }
    }

    /// The rejection reason, when the status is `frame_rejected` with a reason the vocabulary has.
    pub fn reason(&self) -> Option<FrameRejectionReason> {
        match self {
            Status::Rejected(status) => FrameRejectionReason::from_wire(status.reason),
            _ => None,
        }
    }
}
