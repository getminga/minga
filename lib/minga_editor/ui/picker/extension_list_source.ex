defmodule MingaEditor.UI.Picker.ExtensionListSource do
  @moduledoc """
  Picker source for `SPC h e l`: your extensions in the order your config declares them.

  Each row is the extension's name and one quiet value. An installed extension shows its version. One that installs in the background shows its stage instead (Waiting, Resolving, Downloading, Compiling, Ready or Failed) in a status chip whose tone colors Ready and Failed, and the title counts what is installing and what failed (`docs/design/surfaces.md`, "Extensions"). Rows keep their place and their identity while their stage changes, so a list left open updates in place without moving the selection.

  Choosing an installing row opens its installer output; Retry install and Show output are also in the row's actions. With no extensions, it offers offline discovery in Help and a route to your config, where extensions are declared.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Extension.InstallJob
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias MingaEditor.Commands.Extensions, as: ExtensionCommands
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status

  @impl true
  @spec title() :: String.t()
  def title, do: header([])

  @doc "Opens the list, titled with the editor's installs."
  @spec open(MingaEditor.State.t()) :: MingaEditor.State.t()
  def open(state) do
    state
    |> MingaEditor.PickerUI.open(__MODULE__)
    |> retitle()
  end

  @doc """
  The list's title for these installs: "Extensions", then how many are installing and how many failed when any are.
  """
  @spec header([InstallJob.t()]) :: String.t()
  def header(jobs) when is_list(jobs) do
    installing = Enum.count(jobs, &InstallJob.active?/1)
    failed = Enum.count(jobs, &(&1.stage == :failed))

    ["Extensions", count_part("◌", installing, "installing"), count_part("◆", failed, "failed")]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("   ")
  end

  @spec count_part(String.t(), non_neg_integer(), String.t()) :: String.t() | nil
  defp count_part(_mark, 0, _word), do: nil
  defp count_part(mark, count, word), do: "#{mark} #{count} #{word}"

  @doc """
  Relists an open `SPC h e l` after an install changed, keeping the query and the selected row. Any other picker, or none, is left alone.
  """
  @spec installs_changed(MingaEditor.State.t()) :: MingaEditor.State.t()
  def installs_changed(
        %{
          shell_runtime: %{
            state: %{
              modal:
                {:picker, %{picker_ui: %{source: __MODULE__, picker: %MingaEditor.UI.Picker{}}}}
            }
          }
        } = state
      ),
      do: state |> MingaEditor.PickerUI.refresh_items() |> retitle()

  def installs_changed(state), do: state

  @spec retitle(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp retitle(state),
    do: MingaEditor.PickerUI.retitle(state, header(state.feedback.extension_installs))

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{extension_installs: jobs, extension_registry: registry}) do
    versions =
      registry
      |> ExtSupervisor.list_extensions()
      |> Map.new(fn {name, version, status} -> {name, {version, status}} end)

    jobs = Map.new(jobs, &{&1.name, &1})

    for {name, entry} <- ExtRegistry.in_config_order(registry) do
      row(name, entry, Map.get(jobs, name), Map.get(versions, name, {"unknown", :stopped}))
    end
  end

  # A background install keeps its stage word for this run, so Ready shows beside the installs still running.
  @spec row(atom(), Minga.Extension.Entry.t(), InstallJob.t() | nil, {String.t(), atom()}) ::
          Item.t()
  defp row(name, entry, nil, {version, status}) do
    %Item{
      id: {:extension, name},
      label: to_string(name),
      description: "v#{version}",
      search_text: source_label(entry),
      meta: %{install: nil, status: status}
    }
  end

  defp row(name, entry, %InstallJob{stage: stage}, _version_and_status) do
    %Item{
      id: {:extension, name},
      label: to_string(name),
      status: stage_status(stage),
      search_text: source_label(entry),
      meta: %{install: stage}
    }
  end

  @spec stage_status(InstallJob.stage()) :: Status.t()
  defp stage_status(:ready), do: Status.new(:ready, "Ready")
  defp stage_status(:failed), do: Status.new(:error, "Failed")
  defp stage_status(:waiting), do: Status.new(:neutral, "Waiting")
  defp stage_status(:resolving), do: Status.new(:checking, "Resolving")
  defp stage_status(:downloading), do: Status.new(:checking, "Downloading")
  defp stage_status(:compiling), do: Status.new(:checking, "Compiling")

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{query: query, total: total}) do
    title =
      case {total, String.trim(query)} do
        {0, _query} -> "No extensions installed."
        {_total, name} -> "No extension matches #{Empty.quoted(name)}."
      end

    %Empty{
      typing?: total > 0,
      title: title,
      why: "Extensions add languages, tools and commands.",
      rows: next_steps(total)
    }
  end

  @spec next_steps(non_neg_integer()) :: [Item.t()]
  defp next_steps(0) do
    [
      Empty.row({:command, :extension_browse_documented}, "Browse documented extensions", "↩"),
      Empty.command_row(:open_config, "Open your config")
    ]
  end

  defp next_steps(_total), do: [Empty.command_row(:open_config, "Open your config")]

  @impl true
  @spec actions(Item.t()) :: [MingaEditor.UI.Picker.Source.action_entry()]
  def actions(%Item{id: {:extension, _name}, meta: %{install: :failed}}),
    do: [{"Show output", :output}, {"Retry install", :retry}, {"Open your config", :open_config}]

  def actions(%Item{id: {:extension, _name}, meta: %{install: nil}}),
    do: [{"Open your config", :open_config}]

  def actions(%Item{id: {:extension, _name}}),
    do: [{"Show output", :output}, {"Open your config", :open_config}]

  def actions(%Item{}), do: []

  @impl true
  @spec on_action(term(), Item.t(), MingaEditor.State.t()) :: MingaEditor.State.t()
  def on_action(:retry, %Item{id: {:extension, name}}, state),
    do: ExtensionCommands.retry_install(state, name)

  def on_action(:output, %Item{id: {:extension, name}}, state),
    do: ExtensionCommands.show_install_output(state, name)

  def on_action(:open_config, _item, state),
    do: state |> MingaEditor.Commands.execute(:open_config) |> settled()

  @spec settled(MingaEditor.State.t() | {MingaEditor.State.t(), term()}) :: MingaEditor.State.t()
  defp settled({state, _action}), do: state
  defp settled(state), do: state

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, _step}} = item, state), do: Empty.run_command(item, state)

  def on_select(%Item{id: {:extension, name}, meta: %{install: stage}}, state)
      when is_atom(stage) and stage != nil,
      do: ExtensionCommands.show_install_output(state, name)

  def on_select(%Item{label: name, description: version, search_text: source, meta: meta}, state),
    do:
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
        state,
        "#{name} #{version} · #{Map.get(meta, :status)} · #{source}"
      )

  @spec source_label(Minga.Extension.Entry.t()) :: String.t()
  defp source_label(%{source: {:path, path}}), do: "path: #{path}"
  defp source_label(%{source: {:git, %{url: url}}}), do: "git: #{url}"
  defp source_label(%{source: {:hex, %{package: pkg}}}), do: "hex: #{pkg}"
  defp source_label(_entry), do: "unknown source"
end
