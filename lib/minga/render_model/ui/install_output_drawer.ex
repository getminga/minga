defmodule Minga.RenderModel.UI.InstallOutputDrawer do
  @moduledoc """
  Show output: one extension's background install output in a bottom drawer (`docs/GUI_PROTOCOL.md`, 0xBA, and `docs/design/surfaces.md`, "Install output").

  The BEAM decides everything the drawer says: the extension's name, its stage and the word for it, the footer's caption, the hints, the lines, the selected line and the marked failing line. `offer` names one run of the install, so a retry that starts the output over is a new offer; offer 0 hides the drawer. Lines are numbered from `first_id`, in order; `lines` holds the cleaned text of each, and a line's id and text never change within an offer. `follow?` keeps the newest line in view. `Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoder` owns the wire encoding, including which lines a frame must carry.
  """

  @typedoc "The install stage the header shows."
  @type stage :: :waiting | :resolving | :downloading | :compiling | :ready | :failed

  @typedoc "What a click on a hint sends."
  @type hint_action :: :close | :retry

  @typedoc ~S(A footer hint: what a click on it does, its key and its words, such as `{:retry, "r", "retry"}`.)
  @type hint :: {hint_action(), key :: String.t(), label :: String.t()}

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          focused?: boolean(),
          name: String.t(),
          stage: stage(),
          stage_label: String.t(),
          caption: String.t(),
          hints: [hint()],
          follow?: boolean(),
          selected: pos_integer() | nil,
          marked: pos_integer() | nil,
          first_id: non_neg_integer(),
          count: non_neg_integer(),
          lines: :queue.queue(String.t())
        }

  # `lines` has no default: a queue is opaque, so each drawer builds its own at run time.
  @enforce_keys [:lines]
  defstruct offer: 0,
            focused?: false,
            name: "",
            stage: :waiting,
            stage_label: "",
            caption: "",
            hints: [],
            follow?: false,
            selected: nil,
            marked: nil,
            first_id: 0,
            count: 0,
            lines: nil

  @doc "The drawer when it is not on screen."
  @spec hidden() :: t()
  def hidden, do: %__MODULE__{lines: :queue.new()}

  @doc "The id of the newest line, or nil when there is none."
  @spec last_id(t()) :: non_neg_integer() | nil
  def last_id(%__MODULE__{count: 0}), do: nil
  def last_id(%__MODULE__{first_id: first, count: count}), do: first + count - 1
end
