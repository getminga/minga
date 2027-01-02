defmodule Minga.RenderModel.UI.StatusBar.Segment do
  @moduledoc """
  One modeline segment: what it says, how it is drawn, what a click does, and when it gives way to a narrow window.

  The BEAM decides the segments, their order and their drop ranks. A frontend measures its own width (ADR-0001) and applies the ranks in ascending order until the modeline fits: every segment at the lowest remaining rank is removed together, except a segment with a `compact` form, which collapses to its state mark and `compact` text instead. A segment with `drop: 0` takes precedence over all other ranks; its compact label is available after the ordinary ladder is exhausted. If even the essentials cannot share a row, the frontend presents a whole prefix and offers the BEAM's focused modeline inspection.

  Built-in segment ids, left to right: `:mode`, `:needs_you`, `:filename`, `:change`, `:git`, `:minga`, `:errors`, `:warnings`, `:problem`, then `:filetype` and `:position` in the right cluster. Optional built-in segments and user or extension segments keep the name they were configured with.

  `state` names a design-token state (`Minga.Design.Tokens`); frontends draw its mark (shape on macOS, glyph in the TUI) before the text. `icon` names the segment's icon (`t:icon/0`) for a segment without a state; each frontend maps the name to its own picture (an SF Symbol on macOS) and draws it before the text. `detail` is secondary text drawn after `text` in a dimmer colour, such as the file's folder. `key` is the key that does what a click does, for tooltips and accessibility hints, and `label` says what the segment means in words ("1 task needs you").
  """

  alias Minga.Design.Tokens

  @typedoc "A text style option, as custom modeline segments declare them."
  @type style :: keyword()

  @typedoc "The presented Review document, selection offer, and exact source pane and text revision."
  @type task_review_selection ::
          {review_window :: non_neg_integer(), document_generation :: pos_integer(),
           offer :: pos_integer(), source_window :: non_neg_integer(),
           source_generation :: pos_integer(), source_version :: non_neg_integer(),
           source_sequence :: non_neg_integer()}

  @type review_target ::
          {:next_minga_change, non_neg_integer(), pid(), non_neg_integer(), non_neg_integer(),
           pos_integer(), non_neg_integer()}
          | {:in_file_review, :keep | :reject | :act, non_neg_integer(), pid(), non_neg_integer(),
             non_neg_integer(), pos_integer(), non_neg_integer()}
          | {:task_review_selection, :task_review_next | :diagnostics_list,
             task_review_selection()}

  @typedoc """
  The semantic icon a frontend draws before a segment's words. The BEAM names what the item is; each frontend picks the picture.
  """
  @type icon ::
          :file
          | :minga
          | :minga_edit
          | :branch
          | :error
          | :warning
          | :problem
          | :notices
          | :filetype
          | :mcp
          | :background_agents
          | :plan_limit
          | :scroll
          | :indent
          | :merge_conflict
          | :results
          | :package

  @type target ::
          atom()
          | review_target()
          | {:toggle_agent_conversation, String.t()}
          | {:open_agent_conversation, String.t()}
          | nil

  @type t :: %__MODULE__{
          id: atom(),
          text: String.t(),
          fg: non_neg_integer(),
          bg: non_neg_integer(),
          style: style(),
          target: target(),
          drop: non_neg_integer(),
          compact: String.t() | nil,
          state: Tokens.state_id() | nil,
          icon: icon() | nil,
          detail: String.t() | nil,
          key: String.t(),
          label: String.t()
        }

  @enforce_keys [:id, :text, :fg, :bg]
  defstruct [
    :id,
    :text,
    :fg,
    :bg,
    style: [],
    target: nil,
    drop: 0,
    compact: nil,
    state: nil,
    icon: nil,
    detail: nil,
    key: "",
    label: ""
  ]
end
