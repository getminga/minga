defmodule Minga.RenderModel.UI.FileTree do
  @moduledoc """
  Semantic file tree model for GUI adapters.

  The adapter derives cache fingerprints and chooses between full tree and selection-only commands from this model. An `:empty` tree carries `empty`, the empty-state anatomy with its next steps.
  """

  alias Minga.RenderModel.UI.FileTree.Row

  @type status :: :hidden | :loading | :empty | :ready | {:error, String.t()}

  @type t :: %__MODULE__{
          root_path: String.t() | nil,
          generation: non_neg_integer(),
          tree_width: non_neg_integer(),
          status: status(),
          focused?: boolean(),
          local_navigation?: boolean(),
          selected_id: String.t(),
          rows: [Row.t()],
          empty: Minga.RenderModel.UI.EmptyList.t() | nil,
          close_hint: Minga.RenderModel.UI.EmptyList.Action.t() | nil,
          dep_key: term()
        }

  defstruct root_path: nil,
            generation: 0,
            tree_width: 0,
            status: :hidden,
            focused?: false,
            local_navigation?: false,
            selected_id: "",
            rows: [],
            empty: nil,
            close_hint: nil,
            dep_key: nil
end
