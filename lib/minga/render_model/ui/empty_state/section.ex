defmodule Minga.RenderModel.UI.EmptyState.Section do
  @moduledoc """
  One titled section of the project home. `empty` is the calm muted line shown when the section has no rows.
  """

  alias Minga.RenderModel.UI.EmptyState.Item

  @typedoc "Home section identity."
  @type id :: :recent | :projects | :tasks | :next | :recent_chats

  @type t :: %__MODULE__{
          id: id(),
          title: String.t(),
          empty: String.t(),
          active_count: non_neg_integer(),
          items: [Item.t()]
        }

  @enforce_keys [:id]
  defstruct id: nil,
            title: "",
            empty: "",
            active_count: 0,
            items: []
end
