defmodule MingaEditor.UI.Picker.CommandHelpSource do
  @moduledoc """
  Picker source for describing commands.

  Lists all registered commands with descriptions and keybinding annotations.
  Selecting a command opens a `*Help*` buffer with detailed information
  about the command rather than executing it.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Command
  alias MingaEditor.Commands.Help
  alias MingaEditor.UI.Picker.CommandSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Describe Command"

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
  def candidates(_ctx) do
    keybind_map = Help.build_reverse_keybind_map()

    try do
      Command.all_commands()
      |> CommandSource.grouped_commands("All Commands", "All Commands")
      |> Enum.map(fn {cmd, group} ->
        name_str = Atom.to_string(cmd.name)
        bindings = Map.get(keybind_map, cmd.name, [])
        annotation = Enum.join(bindings, ", ")

        %Item{
          id: cmd.name,
          label: cmd.description,
          description: ":" <> name_str,
          search_text: String.trim("#{name_str} #{annotation}"),
          annotation: annotation,
          group: group
        }
      end)
    catch
      :exit, _ ->
        Minga.Log.warning(:editor, "Command registry not available")
        []
    end
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: command_name}, state) do
    Help.execute(state, {:describe_command_named, command_name})
  end
end
