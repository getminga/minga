defmodule MingaEditor.Remote.MessagesTailer do
  @moduledoc """
  Populates a local read-only `[<server-name>] *Messages*` buffer from a remote host's `Minga.Log.MessagesBuffer` and tails live remote log entries while the buffer remains open.

  Monitors the local buffer process and listens for node disconnect/reconnect events so remote subscriptions are cleaned up on buffer close or disconnect and resumed on reconnect.
  """

  use GenServer

  alias Minga.Buffer
  alias Minga.Distribution.{ConnectionManager, Work}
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
           pending_count: non_neg_integer(),
           manager: GenServer.server(),
           owner_monitor: reference() | nil,
           destination: Work.target() | nil,
           request: reference() | nil,
           pending_events: [{reference(), LogMessageEvent.t()}]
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

    target =
      Keyword.get(opts, :destination) || if(Keyword.has_key?(opts, :subscribe_fun), do: node())

    Events.subscribe(:node_disconnected, events_registry)
    Events.subscribe(:node_connected, events_registry)

    state = %{
      buffer: buffer,
      buffer_monitor: buffer_monitor,
      server_name: server_name,
      remote_node: remote_node,
      manager: Keyword.get(opts, :manager, ConnectionManager),
      destination: target,
      owner_monitor: if(is_map(target), do: Process.monitor(target.owner)),
      request: nil,
      events_registry: events_registry,
      snapshot_fun: Keyword.get(opts, :snapshot_fun, &default_snapshot/1),
      subscribe_fun: Keyword.get(opts, :subscribe_fun, &default_subscribe/3),
      unsubscribe_fun: Keyword.get(opts, :unsubscribe_fun, &default_unsubscribe/2),
      subscription: nil,
      sub_monitor: nil,
      loaded?: false,
      pending_count: 0,
      pending_events: []
    }

    {:ok, state, {:continue, :load}}
  end

  @impl GenServer
  def handle_continue(:load, state) do
    {:noreply, start_load(state, :initial)}
  end

  @impl GenServer
  def handle_info({:remote_result, ref, {:messages, kind, peer, target}, {sub, snapshot}}, state) do
    if ref == state.request and target == state.destination and Work.current?(target) do
      state = %{state | request: nil}

      next =
        case kind do
          :initial -> apply_initial_load(state, sub, snapshot)
          :resume -> apply_resubscribe(state, peer, sub)
        end

      {:noreply, next}
    else
      if match?({:ok, _}, sub), do: unsubscribe(target, peer, elem(sub, 1), state.unsubscribe_fun)
      {:noreply, if(ref == state.request, do: unavailable(state), else: state)}
    end
  end

  def handle_info(
        {{:remote_failed, {:messages, _, _, _}}, ref, :process, _, _},
        %{request: ref} = state
      ),
      do: {:noreply, unavailable(state)}

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{request: request} = state
      )
      when is_reference(request) do
    if state.pending_count < 1_024 do
      {:noreply,
       %{
         state
         | pending_events: [{ref, event} | state.pending_events],
           pending_count: state.pending_count + 1
       }}
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{loaded?: true, subscription: %{ref: ref}} = state
      ) do
    if Work.current?(state.destination) do
      append_event(state.buffer, event)
      {:noreply, state}
    else
      {:noreply, clear_subscription(state, notify_remote?: false)}
    end
  end

  def handle_info({:remote_log_message, _ref, _event}, state), do: {:noreply, state}

  def handle_info(
        {:minga_event, :node_disconnected,
         %NodeDisconnectedEvent{server_name: server_name, node: peer} = event},
        %{server_name: server_name, remote_node: peer} = state
      ) do
    if event.destination == state.destination or
         (event.destination == nil and state.destination == node()) do
      state = clear_subscription(state, notify_remote?: false)
      append_notice(state.buffer, "[#{server_name}] Disconnected; live tail paused.")
      {:noreply, %{state | request: nil, pending_events: []}}
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:minga_event, :node_connected,
         %NodeConnectedEvent{server_name: name, node: peer} = event},
        %{server_name: name} = state
      ) do
    target = event.destination || if(state.destination == node(), do: node())

    if same_destination?(state.destination, target, peer) and Work.current?(target) and
         not (state.destination == target and (state.request != nil or state.subscription != nil)) do
      next = clear_subscription(state, notify_remote?: true)
      next = %{next | remote_node: peer, destination: target, request: nil, pending_events: []}
      {:noreply, start_load(next, if(state.loaded?, do: :resume, else: :initial))}
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, pid, _reason},
        %{buffer_monitor: ref, buffer: pid} = state
      ) do
    state = clear_subscription(state, notify_remote?: true)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{owner_monitor: ref} = state)
      when is_reference(ref) do
    next = clear_subscription(state, notify_remote?: false)
    {:noreply, unavailable(%{next | owner_monitor: nil})}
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

  defp same_destination?(
         %{owner: owner, revision: version, node: peer, name: name},
         %{owner: owner, revision: version, node: peer, name: name, status: :connected},
         peer
       ),
       do: true

  defp same_destination?(origin, target, _) when origin == node() and target == node(), do: true
  defp same_destination?(_, _, _), do: false

  defp start_load(%{pending_count: n} = state, kind) when n > 0,
    do: start_load(%{state | pending_count: 0}, kind)

  defp start_load(%{destination: nil} = state, _), do: unavailable(state)

  defp start_load(
         %{
           destination: target,
           remote_node: peer,
           subscribe_fun: subscribe,
           snapshot_fun: snapshot
         } = state,
         kind
       ) do
    tailer = self()

    case Work.start(target, {:messages, kind, peer, target}, fn ->
           sub = subscribe.(peer, tailer, filter: :all)

           {sub,
            if(kind == :initial and Work.authorized?(target),
              do: snapshot.(peer),
              else: {:error, :disconnected}
            )}
         end) do
      {:ok, ref} -> %{state | request: ref}
      {:error, _} -> unavailable(state)
    end
  end

  defp unavailable(state) do
    append_notice(state.buffer, "[#{state.server_name}] Remote messages unavailable.")
    %{state | request: nil, pending_events: []}
  end

  defp pending(%{subscription: %{ref: ref}} = state),
    do: for({^ref, event} <- Enum.reverse(state.pending_events), do: event)

  defp pending(_), do: []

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
        flush_pending_events(state.buffer, content, pending(state))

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
      flush_pending_events(state.buffer, "", pending(state))
    else
      append_notice(state.buffer, "[#{state.server_name}] Live messages unavailable.")
    end

    %{state | pending_events: []}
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
      unsubscribe(state.destination, state.remote_node, sub, state.unsubscribe_fun)
    end

    %{state | subscription: nil, sub_monitor: nil}
  end

  defp unsubscribe(target, peer, sub, fun) do
    Work.child(target, fn -> fun.(peer, sub) end, cleanup: true)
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
