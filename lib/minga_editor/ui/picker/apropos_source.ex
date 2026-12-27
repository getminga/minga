defmodule MingaEditor.UI.Picker.AproposSource do
  @moduledoc """
  Picker source for `SPC h a`, apropos: one search across commands and options.

  Doom's apropos searches every symbol at once. Minga's searches the two things a user configures and runs, commands and options, grouped under a header for each. Picking a row opens its `*Help*` page, the same page `SPC h c` and `SPC h v` open.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.UI.Picker.CommandHelpSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.OptionSource

  @impl true
  @spec title() :: String.t()
  def title, do: "Apropos"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter by description, command, or key…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "describe"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = context) do
    commands = Enum.map(CommandHelpSource.candidates(context), &tag_command/1)
    options = Enum.map(OptionSource.candidates(context), &tag_option/1)
    commands ++ options
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:command, id}} = item, state),
    do: CommandHelpSource.on_select(%{item | id: id}, state)

  def on_select(%Item{id: {:option, id}} = item, state),
    do: OptionSource.on_select(%{item | id: id}, state)

  def on_select(_item, state), do: state

  @spec tag_command(Item.t()) :: Item.t()
  defp tag_command(%Item{id: id, group: orig_group} = item),
    do: %{item | id: {:command, id}, group: "Commands", subgroup: orig_group}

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
