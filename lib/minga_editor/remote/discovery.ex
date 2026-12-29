defmodule MingaEditor.Remote.Discovery do
  @moduledoc "One immutable session listing per confirmed endpoint. Refresh never opens or focuses a sidebar."
  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Remote.{Operation, SessionClient}
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Remote
  @behaviour Operation

  @spec refresh(State.t()) :: State.t()
  def refresh(state) do
    for %{status: :connected} = row <- ConnectionManager.destinations(state.remote.manager),
        reduce: state do
      current -> start(current, row)
    end
  end

  @spec start(State.t(), ConnectionManager.destination()) :: State.t()
  def start(state, row) do
    case state.remote.session_lists[row.name] do
      %{row: ^row, phase: :pending} ->
        state

      previous ->
        entries =
          case previous do
            %{row: ^row, entries: entries} -> entries
            _ -> []
          end

        id = make_ref()
        list = %{id: id, row: row, entries: entries, phase: :pending}

        state
        |> update(list)
        |> Operation.start(row, __MODULE__, {row.name, id}, fn ->
          SessionClient.list_sessions(row.node)
        end)
    end
  end

  @impl true
  @spec remote_result(State.t(), term(), term()) :: State.t()
  def remote_result(state, {name, id}, result) do
    case state.remote.session_lists[name] do
      %{id: ^id} = list ->
        next =
          case result do
            {:ok, entries} -> %{list | phase: :ready, entries: entries}
            _ -> unavailable(list)
          end

        update(state, next)

      _ ->
        state
    end
  end

  @spec disconnect(State.t(), String.t()) :: State.t()
  def disconnect(state, name) do
    case state.remote.session_lists[name] do
      nil -> state
      list -> update(state, unavailable(%{list | id: nil}))
    end
  end

  defp unavailable(list),
    do: %{list | phase: if(list.entries == [], do: :unavailable, else: :stale)}

  defp update(state, list) do
    name = list.row.name

    ready =
      for entry <- list.entries,
          list.phase == :ready,
          do: {entry.session_id, entry.pid, entry.details}

    remote = Remote.put_sessions(state.remote, name, ready)
    next = %{remote | session_lists: Map.put(remote.session_lists, name, list)}

    SessionsSidebarWorkflow.refresh_after_conversation_change(%{state | remote: next},
      remote_sessions: entries(next)
    )
  end

  @spec entries(Remote.t()) :: [map()]
  def entries(remote) do
    Enum.flat_map(remote.session_lists, fn {name, list} ->
      status =
        case {list.phase, list.entries} do
          {:ready, []} -> :empty
          {phase, _} -> phase
        end

      rows =
        for entry <- list.entries do
          %{
            server_name: name,
            session_id: entry.session_id,
            pid: entry.pid,
            details: entry.details,
            destination: list.row,
            phase: list.phase,
            token: if(list.phase == :ready, do: entry.token)
          }
        end

      if status == :ready, do: rows, else: [%{status: status, host: name} | rows]
    end)
  end
end
