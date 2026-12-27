defmodule MingaEditor.UI.Picker.CommandHelpSource do
  @moduledoc """
  Picker source for describing commands.

  Lists all registered commands with descriptions and keybinding annotations.
  Selecting a command opens a `*Help*` buffer with detailed information
  about the command rather than executing it.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Command
  alias Minga.Project
  alias MingaEditor.Commands.Help
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @recent_group_limit 5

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
    frecency_scores = fetch_command_frecency()

    try do
      commands = Command.all_commands()
      has_recent? = Enum.any?(commands, &(Map.get(frecency_scores, &1.name, 0) > 0))

      commands
      |> sort_commands(frecency_scores)
      |> assign_groups(frecency_scores, has_recent?)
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

  @spec fetch_command_frecency() :: %{atom() => non_neg_integer()}
  defp fetch_command_frecency do
    Project.command_frecency_scores()
  catch
    :exit, _ -> %{}
  end

  @spec sort_commands([Command.t()], %{atom() => non_neg_integer()}) :: [Command.t()]
  defp sort_commands(commands, scores) do
    Enum.sort_by(commands, fn %Command{name: name} ->
      {-Map.get(scores, name, 0), Atom.to_string(name)}
    end)
  end

  @spec assign_groups([Command.t()], %{atom() => non_neg_integer()}, boolean()) ::
          [{Command.t(), String.t() | nil}]
  defp assign_groups(commands, _scores, false), do: Enum.map(commands, &{&1, "All Commands"})

  defp assign_groups(commands, scores, true) do
    {recent, rest} =
      Enum.split_with(commands, fn %Command{name: name} -> Map.get(scores, name, 0) > 0 end)

    {top_recent, extra_recent} = Enum.split(recent, @recent_group_limit)
    all_commands = Enum.sort_by(extra_recent ++ rest, &Atom.to_string(&1.name))

    Enum.map(top_recent, &{&1, "Recent"}) ++ Enum.map(all_commands, &{&1, "All Commands"})
  end
end
