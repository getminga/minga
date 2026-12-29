defmodule MingaProjectSessions do
  @moduledoc "An example Sessions replacement that groups conversations by project."

  alias MingaAgent.SessionCatalog
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow

  @id "project_sessions"
  @source :config
  @feature :project_sessions
  @initial %{selection: nil, folded: MapSet.new(), preview: nil, armed_until: nil}
  @keys %{
    ?j => "select_next",
    ?k => "select_prev",
    ?\r => "visit",
    ?p => "peek",
    ?r => "refresh",
    ?q => "close",
    27 => "close"
  }

  @spec register() :: :ok | {:error, term()}
  def register do
    Sidebar.register(@source, %{
      id: @id,
      display_name: "Project Sessions",
      description: "Grouped saved conversations",
      semantic_kind: "session_projects",
      preferred_width: 40,
      notify_on_close?: true,
      action_handler: {__MODULE__, :handle_action}
    })
  end

  @spec handle_action(MingaEditor.State.t(), String.t(), map()) ::
          MingaEditor.State.t() | :unhandled
  def handle_action(_state, "activate", %{config_dir: dir}) when is_binary(dir), do: :unhandled

  def handle_action(state, "activate", _context) do
    table = Sidebar.table_for(state)
    :ok = Sidebar.focus(table, @source, @id)
    update(state, presentation(state))
  end

  def handle_action(state, "reveal", %{item_id: nil}), do: handle_action(state, "activate", %{})

  def handle_action(state, "reveal", %{item_id: id, armed_until_ms: until}) do
    case Enum.find(sessions(state), &(&1.key == id)) do
      %{project_path: project} ->
        current = presentation(state)
        folded = MapSet.delete(current.folded, project)
        :ok = Sidebar.focus(Sidebar.table_for(state), @source, @id)

        update(state, %{current | selection: id, folded: folded, preview: nil, armed_until: until})

      nil ->
        :unhandled
    end
  end

  def handle_action(state, "toggle", context) do
    if match?({:ok, %{focused?: true}}, Sidebar.state(Sidebar.table_for(state), @source, @id)),
      do: handle_action(state, "close", context),
      else: handle_action(state, "activate", context)
  end

  def handle_action(state, "close", _context) do
    table = Sidebar.table_for(state)
    :ok = Sidebar.set_visible(table, @source, @id, false)
    :ok = Sidebar.set_focused(table, @source, @id, false)
    put_presentation(state, %{presentation(state) | preview: nil, armed_until: nil})
  end

  def handle_action(state, "release", _context) do
    :ok = Sidebar.set_focused(Sidebar.table_for(state), @source, @id, false)
    state
  end

  def handle_action(state, "visit", %{item_id: id}), do: visit(state, id)

  def handle_action(state, "view_diff", %{item_id: id, control_value: offered}) do
    with {offer, ""} when offer > 0 <- Integer.parse(offered),
         %{pid: pid} <- Map.get(task_targets(state), id) do
      case TasksDrawerWorkflow.open_approval_diff(state, pid, offer) do
        ^state -> state
        next -> handle_action(next, "release", %{})
      end
    else
      _stale -> state
    end
  end

  def handle_action(state, "select_next", _context), do: move(state, presentation(state), 1)
  def handle_action(state, "select_prev", _context), do: move(state, presentation(state), -1)

  def handle_action(state, "peek", _context) do
    current = presentation(state)
    update(state, %{current | preview: toggle_preview(current)})
  end

  def handle_action(state, "refresh", _context), do: update(state, presentation(state))

  def handle_action(state, "key", %{codepoint: key, modifiers: 0}) do
    current = presentation(state)

    armed? =
      is_integer(current.armed_until) and
        System.monotonic_time(:millisecond) < current.armed_until

    case Map.get(@keys, key) do
      action when is_binary(action) and (not armed? or key in [?j, ?k, 27]) ->
        Sidebar.dispatch_action(Sidebar.table_for(state), state, @id, action, %{
          origin: :keyboard,
          item_id: current.selection
        })

      _ignored ->
        state
    end
  end

  def handle_action(_state, _action, _context), do: :unhandled

  defp visit(state, "project:" <> project = id) do
    current = presentation(state)

    folded =
      if MapSet.member?(current.folded, project),
        do: MapSet.delete(current.folded, project),
        else: MapSet.put(current.folded, project)

    update(state, %{current | selection: id, folded: folded, preview: nil})
  end

  defp visit(state, "session:" <> session_id = id) do
    root = EditorAPI.project_root(state)

    case Enum.find(sessions(state), &(&1.id == session_id)) do
      %{project_path: ^root} ->
        state
        |> put_presentation(%{presentation(state) | selection: id, preview: nil})
        |> handle_action("close", %{})
        |> Agent.open_session(session_id)

      _other ->
        EditorAPI.notice(state, "Open this project to resume its conversation")
    end
  end

  defp visit(state, _id), do: state

  defp move(state, current, step) do
    ids = Enum.map(rows(current, sessions(state)), & &1.id)

    case Enum.find_index(ids, &(&1 == current.selection)) do
      nil ->
        state

      index ->
        selected = Enum.at(ids, max(0, min(index + step, length(ids) - 1)))
        update(state, %{current | selection: selected, preview: nil})
    end
  end

  defp toggle_preview(%{selection: "session:" <> _ = id, preview: preview}),
    do: if(preview == id, do: nil, else: id)

  defp toggle_preview(_current), do: nil

  defp update(state, current) do
    rows = rows(current, sessions(state))

    selected =
      if Enum.any?(rows, &(&1.id == current.selection)),
        do: current.selection,
        else: get_in(rows, [Access.at(0), :id])

    current = %{current | selection: selected}

    :ok =
      Sidebar.publish_snapshot(Sidebar.table_for(state), @source, @id, %{
        rows: rows,
        selected_id: selected,
        status: if(rows == [], do: :empty, else: :ready),
        message: if(rows == [], do: "No saved project sessions")
      })

    put_presentation(state, current)
  end

  defp put_presentation(state, current) do
    %{state | workspace: Workspace.put_feature_state(state.workspace, @source, @feature, current)}
  end

  defp rows(current, records) do
    records
    |> Enum.group_by(& &1.project_path)
    |> Enum.sort_by(fn {project, _} -> Path.basename(project) end)
    |> Enum.flat_map(fn {project, sessions} ->
      folded? = MapSet.member?(current.folded, project)

      disclosure = if folded?, do: "▸", else: "▾"

      heading = %{
        id: "project:" <> project,
        text: disclosure <> " " <> Path.basename(project),
        badge: Integer.to_string(length(sessions))
      }

      [heading | if(folded?, do: [], else: Enum.map(sessions, &session_row(&1, current.preview)))]
    end)
  end

  defp session_row(session, preview) do
    %{
      id: session.key,
      text: session.custom_title || session.title,
      indent: 1,
      subtitle: if(preview == session.key, do: session.preview),
      actions:
        if(session.offer > 0,
          do: [
            %{
              action_id: "view_diff",
              label: "Review",
              accessibility_label: "Review approval",
              value: Integer.to_string(session.offer)
            }
          ],
          else: []
        )
    }
  end

  defp sessions(state) do
    targets = task_targets(state)

    saved =
      for session <- saved_sessions() do
        key = "session:" <> session.id

        offer =
          case Map.fetch(targets, key) do
            {:ok, task} -> task.offer
            :error -> 0
          end

        Map.merge(session, %{key: key, offer: offer})
      end

    saved_keys = MapSet.new(saved, & &1.key)
    saved ++ Enum.reject(Map.values(targets), &MapSet.member?(saved_keys, &1.key))
  end

  defp task_targets(state) do
    Map.new(state.agent_connection.tasks.entries, fn {pid, task} ->
      id = task.task_id
      key = if is_binary(id), do: "session:" <> id, else: "live:#{inspect(pid)}"

      {key,
       %{
         id: id,
         key: key,
         title: task.title || "Live session",
         custom_title: nil,
         project_path: EditorAPI.project_root(state) || "Live",
         pid: pid,
         offer: MingaEditor.Agent.PendingApproval.offer(task.approval),
         preview: "Live session"
       }}
    end)
  end

  defp saved_sessions do
    {_version, records} = SessionCatalog.snapshot()

    Enum.filter(records, fn session ->
      is_binary(session.project_path) and not session.archived? and
        session.continuation_kind != :legacy_import_required
    end)
  end

  defp presentation(state),
    do: Workspace.get_feature_state(state.workspace, @source, @feature, @initial)
end

:ok = MingaProjectSessions.register()
:ok = MingaEditor.Extension.Sidebar.replace("sessions", "project_sessions")
