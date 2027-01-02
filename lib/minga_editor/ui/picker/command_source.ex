defmodule MingaEditor.UI.Picker.CommandSource do
  @moduledoc """
  Picker source for the command palette (M-x / SPC :).

  Lists all registered commands with their descriptions and keybinding
  annotations. Selecting a command executes it. Scopeable commands
  (those with a `scope` descriptor) open a secondary scope picker
  instead of executing immediately.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Keymap
  alias Minga.LiveDefinition.Admission
  alias Minga.Project
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Command
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.UI.Picker.OptionScopeSource
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Commands"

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
  def confirm_word, do: "run"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{project_root: project}) do
    registered_items() ++ live_items(project)
  end

  defp registered_items do
    keybind_map = build_keybind_map()

    try do
      Command.all_commands()
      |> grouped_commands("All commands", nil)
      |> Enum.map(fn {cmd, group} ->
        keybind = Map.get(keybind_map, cmd.name, "")
        annotation = if keybind != "", do: "SPC #{keybind}", else: ""
        name_str = Atom.to_string(cmd.name)

        %Item{
          id: cmd.name,
          label: cmd.description,
          description: ":" <> name_str,
          search_text: name_str,
          annotation: annotation,
          group: group,
          meta: %{
            native_only?:
              cmd.name in [:inspect_review_check, :try_review_check, :manage_review_checks]
          }
        }
      end)
    catch
      :exit, _ ->
        Minga.Log.warning(:editor, "Command registry not available")
        []
    end
  end

  defp live_items(project) do
    Enum.map(Admission.offers(project), fn offer ->
      %Item{
        id: {:run_review_check, offer},
        label: offer.description,
        description: offer.name,
        search_text: offer.name,
        annotation: "Trial",
        group: "Review checks",
        meta: %{native_only?: true}
      }
    end)
  end

  @doc """
  Sorts commands by frecency (then name) and assigns `"Recent"` / `all_group` headers.

  When no command has recorded frecency, assigns `default_group` to every command.
  """
  @spec grouped_commands([command], String.t(), String.t() | nil) ::
          [{command, String.t() | nil}]
        when command: %{name: atom()}
  def grouped_commands(commands, all_group, default_group) do
    scores = fetch_command_frecency()
    has_recent? = Enum.any?(commands, &(Map.get(scores, &1.name, 0) > 0))

    commands
    |> sort_commands(scores)
    |> assign_groups(scores, has_recent?, all_group, default_group)
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:run_review_check, _offer} = command}, state),
    do: Map.put(state, :pending_command, command)

  def on_select(%Item{id: command_name}, state) do
    case lookup_command(command_name) do
      %Command{option_toggle: opt} = cmd when opt != nil ->
        open_scope_picker(state, cmd)

      _ ->
        Map.update(state, :pending_command, command_name, fn _ -> command_name end)
    end
  end

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: name}) when is_atom(name) do
    [{"Run", :run}, {"Copy command name", :copy_name}]
  end

  def actions(_item), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:run, %Item{id: command_name}, state) when is_atom(command_name) do
    case lookup_command(command_name) do
      %Command{option_toggle: opt} = cmd when opt != nil ->
        open_scope_picker(state, cmd)

      _ ->
        MingaEditor.dispatch_command(state, command_name)
    end
  end

  def on_action(:copy_name, %Item{id: command_name}, state) when is_atom(command_name) do
    name = ":#{command_name}"
    Clipboard.write_async(name)
    NoticeWorkflow.publish(state, "Copied #{name}")
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(:copy_name, _item), do: :stay_open
  def action_disposition(_action, _item), do: :close

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec lookup_command(atom()) :: Command.t() | nil
  defp lookup_command(name) do
    case Command.lookup(name) do
      {:ok, cmd} -> cmd
      :error -> nil
    end
  catch
    :exit, _ -> nil
  end

  # Opens the scope picker for a scopeable command. Reads the current
  # value from the active buffer, computes the new value, and passes
  # both through the picker context.
  @spec open_scope_picker(term(), Command.t()) :: term()
  defp open_scope_picker(state, cmd) do
    option_name = Command.option_name(cmd)
    buf = state.workspace.buffers.active

    current_value =
      if is_pid(buf) do
        Buffer.get_option(buf, option_name)
      else
        nil
      end

    new_value = Command.compute_new_value(cmd, current_value)

    context = %{
      option_name: option_name,
      new_value: new_value,
      command_name: cmd.name,
      command_description: cmd.description
    }

    PickerUI.open(state, OptionScopeSource, context)
  end

  @spec fetch_command_frecency() :: %{atom() => non_neg_integer()}
  defp fetch_command_frecency do
    Project.command_frecency_scores()
  catch
    :exit, _ -> %{}
  end

  @recent_group_limit 5

  @spec sort_commands([command], %{atom() => non_neg_integer()}) :: [command]
        when command: %{name: atom()}
  defp sort_commands(commands, scores) do
    Enum.sort_by(commands, fn %{name: name} ->
      {-Map.get(scores, name, 0), Atom.to_string(name)}
    end)
  end

  @spec assign_groups(
          [command],
          %{atom() => non_neg_integer()},
          boolean(),
          String.t(),
          String.t() | nil
        ) ::
          [{command, String.t() | nil}]
        when command: %{name: atom()}
  defp assign_groups(commands, _scores, false, _all_group, default_group),
    do: Enum.map(commands, &{&1, default_group})

  defp assign_groups(commands, scores, true, all_group, _default_group) do
    {recent, rest} =
      Enum.split_with(commands, fn %{name: name} -> Map.get(scores, name, 0) > 0 end)

    {top_recent, extra_recent} = Enum.split(recent, @recent_group_limit)
    all_commands = Enum.sort_by(extra_recent ++ rest, &Atom.to_string(&1.name))

    Enum.map(top_recent, &{&1, "Recent"}) ++ Enum.map(all_commands, &{&1, all_group})
  end

  @spec build_keybind_map() :: %{atom() => String.t()}
  defp build_keybind_map do
    Keymap.default_bindings()
    |> Enum.into(%{}, fn {keys, command, _desc} ->
      key_str =
        Enum.map_join(keys, " ", fn {codepoint, _mods} ->
          <<codepoint::utf8>>
        end)

      {command, key_str}
    end)
  end
end
