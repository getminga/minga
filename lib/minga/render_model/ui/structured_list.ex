defmodule Minga.RenderModel.UI.StructuredList do
  @moduledoc "Shared semantic model for resident structured list surfaces (`gui_structured_list`, opcode `0xBB`)."

  alias Minga.RenderModel.UI.EmptyList

  @type surface_id :: :diagnostics | :quickfix
  @type placement :: :drawer
  @type tone :: :none | :accent | :error | :warning | :info | :hint
  @type glyph :: :none | :error | :warning | :info | :hint | :current_arrow

  defmodule Hint do
    @moduledoc "One header hint pill for a structured list surface."

    @enforce_keys [:key, :label]
    defstruct key: "", label: "", action_id: "", accessibility_label: ""

    @type t :: %__MODULE__{
            key: String.t(),
            label: String.t(),
            action_id: String.t(),
            accessibility_label: String.t()
          }
  end

  defmodule Row do
    @moduledoc "One row in a structured list surface, ordered by strictly ascending non-zero id."

    @enforce_keys [:id, :title]
    defstruct id: 0,
              glyph: :none,
              tone: :none,
              flags: 0,
              title: "",
              subtitle: "",
              badge: "",
              meta: ""

    @type t :: %__MODULE__{
            id: pos_integer(),
            glyph: Minga.RenderModel.UI.StructuredList.glyph(),
            tone: Minga.RenderModel.UI.StructuredList.tone(),
            flags: byte(),
            title: String.t(),
            subtitle: String.t(),
            badge: String.t(),
            meta: String.t()
          }
  end

  @enforce_keys [:surface_id]
  defstruct surface_id: :diagnostics,
            placement: :drawer,
            offer: 0,
            focused?: false,
            flags: 0,
            selected_id: 0,
            current_id: 0,
            title: "",
            hints: [],
            empty: nil,
            rows: []

  @type t :: %__MODULE__{
          surface_id: surface_id(),
          placement: placement(),
          offer: non_neg_integer(),
          focused?: boolean(),
          flags: byte(),
          selected_id: non_neg_integer(),
          current_id: non_neg_integer(),
          title: String.t(),
          hints: [Hint.t()],
          empty: EmptyList.t() | nil,
          rows: [Row.t()]
        }

  @doc "Returns the hidden model for `surface_id`."
  @spec hidden(surface_id(), placement()) :: t()
  def hidden(surface_id, placement \\ :drawer) do
    %__MODULE__{surface_id: surface_id, placement: placement}
  end
end
