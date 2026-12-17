defmodule Minga.RenderModel.UI.InstallOutputDrawer do
  @moduledoc """
  Show output: one extension's background install output in a bottom drawer (`docs/design/surfaces.md`, "Install output").

  The BEAM decides everything the drawer says: the title (the extension's name), its state and the word for it, the footer, the key hints, the output lines, the failing line to tint and the line the cursor is on. `offer` names one run of the install, so a retry that starts the output over is a new offer; offer 0 hides the drawer. A line's id is its index plus one. `follow?` keeps the newest line in view while the install runs. `Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoder` owns the wire encoding.
  """

  @typedoc ~S(A key and what it does: `{"r", "retry"}`.)
  @type hint :: {key :: String.t(), label :: String.t()}

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          focused?: boolean(),
          title: String.t(),
          state: Minga.Design.Tokens.state_id() | nil,
          state_label: String.t(),
          footer: String.t(),
          hints: [hint()],
          lines: tuple(),
          failing: pos_integer() | nil,
          cursor: pos_integer() | nil,
          follow?: boolean()
        }

  defstruct offer: 0,
            focused?: false,
            title: "",
            state: nil,
            state_label: "",
            footer: "",
            hints: [],
            lines: {},
            failing: nil,
            cursor: nil,
            follow?: true

  @doc "The drawer when it is not on screen."
  @spec hidden() :: t()
  def hidden, do: %__MODULE__{}
end
