defmodule MingaEditor.UI.Picker.AproposSource do
  @moduledoc """
  Picker source for searching commands, options and supported operations with `SPC h a`.

  Picking a row opens its read-only `*Help*` page.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Help.Reference
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.CommandHelpSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.HelpSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status
  alias MingaEditor.UI.Picker.OptionSource

  @authoring_contexts %{
    "config" => "Config",
    "command" => "Custom command",
    "extension" => "Extension"
  }

  @impl true
  @spec title() :: String.t()
  def title, do: "Apropos"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :inline

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Search by task, name, or key…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "describe"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = context), do: elem(prepare(context), 0)

  @doc "Loads the reference once for both the browse rows and the picker's search mode."
  @spec prepare(Context.t()) :: {[Item.t()], MingaEditor.UI.Picker.search_mode()}
  def prepare(%Context{} = context) do
    commands = Enum.map(CommandHelpSource.candidates(context), &tag_command/1)
    options = Enum.map(OptionSource.candidates(context), &tag_option/1)

    case Reference.load() do
      {:ok, reference} ->
        supported = reference |> Reference.entries() |> reference_items()
        {commands ++ options ++ supported, {:apropos, reference}}

      {:error, :reference_unavailable} = error ->
        {commands ++ options, {:apropos, error}}
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:command, id}} = item, state),
    do: CommandHelpSource.on_select(%{item | id: id}, state)

  def on_select(%Item{id: {:option, id}} = item, state),
    do: OptionSource.on_select(%{item | id: id}, state)

  def on_select(%Item{id: {:reference, _id}} = item, state),
    do: HelpSource.on_select(item, state)

  def on_select(_item, state), do: state

  @doc "Projects ranked entries into compact Help rows and shows each shared prerequisite once."
  @spec reference_items([Reference.entry()]) :: [Item.t()]
  def reference_items(entries) do
    {items, _prerequisites} = Enum.map_reduce(entries, MapSet.new(), &reference_item/2)
    items
  end

  @spec reference_item(Reference.entry(), MapSet.t(String.t())) ::
          {Item.t(), MapSet.t(String.t())}
  defp reference_item(%{"id" => id, "context" => context} = entry, seen) do
    prerequisite = entry["prerequisite"]

    {description, seen} =
      if is_binary(prerequisite) and not MapSet.member?(seen, prerequisite),
        do: {prerequisite, MapSet.put(seen, prerequisite)},
        else: {"", seen}

    item = %Item{
      id: {:reference, id},
      label: id,
      description: description,
      status: Status.new(:neutral, Map.fetch!(@authoring_contexts, context)),
      group: "Supported operations"
    }

    {item, seen}
  end

  @doc "Keeps only concise display text after the legacy scorer has ranked the original fields."
  @spec display_row(Item.t(), String.t()) :: Item.t()
  def display_row(%Item{id: {:command, _}} = item, query),
    do: %{item | description: "", match_positions: Picker.match_positions(item.label, query)}

  def display_row(%Item{id: {:option, _}, description: name} = item, query) when name != "",
    do: %{
      item
      | label: name,
        description: "",
        match_positions: Picker.match_positions(name, query)
    }

  def display_row(item, _query), do: item

  @spec tag_command(Item.t()) :: Item.t()
  defp tag_command(%Item{id: id} = item), do: %{item | id: {:command, id}, group: "Commands"}

  @spec tag_option(Item.t()) :: Item.t()
  defp tag_option(%Item{id: id, label: name, description: value, annotation: prose} = item) do
    display_label = if prose in [nil, ""], do: name, else: prose

    %{
      item
      | id: {:option, id},
        label: display_label,
        description: name,
        annotation: value,
        search_text: String.trim("#{name} #{value} #{prose}"),
        group: "Options"
    }
  end
end
