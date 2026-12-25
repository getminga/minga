defmodule MingaEditor.Extension.Sidebar.Snapshot do
  @moduledoc """
  Compile-time SDK struct for cached sidebar snapshots.

  Runtime Minga uses the matching module to derive structural and selection fingerprints. Extension code can construct this struct when publishing sidebar content.
  """

  @typedoc "Control rendered on a sidebar header or row."
  @type control :: map()

  @typedoc """
  Semantic row rendered by generic sidebar surfaces.

  Optional keys include `:id`, `:text`, `:subtitle`, `:meta`, `:icon`, `:indent`, `:selected?`,
  `:active?`, `:section_header?`, `:actions` (list of `control()`), `:badge`, `:git_status`, and
  `:diagnostic_count`.
  """
  @type row :: map()
  @type status :: :ready | :loading | :error | :empty
  @type t :: %__MODULE__{
          rows: [row()],
          controls: [control()],
          status: status(),
          message: String.t() | nil,
          structural_fingerprint: non_neg_integer(),
          selection_fingerprint: non_neg_integer(),
          selected_id: String.t() | nil,
          active_id: String.t() | nil
        }

  defstruct rows: [],
            controls: [],
            status: :ready,
            message: nil,
            structural_fingerprint: 0,
            selection_fingerprint: 0,
            selected_id: nil,
            active_id: nil

  @doc "Builds a sidebar toolbar or row-action control from keyword or map attributes."
  @spec control(keyword() | map()) :: control()
  def control(_attrs), do: raise("minga_sdk is compile-time only")

  @doc "Builds a snapshot and always derives structural and selection fingerprints from the normalized content."
  @spec new(keyword() | map()) :: t()
  def new(_attrs \\ []), do: raise("minga_sdk is compile-time only")
end
