defmodule MingaEditor.Control.Command do
  @moduledoc "Frontend-agnostic typed semantic navigation request for `MingaEditor.Control.Navigate`."

  @type kind :: :focus_pane | :select_tab | :goto_location | :activate_picker_choice
  @type choice_kind :: :item | :action

  @enforce_keys [:kind, :target_token]
  defstruct [
    :kind,
    :target_token,
    :tab_id,
    :pane_id,
    :buffer_id,
    :buffer_revision,
    :buffer_sequence,
    :line,
    :column,
    :picker_generation,
    :activation_id,
    :choice_kind
  ]

  @type t :: %__MODULE__{
          kind: kind(),
          target_token: non_neg_integer(),
          tab_id: pos_integer() | nil,
          pane_id: pos_integer() | nil,
          buffer_id: non_neg_integer() | nil,
          buffer_revision: non_neg_integer() | nil,
          buffer_sequence: non_neg_integer() | nil,
          line: pos_integer() | nil,
          column: non_neg_integer() | nil,
          picker_generation: pos_integer() | nil,
          activation_id: pos_integer() | nil,
          choice_kind: choice_kind() | nil
        }
end
