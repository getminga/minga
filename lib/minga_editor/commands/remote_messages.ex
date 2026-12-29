defmodule MingaEditor.Commands.RemoteMessages do
  @moduledoc """
  Commands for inspecting a connected remote Minga daemon's `*Messages*` buffer.

  Opens a local read-only `[<server-name>] *Messages*` buffer populated from the remote host's `Minga.Log.MessagesBuffer` and tails live log entries while the buffer remains open.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.PickerUI
  alias MingaEditor.Remote.MessagesTailer
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Remote

  @type state :: EditorState.t()

  @doc "Opens `[<server-name>] *Messages*` for the active remote session, sole connected host, or picker choice."
  @spec open(state()) :: state()
  def open(%EditorState{} = state) do
    case resolve_target_server(state) do
      {:ok, server_name} ->
        open(state, server_name)

      :pick ->
        PickerUI.open(state, MingaEditor.UI.Picker.RemoteServerSource, %{intent: :messages})

      {:error, message} ->
        NoticeWorkflow.publish(state, message)
    end
  end

  @doc "Opens `[<server-name>] *Messages*` for a named remote server."
  @spec open(state(), String.t(), keyword()) :: state()
  def open(%EditorState{} = state, server_name, opts \\ []) when is_binary(server_name) do
    resolve =
      Keyword.get(
        opts,
        :node_for_server_fun,
        &ConnectionManager.resolve(&1, state.remote.manager)
      )

    case resolve.(server_name) do
      {:ok, %{node: peer} = row} ->
        open_on_node(state, server_name, peer, Keyword.put(opts, :destination, row))

      {:ok, remote_node} ->
        open_on_node(state, server_name, remote_node, opts)

      {:error, :disconnected} ->
        NoticeWorkflow.publish(state, "Remote server #{server_name} is disconnected")

      {:error, :upgrade_required} ->
        NoticeWorkflow.publish(
          state,
          "Remote server #{server_name} requires an upgrade (run: minga remote upgrade #{server_name})"
        )

      {:error, :not_found} ->
        NoticeWorkflow.publish(state, "Unknown remote server #{server_name}")
    end
  end

  @doc "Opens or focuses `[<server-name>] *Messages*` backed by `remote_node`."
  @spec open_on_node(state(), String.t(), node(), keyword()) :: state()
  def open_on_node(%EditorState{} = state, server_name, remote_node, opts \\ [])
      when is_binary(server_name) and is_atom(remote_node) do
    row =
      Keyword.get_lazy(opts, :destination, fn ->
        ConnectionManager.connected(server_name, state.remote.manager)
      end)

    cond do
      is_map(row) and
          (row.node != remote_node or row.name != server_name or row.status != :connected or
             not ConnectionManager.offered?(row)) ->
        NoticeWorkflow.publish_failure(state, "Remote destination changed. Refresh Remote Hosts.")

      is_nil(row) and not Keyword.has_key?(opts, :subscribe_fun) ->
        NoticeWorkflow.publish_failure(state, "Remote server #{server_name} is disconnected")

      true ->
        open_destination(state, server_name, remote_node, Keyword.put(opts, :destination, row))
    end
  end

  defp open_destination(state, server_name, remote_node, opts) do
    buffer_name = buffer_name(server_name)

    case existing_buffer(state, server_name, opts[:destination]) do
      pid when is_pid(pid) ->
        BufferManagement.show_special_buffer(state, buffer_name, pid)

      nil ->
        start_and_show_buffer(state, server_name, buffer_name, remote_node, opts)
    end
  end

  @doc "Returns the local buffer name for a remote host's `*Messages*` view."
  @spec buffer_name(String.t()) :: String.t()
  def buffer_name(server_name) when is_binary(server_name), do: "[#{server_name}] *Messages*"

  command(:remote_messages, "Inspect remote host *Messages* buffer",
    requires_buffer: false,
    execute: &open/1
  )

  @spec existing_buffer(state(), String.t(), ConnectionManager.destination() | nil) :: pid() | nil
  defp existing_buffer(state, server_name, row) do
    case Remote.messages_buffer(state.remote, server_name, row) do
      pid when is_pid(pid) ->
        if BufferRegistry.buffer_tracked?(state, pid), do: pid, else: nil

      nil ->
        nil
    end
  end

  @spec start_and_show_buffer(state(), String.t(), String.t(), node(), keyword()) :: state()
  defp start_and_show_buffer(state, server_name, buf_name, remote_node, opts) do
    events_registry =
      Keyword.get(opts, :events_registry, state.extension_surfaces.events_registry)

    buffer_opts = [
      content: "Loading messages from #{server_name}...\n",
      buffer_name: buf_name,
      read_only: true,
      unlisted: false,
      persistent: false,
      options_server: state.interaction.options_server,
      events_registry: events_registry
    ]

    case DynamicSupervisor.start_child(Minga.Buffer.Supervisor, {Buffer, buffer_opts}) do
      {:ok, buffer_pid} ->
        tailer_opts =
          [
            buffer: buffer_pid,
            server_name: server_name,
            remote_node: remote_node,
            manager: state.remote.manager,
            destination: opts[:destination],
            events_registry: events_registry
          ] ++ Keyword.take(opts, [:snapshot_fun, :subscribe_fun, :unsubscribe_fun])

        {:ok, _tailer} = MessagesTailer.start(tailer_opts)

        state = %{
          state
          | remote:
              Remote.put_messages_buffer(
                state.remote,
                server_name,
                buffer_pid,
                opts[:destination]
              )
        }

        BufferManagement.show_special_buffer(state, buf_name, buffer_pid)

      {:error, reason} ->
        NoticeWorkflow.publish(
          state,
          "Failed to open #{buf_name}: #{inspect(reason)}"
        )
    end
  end

  @spec resolve_target_server(state()) :: {:ok, String.t()} | :pick | {:error, String.t()}
  defp resolve_target_server(state) do
    case Conversations.session(state) do
      pid when is_pid(pid) and node(pid) != node() ->
        case ConnectionManager.connected(node(pid), state.remote.manager) do
          %{name: server_name} -> {:ok, server_name}
          nil -> {:error, "Remote session is disconnected"}
        end

      _other ->
        rows = ConnectionManager.destinations(state.remote.manager)

        case Enum.filter(rows, &(&1.status == :connected)) do
          [] -> {:error, "No connected remote servers"}
          [%{name: server_name}] -> {:ok, server_name}
          _many -> :pick
        end
    end
  end
end
