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
           receiver: pid() | nil,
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
      receiver: nil,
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
  def handle_info({:remote_result, ref, {:messages, kind, peer, target}, reply}, state) do
    result = Work.accept(ref, reply)

    case {ref == state.request and target == state.destination, result} do
      {true, {:error, _}} ->
        {:noreply, unavailable(state)}

      {true, {sub, snapshot}} ->
        state = %{state | request: nil, pending_count: 0}

        case kind do
          :initial -> {:noreply, apply_initial_load(state, sub, snapshot)}
          :resume -> {:noreply, apply_resubscribe(state, peer, sub)}
        end

      {false, {{:ok, sub}, _}} ->
        unsubscribe(target, peer, sub, state.unsubscribe_fun)
        {:noreply, state}

      {false, _} ->
        {:noreply, state}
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
    {:noreply, enqueue(state, ref, event)}
  end

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{loaded?: true, subscription: %{ref: ref}, destination: target} = state
      )
      when target == node() do
    append_event(state.buffer, event)
    {:noreply, state}
  end

  def handle_info(
        {:remote_log_message, ref, %LogMessageEvent{} = event},
        %{loaded?: true, subscription: %{ref: ref}} = state
      ) do
    if state.pending_count == 0, do: Process.send_after(self(), {:flush, ref}, 100)
    {:noreply, enqueue(state, ref, event)}
  end

  def handle_info({:flush, ref}, %{subscription: %{ref: ref}} = state) do
    {:noreply, flush_pending_events(state, "")}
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
    {:noreply, clear_subscription(state, notify_remote?: false)}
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

  # The server monitors this request-scoped recipient, not the long-lived
  # tailer. A late subscription created after timeout then sees a dead pid.
  defp receiver(tailer, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^tailer, _} ->
        :ok

      {:remote_log_message, _, _} = event ->
        send(tailer, event)
        receiver(tailer, monitor)
    end
  end

  defp stop_receiver(nil), do: :ok
  defp stop_receiver(pid), do: Process.exit(pid, :kill)

  defp enqueue(%{pending_count: n} = state, ref, event) when n < 1_024,
    do: %{state | pending_events: [{ref, event} | state.pending_events], pending_count: n + 1}

  defp enqueue(state, _, _), do: state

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
    receiver = if target != node(), do: spawn(fn -> receiver(tailer, Process.monitor(tailer)) end)
    state = %{state | receiver: receiver}

    load = fn ->
      sub = subscribe.(peer, receiver || tailer, filter: :all)
      if match?({:error, _}, sub), do: stop_receiver(receiver)

      content =
        if kind == :initial and Work.authorized?(target),
          do: snapshot.(peer),
          else: {:error, :disconnected}

      {sub, content}
    end

    case Work.start(target, {:messages, kind, peer, target}, load) do
      {:ok, ref} -> %{state | request: ref}
      {:error, _} -> unavailable(state)
    end
  end

  defp unavailable(state) do
    state = clear_subscription(state, notify_remote?: false)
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
    state = install_subscription(%{state | loaded?: true}, sub_result)

    case snapshot_result do
      {:ok, %{content: content}} when is_binary(content) ->
        case Buffer.publish_remote_messages(state.buffer, state.destination, :replace, content) do
          :ok -> flush_pending_events(state, content)
          {:error, _} -> unavailable(state)
        end

      {:error, reason} ->
        replace_buffer_content(
          state.buffer,
          "Failed to load remote messages from #{state.server_name}: #{inspect(reason)}\n"
        )

        %{state | pending_events: []}
    end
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
      flush_pending_events(state, "")
    else
      append_notice(state.buffer, "[#{state.server_name}] Live messages unavailable.")
      %{state | pending_events: []}
    end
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
  defp clear_subscription(%{subscription: sub, sub_monitor: mon} = state, opts) do
    stop_receiver(state.receiver)
    if mon, do: Process.demonitor(mon, [:flush])

    if sub && Keyword.get(opts, :notify_remote?, false) do
      unsubscribe(state.destination, state.remote_node, sub, state.unsubscribe_fun)
    end

    %{
      state
      | subscription: nil,
        receiver: nil,
        sub_monitor: nil,
        pending_events: [],
        pending_count: 0
    }
  end

  defp unsubscribe(target, peer, sub, fun) do
    Work.child(target, fn -> fun.(peer, sub) end, cleanup: true)
  end

  @spec flush_pending_events(state(), String.t()) :: state()
  defp flush_pending_events(%{pending_events: []} = state, _), do: state

  defp flush_pending_events(state, snapshot_content) do
    tail_lines =
      snapshot_content
      |> String.split("\n", trim: true)
      |> Enum.take(-32)
      |> MapSet.new()

    lines =
      for event <- pending(state),
          line = format_entry(event),
          not MapSet.member?(tail_lines, line),
          do: [line, "\n"]

    state = %{state | pending_count: 0, pending_events: []}

    if lines == [] or
         Buffer.publish_remote_messages(
           state.buffer,
           state.destination,
           :append,
           IO.iodata_to_binary(lines)
         ) == :ok,
       do: state,
       else: unavailable(state)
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
