defmodule MingaEditor.Remote.MessagesTailer do
  @moduledoc """
  Populates a local read-only `[<server-name>] *Messages*` buffer from a remote host's `Minga.Log.MessagesBuffer` and tails live remote log entries while the buffer remains open.

  Monitors the local buffer process and listens for node disconnect/reconnect events so remote subscriptions are cleaned up on buffer close or disconnect and resumed on reconnect.
  """

  use GenServer

  alias Minga.Buffer
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Log.LocalTime
  alias Minga.Log.MessagesBuffer
  alias MingaAgent.RemoteAPI.LogSubscriber

  @type snapshot_fun ::
          (node() -> {:ok, MingaAgent.RemoteAPI.messages_snapshot()} | {:error, term()})
  @type subscribe_fun ::
          (node(), pid(), keyword() -> {:ok, LogSubscriber.subscription()} | {:error, term()})
  @type unsubscribe_fun :: (node(), LogSubscriber.subscription() -> :ok)

  @typep state :: %{
           buffer: pid(),
           buffer_monitor: reference(),
           server_name: String.t(),
           remote_node: node(),
           events_registry: Events.registry(),
           snapshot_fun: snapshot_fun(),
           subscribe_fun: subscribe_fun(),
           unsubscribe_fun: unsubscribe_fun(),
           subscription: LogSubscriber.subscription() | nil,
           sub_monitor: reference() | nil,
           loaded?: boolean(),
           pending_events: [LogMessageEvent.t()]
         }

  @doc "Starts an unlinked tailer bound to the lifetime of `:buffer`."
  @spec start(keyword()) :: GenServer.on_start()
  def start(opts) when is_list(opts) do
    GenServer.start(__MODULE__, opts)
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state(), {:continue, :load}}
  def init(opts) do
    buffer = Keyword.fetch!(opts, :buffer)
    server_name = Keyword.fetch!(opts, :server_name)
    remote_node = Keyword.fetch!(opts, :remote_node)
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())

    buffer_monitor = Process.monitor(buffer)
    Events.subscribe(:node_disconnected, events_registry)
    Events.subscribe(:node_connected, events_registry)

    state = %{
      buffer: buffer,
      buffer_monitor: buffer_monitor,
      server_name: server_name,
      remote_node: remote_node,
      events_registry: events_registry,
      snapshot_fun: Keyword.get(opts, :snapshot_fun, &default_snapshot/1),
      subscribe_fun: Keyword.get(opts, :subscribe_fun, &default_subscribe/3),
      unsubscribe_fun: Keyword.get(opts, :unsubscribe_fun, &default_unsubscribe/2),
      subscription: nil,
      sub_monitor: nil,
      loaded?: false,
      pending_events: []
    }

    {:ok, state, {:continue, :load}}
  end

  @impl GenServer
  def handle_continue(:load, state) do
    start_initial_load(state)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:initial_load, sub_result, snapshot_result}, state) do
    {:noreply, apply_initial_load(state, sub_result, snapshot_result)}
  end

  def handle_info({:resubscribe_result, new_node, sub_result}, state) do
    {:noreply, apply_resubscribe(state, new_node, sub_result)}
  end

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{loaded?: false, subscription: %{ref: ref}} = state
      ) do
    {:noreply, %{state | pending_events: [event | state.pending_events]}}
  end

  def handle_info(
        {:remote_log_message, _ref, %LogMessageEvent{} = event},
        %{loaded?: false} = state
      ) do
    {:noreply, %{state | pending_events: [event | state.pending_events]}}
  end

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{loaded?: true, subscription: %{ref: ref}} = state
      ) do
    append_event(state.buffer, event)
    {:noreply, state}
  end

  def handle_info({:remote_log_message, _ref, _event}, state), do: {:noreply, state}

  def handle_info(
        {:minga_event, :node_disconnected, %NodeDisconnectedEvent{server_name: server_name}},
        %{server_name: server_name} = state
      ) do
    state = clear_subscription(state, notify_remote?: false)
    append_notice(state.buffer, "[#{server_name}] Disconnected; live tail paused.")
    {:noreply, state}
  end

  def handle_info(
        {:minga_event, :node_connected,
         %NodeConnectedEvent{server_name: server_name, node: new_node}},
        %{server_name: server_name} = state
      ) do
    state = clear_subscription(state, notify_remote?: true)
    tailer = self()
    subscribe_fun = state.subscribe_fun

    Task.start(fn ->
      result = subscribe_fun.(new_node, tailer, filter: :all)
      send(tailer, {:resubscribe_result, new_node, result})
    end)

    {:noreply, %{state | remote_node: new_node}}
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _reason},
        %{buffer_monitor: ref, buffer: pid} = state
      ) do
    state = clear_subscription(state, notify_remote?: true)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{sub_monitor: ref} = state) do
    {:noreply, %{state | subscription: nil, sub_monitor: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl GenServer
  @spec terminate(term(), state()) :: :ok
  def terminate(_reason, state) do
    clear_subscription(state, notify_remote?: true)
    :ok
  end

  @spec start_initial_load(state()) :: :ok
  defp start_initial_load(state) do
    tailer = self()
    remote_node = state.remote_node
    subscribe_fun = state.subscribe_fun
    snapshot_fun = state.snapshot_fun

    Task.start(fn ->
      sub_result = subscribe_fun.(remote_node, tailer, filter: :all)
      snapshot_result = snapshot_fun.(remote_node)
      send(tailer, {:initial_load, sub_result, snapshot_result})
    end)

    :ok
  end

  @spec apply_initial_load(
          state(),
          {:ok, LogSubscriber.subscription()} | {:error, term()},
          {:ok, MingaAgent.RemoteAPI.messages_snapshot()} | {:error, term()}
        ) :: state()
  defp apply_initial_load(state, sub_result, snapshot_result) do
    state = install_subscription(state, sub_result)

    case snapshot_result do
      {:ok, %{content: content}} when is_binary(content) ->
        replace_buffer_content(state.buffer, content)
        flush_pending_events(state.buffer, content, Enum.reverse(state.pending_events))

      {:error, reason} ->
        replace_buffer_content(
          state.buffer,
          "Failed to load remote messages from #{state.server_name}: #{inspect(reason)}\n"
        )
    end

    %{state | loaded?: true, pending_events: []}
  end

  @spec apply_resubscribe(
          state(),
          node(),
          {:ok, LogSubscriber.subscription()} | {:error, term()}
        ) :: state()
  defp apply_resubscribe(state, new_node, sub_result) do
    state = %{state | remote_node: new_node} |> install_subscription(sub_result)

    if state.subscription != nil do
      append_notice(state.buffer, "[#{state.server_name}] Reconnected; resuming live tail.")
    end

    state
  end

  @spec install_subscription(state(), {:ok, LogSubscriber.subscription()} | {:error, term()}) ::
          state()
  defp install_subscription(state, {:ok, %{pid: sub_pid, ref: sub_ref} = sub})
       when is_pid(sub_pid) and is_reference(sub_ref) do
    mon = Process.monitor(sub_pid)
    %{state | subscription: sub, sub_monitor: mon}
  end

  defp install_subscription(state, _error), do: state

  @spec clear_subscription(state(), keyword()) :: state()
  defp clear_subscription(%{subscription: nil} = state, _opts), do: state

  defp clear_subscription(%{subscription: sub, sub_monitor: mon} = state, opts) do
    if mon, do: Process.demonitor(mon, [:flush])

    if Keyword.get(opts, :notify_remote?, false) do
      remote_node = state.remote_node
      unsubscribe_fun = state.unsubscribe_fun
      Task.start(fn -> unsubscribe_fun.(remote_node, sub) end)
    end

    %{state | subscription: nil, sub_monitor: nil}
  end

  @spec flush_pending_events(pid(), String.t(), [LogMessageEvent.t()]) :: :ok
  defp flush_pending_events(_buffer, _snapshot_content, []), do: :ok

  defp flush_pending_events(buffer, snapshot_content, events) do
    tail_lines =
      snapshot_content
      |> String.split("\n", trim: true)
      |> Enum.take(-32)
      |> MapSet.new()

    Enum.each(events, fn event ->
      formatted = format_entry(event)

      unless MapSet.member?(tail_lines, formatted) do
        append_line(buffer, formatted)
      end
    end)
  end

  @spec replace_buffer_content(pid(), String.t()) :: :ok
  defp replace_buffer_content(buffer, content) do
    Buffer.replace_generated_content(buffer, content)
    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec append_event(pid(), LogMessageEvent.t()) :: :ok
  defp append_event(buffer, event) do
    event |> format_entry() |> then(&append_line(buffer, &1))
  end

  @spec append_notice(pid(), String.t()) :: :ok
  defp append_notice(buffer, text) do
    append_event(buffer, %LogMessageEvent{text: text, level: :info})
  end

  @spec append_line(pid(), String.t()) :: :ok
  defp append_line(buffer, line) do
    Buffer.bounded_append(
      buffer,
      line <> "\n",
      MessagesBuffer.max_lines(),
      MessagesBuffer.max_bytes()
    )

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec format_entry(LogMessageEvent.t()) :: String.t()
  defp format_entry(%LogMessageEvent{} = event) do
    timestamp = Map.get(event, :occurred_at) || DateTime.utc_now()
    time = LocalTime.format_hms(timestamp)
    truncate_entry("[#{time}] #{event.text}")
  end

  @spec truncate_entry(String.t()) :: String.t()
  defp truncate_entry(text) do
    max_bytes = MessagesBuffer.max_entry_bytes()

    if byte_size(text) <= max_bytes do
      text
    else
      String.byte_slice(text, 0, max_bytes) <> "...[truncated]"
    end
  end

  @spec default_snapshot(node()) ::
          {:ok, MingaAgent.RemoteAPI.messages_snapshot()} | {:error, term()}
  defp default_snapshot(remote_node) do
    :erpc.call(remote_node, MingaAgent.RemoteAPI, :messages_snapshot, [[]], 5_000)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec default_subscribe(node(), pid(), keyword()) ::
          {:ok, LogSubscriber.subscription()} | {:error, term()}
  defp default_subscribe(remote_node, tailer, opts) do
    :erpc.call(remote_node, MingaAgent.RemoteAPI, :subscribe_messages, [tailer, opts], 5_000)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec default_unsubscribe(node(), LogSubscriber.subscription()) :: :ok
  defp default_unsubscribe(remote_node, sub) do
    :erpc.call(remote_node, MingaAgent.RemoteAPI, :unsubscribe_messages, [sub], 5_000)
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end
end
