defmodule MingaEditor.UI.Picker.IndentOptionSource do
  @moduledoc """
  Picker source for indentation settings.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Commands.Help
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.OptionSource

  @indent_options [:indent_with, :tab_width]

  @impl true
  @spec title() :: String.t()
  def title, do: "Indent Settings"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_value_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter options or values…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "describe"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = context) do
    context
    |> OptionSource.builtin_items(@indent_options)
    |> OptionSource.sort_grouped()
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: name}, state) when name in @indent_options do
    Help.describe_option(state, name)
  end

  def on_select(_item, state), do: state
end
