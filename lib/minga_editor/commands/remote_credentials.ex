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
  alias MingaEditor.UI.Picker.RemoteCredentialSource
  alias MingaEditor.UI.Picker.RemoteServerSource

  @type state :: EditorState.t()

  @doc "Opens the Send provider credentials flow for the active remote server, sole registered host, or destination picker."
  @spec open_send(state(), keyword()) :: state()
  def open_send(%EditorState{} = state, opts \\ []) when is_list(opts) do
    case resolve_target_server(state, opts) do
      {:ok, server_name} ->
        open_send_for_server(state, server_name, opts)

      :lookup ->
        ConnectionManager.lookup({:credentials, :send, opts}, state.remote.manager)
        state

      :pick ->
        PickerUI.open(state, RemoteServerSource, %{
          intent: :send_credentials,
          nodes: Keyword.get_lazy(opts, :nodes, &ConnectionManager.connected_nodes/0),
          destinations:
            Keyword.get_lazy(opts, :destinations, fn ->
              ConnectionManager.destinations(state.remote.manager)
            end),
          transfer_opts: Keyword.get(opts, :transfer_opts, [])
        })

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @doc "Opens the provider picker to send one local credential to `server_name`."
  @spec open_send_for_server(state(), String.t(), keyword()) :: state()
  def open_send_for_server(%EditorState{} = state, server_name, opts \\ [])
      when is_binary(server_name) and is_list(opts) do
    context =
      %{
        mode: :send,
        server_name: server_name,
        transfer_opts: transfer_options(state, server_name, opts)
      }
      |> maybe_put(:candidates, Keyword.get(opts, :candidates))

    PickerUI.open(state, RemoteCredentialSource, context)
  end

  @doc "Opens the Remove remote provider credential flow for the active remote server, sole registered host, or destination picker."
  @spec open_remove(state(), keyword()) :: state()
  def open_remove(%EditorState{} = state, opts \\ []) when is_list(opts) do
    case resolve_target_server(state, opts) do
      {:ok, server_name} ->
        open_remove_for_server(state, server_name, opts)

      :lookup ->
        ConnectionManager.lookup({:credentials, :remove, opts}, state.remote.manager)
        state

      :pick ->
        PickerUI.open(state, RemoteServerSource, %{
          intent: :remove_credentials,
          nodes: Keyword.get_lazy(opts, :nodes, &ConnectionManager.connected_nodes/0),
          destinations:
            Keyword.get_lazy(opts, :destinations, fn ->
              ConnectionManager.destinations(state.remote.manager)
            end),
          transfer_opts: Keyword.get(opts, :transfer_opts, [])
        })

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @doc "Opens the provider picker to remove one stored credential copy from `server_name`."
  @spec open_remove_for_server(state(), String.t(), keyword()) :: state()
  def open_remove_for_server(%EditorState{} = state, server_name, opts \\ [])
      when is_binary(server_name) and is_list(opts) do
    PickerUI.open(state, RemoteCredentialSource, %{
      mode: :remove,
      server_name: server_name,
      transfer_opts: transfer_options(state, server_name, opts)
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

  defp transfer_options(state, name, opts) do
    rows =
      Keyword.get_lazy(opts, :destinations, fn ->
        ConnectionManager.destinations(state.remote.manager)
      end)

    Keyword.put_new(
      Keyword.get(opts, :transfer_opts, []),
      :destination,
      Enum.find(rows, &(&1.name == name))
    )
  end

  @spec resolve_target_server(state(), keyword()) ::
          {:ok, String.t()} | :lookup | :pick | {:error, String.t()}
  defp resolve_target_server(state, opts) do
    case if(Keyword.has_key?(opts, :nodes), do: nil, else: active_remote_server(state)) do
      server_name when is_binary(server_name) ->
        {:ok, server_name}

      nil ->
        registered_server_choice(opts)
    end
  end

  @doc "Returns the registered server name of one exact conversation (never falling back to an unrelated `last_conversation`), or nil if local."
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
    focused_id = Conversations.window_id(state.workspace.windows, state.workspace.windows.active)

    remote_server_for_conversation(
      state,
      focused_id || state.last_conversation,
      Conversations.session(state)
    )
  end

  @spec remote_server_for_session(pid() | nil) :: String.t() | nil
  defp remote_server_for_session(pid) when is_pid(pid) and node(pid) != node() do
    case ConnectionManager.server_name_for_node(node(pid)) do
      {:ok, server_name} -> server_name
      {:error, :not_found} -> nil
    end
  end

  defp remote_server_for_session(_local), do: nil

  @spec registered_server_choice(keyword()) ::
          {:ok, String.t()} | :lookup | :pick | {:error, String.t()}
  defp registered_server_choice(opts) do
    servers = Keyword.get(opts, :servers)

    case servers do
      nil ->
        :lookup

      [] ->
        {:error,
         "No registered remote servers configured. Run `minga remote setup <ssh-target>` first."}

      [only] ->
        {:ok, only}

      _multiple ->
        :pick
    end
  end

  @spec loaded(state(), :send | :remove, keyword(), term()) :: state()
  def loaded(state, mode, opts, {:ok, rows}) do
    nodes = Enum.map(rows, &{&1.name, &1.node, &1.status})

    opts =
      Keyword.merge(opts, servers: Enum.map(rows, & &1.name), nodes: nodes, destinations: rows)

    case mode do
      :send -> open_send(state, opts)
      :remove -> open_remove(state, opts)
    end
  end

  def loaded(state, _, _, {:error, reason}),
    do:
      NoticeWorkflow.publish(
        state,
        MingaEditor.Shell.Traditional.HostsDrawer.error_message(reason)
      )

  @spec maybe_put(map(), atom(), term()) :: map()
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
