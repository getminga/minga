defmodule MingaEditor.UI.Picker.Item do
  @moduledoc """
  A single candidate in a picker list.

  Every picker source returns a list of `%Item{}` structs. The struct
  carries both display data (label, description, icon color) and
  identity (id) for selection callbacks.

  ## Required fields

  - `:id`: unique identifier (file path, buffer index, command atom, etc.)
  - `:label`: display text shown in the picker, used for fuzzy matching

  ## Optional fields

  - `:description`: secondary text shown beside or below the label. Frontends choose the layout. A row without a status keeps the end of a long description (paths, where the file name matters most). A row with a status keeps the start of its description.
  - `:icon_color`: 24-bit RGB color for the first grapheme (the icon) of the label
  - `:annotation`: right-aligned metadata (keybinding, favorite marker), styled distinctly from the description (e.g., "SPC f s" for commands)
  - `:status`: an `Item.Status` chip (text and tone), such as a model row's readiness and plan usage. Frontends always show it and render its text verbatim. A row with a status shows its description on a second line (macOS) or keeps the chip while the description shortens (terminal).
  - `:group`: the section this item belongs to, such as a model's route ("ChatGPT"). Frontends draw the group once, as a non-selectable header above the first item of each run of items with the same group. A source that sets groups returns the items of one group next to each other; the picker keeps them together when a query reorders the matches (see `MingaEditor.UI.Picker`). `nil` means no section, and a picker without groups renders as before.
  - `:subgroup`: a sub-section inside the item's group, such as one Minga task's files under "Changed". Frontends draw it as a quieter, non-selectable sub-header above the first item of each run with the same group and subgroup. The picker keeps a subgroup's items together inside their group. `nil` means none.
  - `:search_text`: hidden text included in fuzzy matching but not rendered
  - `:match_positions`: 0-based character indices of matched characters in the
    label, computed during fuzzy filtering for rendering highlights
  - `:active`: when true, marks this item as the current value (e.g. the current model or thinking level). Frontends draw a current-value marker on the row, such as a filled dot.
  - `:columns`: optional `{primary, secondary, tertiary}` right-side comparable detail slots (such as price, context size, and thinking level). Empty strings leave that slot blank without shifting remaining slots left.
  - `:disabled`: when true, marks the item non-selectable (for example an unavailable model row kept visible under a group notice). Emits `activation_id: 0` on the wire and refuses confirmation.
  - `:meta`: opaque source-private map carried alongside the item. Used by
    sources that defer display enrichment (e.g. `FileSource` stashes the git
    status here so the bounded winners can be enriched without re-reading state).
    Never rendered directly.
  """

  alias MingaEditor.UI.Picker.Item.Status

  @enforce_keys [:id, :label]
  @derive {Inspect, except: [:meta]}
  defstruct [
    :id,
    :label,
    description: "",
    icon_color: nil,
    annotation: nil,
    status: nil,
    group: nil,
    subgroup: nil,
    search_text: "",
    match_positions: [],
    active: false,
    columns: nil,
    disabled: false,
    meta: %{}
  ]

  @typedoc "Three optional comparable detail slots aligned to the right of the label."
  @type columns :: {String.t(), String.t(), String.t()}

  @type t :: %__MODULE__{
          id: term(),
          label: String.t(),
          description: String.t(),
          icon_color: non_neg_integer() | nil,
          annotation: String.t() | nil,
          status: Status.t() | nil,
          group: String.t() | nil,
          subgroup: String.t() | nil,
          search_text: String.t(),
          match_positions: [non_neg_integer()],
          active: boolean(),
          columns: columns() | nil,
          disabled: boolean(),
          meta: map()
        }

  @doc "Keeps only the visual fields of an attachment choice, including its bounded inspection page."
  @spec attachment_display(t()) :: t()
  def attachment_display(%__MODULE__{} = item),
    do: %{item | id: :display, meta: Map.take(item.meta, [:rows])}

  @doc "Whether an item is visible only in the native editor."
  @spec native_only?(t()) :: boolean()
  def native_only?(%__MODULE__{meta: %{native_only?: true}}), do: true
  def native_only?(%__MODULE__{}), do: false
end
