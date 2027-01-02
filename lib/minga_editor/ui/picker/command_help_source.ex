defmodule MingaEditor.UI.Picker.CommandHelpSource do
  @moduledoc """
  Picker source for describing commands.

  Lists all registered commands with descriptions and keybinding annotations.
  Selecting a command opens a `*Help*` buffer with detailed information
  about the command rather than executing it.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Commands.Help
  alias MingaEditor.Help.CommandFacts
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
  def candidates(%Context{command_help: {origin, {:ok, %{commands: commands}}}}) do
    {trials, registered} = Enum.split_with(commands, &Map.get(&1, :trial, false))
    groups = CommandSource.grouped_commands(registered, "All Commands", "All Commands")
    groups = groups ++ Enum.map(trials, &{&1, "Review checks"})

    Enum.map(groups, fn {command, group} ->
      name = to_string(command.name)
      annotation = if is_list(command.keys), do: Enum.join(command.keys, ", "), else: ""

      %Item{
        id: command.id,
        label: command.description,
        description: ":" <> name,
        search_text: String.trim("#{name} #{annotation}"),
        annotation: annotation,
        group: group,
        meta: %{
          origin: origin,
          registration: command.registration,
          native_only?: Map.get(command, :trial, false)
        }
      }
    end)
  end

  def candidates(%Context{}), do: []

  @doc "Explains an unverified command catalog independently of the current search terms."
  @spec notice(Context.t()) :: String.t() | nil
  def notice(%Context{command_help: {_origin, {:error, reason}}}),
    do: CommandFacts.explain(reason)

  def notice(%Context{}), do: nil

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(
        %Item{id: "command:" <> _ = id, meta: %{origin: origin, registration: registration}},
        state
      ),
      do: Help.describe_command_at(state, origin, id, registration)

  def on_select(_item, state), do: state
end
