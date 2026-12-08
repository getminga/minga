defmodule Minga.RenderModel.Window.InlineObject do
  @moduledoc """
  An object a row draws in place of its text between two display columns.

  The agent composer conceals each image marker behind its label (`󰋩 [Image 1]`), and the row carries one of these for it, so a GUI frontend can draw a capsule over exactly the label's cells. The label's text stays in the row, which keeps wrapping, cursor placement and the terminal's drawing unchanged. `object_id` names the object in the BEAM's draft; a frontend sends it back to open, remove or move the object. `accessibility_label` is the sentence a screen reader speaks for it, such as "Image 2, shot.png, PNG, 412 kilobytes".
  """

  @enforce_keys [:start_col, :end_col, :kind, :object_id, :label, :accessibility_label]
  defstruct @enforce_keys

  @typedoc "What the object is. Only images exist today."
  @type kind :: :image

  @type t :: %__MODULE__{
          start_col: non_neg_integer(),
          end_col: non_neg_integer(),
          kind: kind(),
          object_id: non_neg_integer(),
          label: String.t(),
          accessibility_label: String.t()
        }
end
