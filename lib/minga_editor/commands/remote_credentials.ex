defmodule MingaEditor.Commands.RemoteCredentials do
  @moduledoc """
  Editor commands for explicitly sending one local provider credential to a registered remote headless Minga server or removing a remote copy.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Remote
  alias MingaEditor.UI.Picker.RemoteCredentialSource
  alias MingaEditor.UI.Picker.RemoteServerSource

  @type state :: EditorState.t()

  @doc "Opens Send for the focused driver's grant, otherwise asks for an explicit destination if the saved pane is disconnected."
  @spec open_send(state(), keyword()) :: state()
  def open_send(%EditorState{} = state, opts \\ []) when is_list(opts),
    do: open(state, :send, opts)

  @doc "Opens Remove for the focused driver's grant, otherwise asks for an explicit destination if the saved pane is disconnected."
  @spec open_remove(state(), keyword()) :: state()
  def open_remove(%EditorState{} = state, opts \\ []) when is_list(opts),
    do: open(state, :remove, opts)

  @spec open_send_for_server(state(), String.t(), keyword()) :: state()
  def open_send_for_server(state, name, opts \\ []), do: open_for_server(state, :send, name, opts)

  @spec open_remove_for_server(state(), String.t(), keyword()) :: state()
  def open_remove_for_server(state, name, opts \\ []),
    do: open_for_server(state, :remove, name, opts)

  defp open_for_server(state, mode, name, opts) do
    case get_in(opts, [:transfer_opts, :destination]) do
      %{name: ^name} = row -> provider(state, mode, row, opts)
      _ -> lookup(state, mode, opts, :choose)
    end
  end

  defp open(state, mode, opts) do
    case focused_target(state) do
      %{} = row -> provider(state, mode, row, opts)
      choice -> lookup(state, mode, opts, choice)
    end
  end

  defp provider(state, mode, row, opts) do
    if row.owner == GenServer.whereis(state.remote.manager) and ConnectionManager.offered?(row) do
      transfer_opts = Keyword.put(Keyword.get(opts, :transfer_opts, []), :destination, row)
      context = %{mode: mode, server_name: row.name, transfer_opts: transfer_opts}

      PickerUI.open(
        state,
        RemoteCredentialSource,
        maybe_put(context, :candidates, opts[:candidates])
      )
    else
      NoticeWorkflow.publish(state, "Destination changed. Choose the host again.")
    end
  end

  defp focused_target(state) do
    case Conversations.fetch(state, focused_id(state)) do
      {:ok,
       %{
         remote_session: %{connection_status: :connected, server_name: name},
         remote_driver: %{destination: %{name: name} = row}
       }} ->
        row

      {:ok, %{remote_session: %{}}} ->
        :choose

      _ ->
        :local
    end
  end

  defp focused_id(state),
    do: Conversations.window_id(state.workspace.windows, state.workspace.windows.active)

  defp origin(state),
    do:
      {state.workspace.windows.active, state.workspace.buffers.active, focused_id(state),
       state.interaction.generation}

  defp lookup(state, mode, opts, choice) do
    case GenServer.whereis(state.remote.manager) do
      nil ->
        inventory(state, mode, opts, choice, {:error, :unavailable})

      manager ->
        state = MingaEditor.Remote.Operation.watch_manager(state, manager)
        ref = make_ref()
        lookup = {manager, ref, {origin(state), mode, opts, choice}}
        ConnectionManager.lookup({:credentials, manager, ref}, manager)
        %{state | remote: Remote.put_credential_lookup(state.remote, lookup)}
    end
  end

  @spec loaded(state(), pid(), reference(), term()) :: state()
  def loaded(
        %{remote: %{credential_lookup: {manager, ref, {origin, mode, opts, choice}}}} = state,
        manager,
        ref,
        result
      ) do
    state = %{state | remote: Remote.put_credential_lookup(state.remote, nil)}

    if Process.alive?(manager) and GenServer.whereis(state.remote.manager) == manager and
         origin(state) == origin and state.session.pending_quit == nil and
         state.shell_runtime.state.modal == :none do
      inventory(state, mode, opts, choice, result)
    else
      state
    end
  end

  def loaded(state, _, _, _), do: state

  defp inventory(state, _, _, _, {:error, reason}),
    do:
      NoticeWorkflow.publish(
        state,
        MingaEditor.Shell.Traditional.HostsDrawer.error_message(reason)
      )

  defp inventory(state, _, _, _, {:ok, []}),
    do:
      NoticeWorkflow.publish(
        state,
        "No registered remote servers configured. Run `minga remote setup <ssh-target>` first."
      )

  defp inventory(state, mode, opts, :local, {:ok, [row]}), do: provider(state, mode, row, opts)

  defp inventory(state, mode, opts, _, {:ok, rows}) do
    PickerUI.open(state, RemoteServerSource, %{
      intent: if(mode == :send, do: :send_credentials, else: :remove_credentials),
      nodes: Enum.map(rows, &{&1.name, &1.node, &1.status}),
      destinations: rows,
      transfer_opts: Keyword.get(opts, :transfer_opts, [])
    })
  end

  command(:send_remote_credentials, "Send provider credentials to a registered remote server",
    requires_buffer: false,
    execute: &open_send/1
  )

  command(:remove_remote_credentials, "Remove a stored provider credential from a remote server",
    requires_buffer: false,
    execute: &open_remove/1
  )

  @doc "Returns the display name of this conversation only. Never use it as transfer authority."
  @spec remote_server_for_conversation(state(), String.t() | nil, pid() | nil) :: String.t() | nil
  def remote_server_for_conversation(%EditorState{} = state, conversation_id, session) do
    with id when is_binary(id) <- conversation_id,
         {:ok, %{remote_session: %{server_name: server_name}}} when is_binary(server_name) <-
           Conversations.fetch(state, id) do
      server_name
    else
      _other -> remote_server_for_session(session)
    end
  end

  @doc "Returns the registered server name of the active remote conversation, or nil if local or none."
  @spec active_remote_server(state()) :: String.t() | nil
  def active_remote_server(%EditorState{} = state) do
    remote_server_for_conversation(state, focused_id(state), nil)
  end

  @spec remote_server_for_session(pid() | nil) :: String.t() | nil
  defp remote_server_for_session(pid) when is_pid(pid) and node(pid) != node() do
    case ConnectionManager.server_name_for_node(node(pid)) do
      {:ok, server_name} -> server_name
      {:error, :not_found} -> nil
    end
  end

  defp remote_server_for_session(_local), do: nil

  @spec maybe_put(map(), atom(), term()) :: map()
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
