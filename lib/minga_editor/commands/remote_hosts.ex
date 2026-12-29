defmodule MingaEditor.Commands.RemoteHosts do
  @moduledoc "Explicit host and saved conversation actions, bound to the displayed destination."
  use MingaEditor.Commands.Provider

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Agent.ConversationRestore

  alias MingaEditor.Shell.Traditional.{HostsDrawer, HostsDrawerWorkflow, NoticeWorkflow}
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations, Remote}
  alias MingaEditor.State.Conversation.RemoteSession

  command(:remote_hosts, "Remote Hosts", requires_buffer: false)

  command(:connect_saved_conversation, "Connect saved conversation",
    requires_buffer: false,
    execute: &activate/1
  )

  @spec execute(State.t(), :remote_hosts) :: State.t()
  def execute(state, :remote_hosts), do: open(state)

  defp open(state, remote \\ nil),
    do: state |> monitor_owner() |> HostsDrawerWorkflow.open(conversation: remote)

  defp monitor_owner(state) do
    case {GenServer.whereis(state.remote.manager), state.remote.manager_monitor} do
      {nil, _} ->
        state

      {pid, {pid, _}} ->
        state

      {pid, _} ->
        ref = :erlang.monitor(:process, pid, [{:tag, :remote_manager_down}])
        %{state | remote: Remote.put_manager_monitor(state.remote, {pid, ref})}
    end
  end

  @spec owner_down(State.t(), pid(), reference()) :: State.t()
  def owner_down(%{remote: %{manager_monitor: {pid, ref}}} = state, pid, ref) do
    state = %{state | remote: Remote.put_manager_monitor(state.remote, nil)}

    state =
      Enum.reduce(state.conversations, state, fn
        {_id,
         %{
           remote_session:
             %RemoteSession{connection_status: :disconnected, activation: phase} = remote
         }},
        acc
        when phase in [:checking, :connecting] or
               (is_tuple(phase) and elem(phase, 0) == :attaching) ->
          set(
            acc,
            RemoteSession.activation(remote, {:failed, "Connection interrupted. Connect again."})
          )

        _, acc ->
          acc
      end)

    HostsDrawerWorkflow.fail(state, "Connection interrupted. Refresh Remote Hosts.")
  end

  def owner_down(state, _, _), do: state

  @spec choose(State.t(), RemoteSession.t(), ConnectionManager.destination()) :: State.t()
  def choose(state, remote, row) do
    if current?(state, remote), do: connect(state, remote, row), else: state
  end

  @spec disconnected(State.t()) :: RemoteSession.t() | nil
  def disconnected(state) do
    case Conversations.fetch(state, Conversations.focused_id(state)) do
      {:ok, %{remote_session: %RemoteSession{connection_status: :disconnected} = remote}} ->
        remote

      _ ->
        nil
    end
  end

  @spec activate(State.t()) :: State.t()
  def activate(state), do: activate(state, disconnected(state))

  @spec activate(State.t(), RemoteSession.t() | nil) :: State.t()
  def activate(state, nil), do: state

  def activate(state, %RemoteSession{activation: phase} = remote)
      when phase in [:checking, :connecting] or (is_tuple(phase) and elem(phase, 0) == :attaching) do
    ConnectionManager.cancel({:session, remote}, state.remote.manager)

    state
    |> ConversationRestore.cancel_remote({remote.session_id, remote.server_name})
    |> set(RemoteSession.activation(remote, :idle))
  end

  def activate(state, %RemoteSession{endpoint: nil} = remote), do: open(state, remote)

  def activate(state, remote) do
    state = monitor_owner(state)
    pending = RemoteSession.activation(remote, :checking)
    ConnectionManager.lookup({:session, pending}, state.remote.manager)
    set(state, pending)
  end

  @doc "Only the manager's retry of a lost lease may resume that lease's mounted conversations."
  @spec resume(State.t(), ConnectionManager.destination() | nil) :: State.t()
  def resume(state, nil), do: state

  def resume(state, %{revision: revision, name: name} = row) do
    Enum.reduce(state.conversations, state, fn
      {id,
       %{remote_session: %RemoteSession{retry_revision: ^revision, server_name: ^name} = remote}},
      acc ->
        if Conversations.mounted?(acc, id) and remote.endpoint == Atom.to_string(row.node),
          do: connect(acc, remote, row),
          else: acc

      _, acc ->
        acc
    end)
  end

  @doc "Closing a pane withdraws its outstanding activation, not other users of the host."
  @spec abandon(State.t(), String.t()) :: State.t()
  def abandon(state, id) do
    case Conversations.fetch(state, id) do
      {:ok, %{remote_session: %RemoteSession{connection_status: :disconnected} = remote}} ->
        if remote.activation in [:checking, :connecting] or
             match?({:attaching, _}, remote.activation),
           do: activate(state, remote),
           else: set(state, RemoteSession.activation(remote, :idle))

      _ ->
        state
    end
  end

  @spec click_session(State.t(), pos_integer()) :: State.t()
  def click_session(state, offer) do
    id = state.last_conversation

    case Map.get(state.conversations, id) do
      %{remote_session: %RemoteSession{offer: ^offer, connection_status: :disconnected} = remote} ->
        if pane_visible?(state, id), do: activate(state, remote), else: state

      _ ->
        state
    end
  end

  defp pane_visible?(state, id) do
    Enum.any?(state.workspace.windows.map, fn {_, window} ->
      window.content == {:agent_chat, id}
    end)
  end

  defp set(state, remote),
    do:
      Conversations.update(state, remote.session_id, &Conversation.set_remote_session(&1, remote))

  defp current?(state, remote),
    do: match?({:ok, %{remote_session: ^remote}}, Conversations.fetch(state, remote.session_id))

  defp connect(state, remote, row) do
    pending = RemoteSession.activation(remote, :connecting)
    ConnectionManager.connect(row, {:session, pending}, state.remote.manager)
    set(state, pending)
  end

  @spec receive_result(State.t(), term(), term()) :: State.t()
  def receive_result(state, {:session, remote}, result) do
    if current?(state, remote) do
      session_result(state, remote, result)
    else
      ConnectionManager.cancel({:session, remote}, state.remote.manager)
      state
    end
  end

  def receive_result(state, {:host, _}, {:error, :cancelled}), do: state

  def receive_result(state, {:host, name}, {:error, reason}),
    do: NoticeWorkflow.publish(state, "#{name}: #{HostsDrawer.error_message(reason)}")

  def receive_result(state, {:host, _}, _), do: state

  def receive_result(state, {:credentials, mode, opts}, result),
    do: MingaEditor.Commands.RemoteCredentials.loaded(state, mode, opts, result)

  def receive_result(state, tag, result),
    do: HostsDrawerWorkflow.receive_result(state, tag, result)

  defp session_result(state, remote, {:ok, rows}) do
    case Enum.find(
           rows,
           &(&1.name == remote.server_name and Atom.to_string(&1.node) == remote.endpoint)
         ) do
      nil ->
        idle = RemoteSession.activation(remote, :idle)
        state |> set(idle) |> open(idle)

      row ->
        connect(state, remote, row)
    end
  end

  defp session_result(state, remote, {:connected, row}) do
    pending = RemoteSession.activation(remote, {:attaching, row})
    state |> set(pending) |> ConversationRestore.reconnect(pending)
  end

  defp session_result(state, remote, {:error, reason}),
    do: set(state, RemoteSession.activation(remote, {:failed, HostsDrawer.error_message(reason)}))
end
