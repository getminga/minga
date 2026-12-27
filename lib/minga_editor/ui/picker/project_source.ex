defmodule MingaEditor.UI.Picker.ProjectSource do
  @moduledoc """
  Picker source for switching between known projects.

  Lists the projects known to the editor's own project service (`Minga.Project`, through the picker context's `project_server`), so an empty list means that profile has never opened a project. Selecting a project activates it on the same service and then opens the file finder scoped to its root.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.Frontend
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.TabWorkflow
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectRemoveSource
  alias MingaEditor.UI.Picker.Source

  alias Minga.Clipboard
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot

  @impl true
  @spec title() :: String.t()
  def title, do: "Switch project"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "switch"

  @impl true
  @spec layout() :: Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{project_server: server, project_root: project_root, capabilities: caps}) do
    active_root = resolve_active_root(project_root, server)
    file_location_actions? = file_location_actions?(caps)
    known = Project.known_projects(server)
    has_active? = active_root != nil and active_root in known

    known
    |> Enum.sort_by(fn root -> if root == active_root, do: 0, else: 1 end)
    |> Enum.map(fn root ->
      active? = active_root != nil and root == active_root

      group =
        cond do
          not has_active? -> nil
          active? -> "Active project"
          true -> "Other projects"
        end

      %Item{
        id: root,
        label: Path.basename(root),
        description: collapse_home(root),
        active: active?,
        group: group,
        meta: %{file_location_actions?: file_location_actions?}
      }
    end)
  catch
    :exit, _ -> []
  end

  @spec file_location_actions?(term()) :: boolean()
  defp file_location_actions?(%Capabilities{} = caps),
    do: Capabilities.supports_file_location_actions?(caps)

  defp file_location_actions?(_caps), do: false

  @doc "Returns the platform-appropriate label for revealing a path in the OS file manager."
  @spec reveal_label({atom(), atom()}) :: String.t()
  def reveal_label(os_type \\ :os.type())
  def reveal_label({:unix, :darwin}), do: "Reveal in Finder"
  def reveal_label(_other), do: "Reveal in File Manager"

  @doc "Collapses a leading home directory path to `~` for display."
  @spec collapse_home(String.t(), String.t() | nil) :: String.t()
  def collapse_home(path, home \\ System.user_home())

  def collapse_home(path, home) when is_binary(path) and is_binary(home) and home != "" do
    cond do
      path == home -> "~"
      String.starts_with?(path, home <> "/") -> "~" <> String.trim_leading(path, home)
      true -> path
    end
  end

  def collapse_home(path, _home) when is_binary(path), do: path

  @doc """
  Returns the shared Project Act Menu actions in display order.

  Shared with `*home*` so project cards and `SPC p p` offer the exact same wording and actions.
  """
  @spec project_actions(keyword()) :: [Source.action_entry()]
  def project_actions(opts \\ []) do
    file_location_actions? =
      Keyword.get(opts, :file_location_actions?, Keyword.get(opts, :gui?, false))

    os_type = Keyword.get_lazy(opts, :os_type, &:os.type/0)

    native =
      if file_location_actions? do
        [{reveal_label(os_type), :reveal}, {"Open in Terminal", :terminal}]
      else
        []
      end

    [
      {"Switch to project", :switch},
      {"Open project home", :open_home},
      {"Copy path", :copy_path}
    ] ++ native ++ [{"Remove from known projects", :remove}]
  end

  @doc "Executes a shared Project Act Menu action for `root_path`."
  @spec run_project_action(atom(), String.t(), term()) :: term()
  def run_project_action(:switch, root_path, state) when is_binary(root_path) do
    case Root.directory(root_path) do
      {:ok, root} -> activate_project(root, state)
      {:error, _reason} -> state
    end
  catch
    :exit, _ -> state
  end

  def run_project_action(:open_home, root_path, state) when is_binary(root_path) do
    case Root.directory(root_path) do
      {:ok, root} -> activate_project_home(root, state)
      {:error, _reason} -> state
    end
  catch
    :exit, _ -> state
  end

  def run_project_action(:copy_path, root_path, state) when is_binary(root_path) do
    Clipboard.write_async(root_path)
    NoticeWorkflow.publish(state, "Copied #{collapse_home(root_path)}")
  end

  def run_project_action(action, root_path, state)
      when action in [:reveal, :terminal] and is_binary(root_path) do
    if Capabilities.supports_file_location_actions?(state.frontend.capabilities) and
         state.frontend.port_manager do
      Frontend.send_commands(state.frontend.port_manager, [
        Protocol.encode_file_location_action(action, root_path)
      ])
    end

    state
  end

  def run_project_action(:remove, root_path, state) when is_binary(root_path) do
    PromptUI.open(state, MingaEditor.UI.Prompt.ProjectRemoveConfirm,
      label: ProjectRemoveSource.confirmation_label(root_path),
      context: %{path: root_path}
    )
  end

  def run_project_action(_action, _root_path, state), do: state

  @impl true
  @spec actions(Item.t()) :: [Source.action_entry()]
  def actions(%Item{id: {:next_step, _step}}), do: []

  def actions(%Item{id: root_path, meta: meta}) when is_binary(root_path) do
    file_location_actions? =
      Map.get(meta, :file_location_actions?, Map.get(meta, :gui?, false))

    project_actions(file_location_actions?: file_location_actions?)
  end

  def actions(%Item{}), do: []

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(action, %Item{id: root_path}, state) when is_binary(root_path) do
    run_project_action(action, root_path, state)
  end

  def on_action(_action, _item, state), do: state

  @impl true
  @spec action_disposition(term(), Item.t()) :: Source.action_disposition()
  def action_disposition(action, _item) when action in [:copy_path, :reveal, :terminal],
    do: :stay_open

  def action_disposition(_action, _item), do: :close

  @doc """
  With no known projects, says how Minga learns them and offers to add a folder or open a file; with a query that matches none, says so and offers the same.
  """
  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{query: query, total: total}) do
    {title, why} =
      case {total, String.trim(query)} do
        {0, _query} ->
          {"No projects yet.", "Minga remembers folders you open."}

        {_total, name} ->
          {"No project matches #{Empty.quoted(name)}.", "Minga remembers folders you open."}
      end

    %Empty{
      typing?: total > 0,
      title: title,
      why: why,
      rows: [
        Empty.command_row(:project_add, "Add a folder"),
        Empty.command_row(:find_file, "Open a file")
      ]
    }
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:next_step, _step}} = item, state), do: Empty.run_command(item, state)

  def on_select(%Item{id: root_path}, state) when is_binary(root_path) do
    run_project_action(:switch, root_path, state)
  end

  @spec resolve_active_root(String.t() | nil, GenServer.server()) :: String.t() | nil
  defp resolve_active_root(root, _server) when is_binary(root) and root != "", do: root

  defp resolve_active_root(_root, server) do
    Project.root(server)
  catch
    :exit, _ -> nil
  end

  @spec activate_project(Root.t(), term()) :: term()
  defp activate_project(%Root{} = root, state) do
    case Project.activate(state.interaction.project_server, root) do
      {:ok, %WorkspaceSnapshot{root: installed_root}} ->
        state
        |> FileTreeFreshness.update_project_root(installed_root.path)
        |> PickerUI.open(FileSource, %{project_root: installed_root})

      {:error, _reason} ->
        state
    end
  end

  @spec activate_project_home(Root.t(), term()) :: term()
  defp activate_project_home(%Root{} = root, state) do
    case Project.activate(state.interaction.project_server, root) do
      {:ok, %WorkspaceSnapshot{root: installed_root}} ->
        state
        |> FileTreeFreshness.update_project_root(installed_root.path)
        |> TabWorkflow.leave_to_home()

      {:error, _reason} ->
        state
    end
  end
end
