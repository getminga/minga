defmodule Minga.Distribution.RemoteLogForwarder do
  @moduledoc """
  Forwards high-signal log messages and `Minga.API.message/1` lifecycle notices from connected remote Minga nodes into the local `*Messages*` stream.

  Subscribes to `:node_connected` and `:node_disconnected` events, asks each connected node's `MingaAgent.RemoteAPI` for a `:high_signal` subscription, and re-emits received events locally prefixed with `[<server-name>] `. Ordinary remote `:debug` and `:info` logs are filtered out on the remote side and again locally, and forwarded events carry `origin_node` so bidirectional connections never loop.

  The remote relay starts sending before the forwarder learns the subscription's ref, so while any subscription is pending, events with an unknown ref are held (up to 1,000) and replayed in order once their subscription is confirmed.
  """

  use GenServer

  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias MingaAgent.RemoteAPI.LogSubscriber

  # Keep in step with the moduledoc.
  @max_early_events 1_000

  @type subscribe_remote_fun ::
          (node(), pid(), keyword() -> {:ok, LogSubscriber.subscription()} | {:error, term()})
  @type unsubscribe_remote_fun :: (node(), LogSubscriber.subscription() -> :ok)
  @type connected_nodes_fun :: (-> [ConnectionManager.connected_node()])

  @typep subscription_entry :: %{
           node: node(),
           pid: pid(),
           ref: reference(),
           monitor: reference()
         }

  @typep state :: %{
           events_registry: Events.registry(),
           connected_nodes_fun: connected_nodes_fun(),
           subscribe_remote_fun: subscribe_remote_fun(),
           unsubscribe_remote_fun: unsubscribe_remote_fun(),
           subscriptions: %{String.t() => subscription_entry()},
           pending: %{String.t() => %{node: node(), attempt: reference()}},
           refs: %{reference() => String.t()},
           monitors: %{reference() => String.t()},
           early_events: %{reference() => [LogMessageEvent.t()]},
           early_count: non_neg_integer()
         }

  @doc "Starts the remote log forwarder."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(__MODULE__, opts, [])
      {:ok, name} -> GenServer.start_link(__MODULE__, opts, name: name)
      :error -> GenServer.start_link(__MODULE__, opts, name: __MODULE__)
    end
  end

  @impl GenServer
  @spec init(keyword()) :: {:ok, state()} | {:ok, state(), {:continue, :sync_connected}}
  def init(opts) do
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    Events.subscribe(:node_connected, events_registry)
    Events.subscribe(:node_disconnected, events_registry)

    state = %{
      events_registry: events_registry,
      connected_nodes_fun:
        Keyword.get(opts, :connected_nodes_fun, &ConnectionManager.connected_nodes/0),
      subscribe_remote_fun: Keyword.get(opts, :subscribe_remote_fun, &default_subscribe_remote/3),
      unsubscribe_remote_fun:
        Keyword.get(opts, :unsubscribe_remote_fun, &default_unsubscribe_remote/2),
      subscriptions: %{},
      pending: %{},
      refs: %{},
      monitors: %{},
      early_events: %{},
      early_count: 0
    }

    if Keyword.get(opts, :sync_on_init, true) do
      {:ok, state, {:continue, :sync_connected}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:sync_connected, state) do
    next_state =
      state.connected_nodes_fun.()
      |> Enum.reduce(state, fn
        {server_name, remote_node, :connected}, acc ->
          start_subscribe(acc, server_name, remote_node)

        _other, acc ->
          acc
      end)

    {:noreply, next_state}
  end

  @impl GenServer
  def handle_info(
        {:minga_event, :node_connected,
         %NodeConnectedEvent{server_name: server_name, node: remote_node}},
        state
      ) do
    {:noreply, start_subscribe(state, server_name, remote_node)}
  end

  def handle_info(
        {:minga_event, :node_disconnected, %NodeDisconnectedEvent{server_name: server_name}},
        state
      ) do
    {:noreply, drop_server(state, server_name, notify_remote?: true)}
  end

  def handle_info({:subscribe_result, server_name, remote_node, attempt, result}, state) do
    {:noreply, apply_subscribe_result(state, server_name, remote_node, attempt, result)}
  end

  def handle_info({:remote_log_message, ref, %LogMessageEvent{} = event}, state) do
    case Map.fetch(state.refs, ref) do
      {:ok, server_name} ->
        maybe_forward_event(state, server_name, event)
        {:noreply, state}

      :error ->
        {:noreply, hold_early_event(state, ref, event)}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _reason}, state) do
    case Map.fetch(state.monitors, mon) do
      {:ok, server_name} -> {:noreply, drop_server(state, server_name)}
      :error -> {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @spec start_subscribe(state(), String.t(), node()) :: state()
  defp start_subscribe(state, _server_name, remote_node) when remote_node == node(), do: state

  defp start_subscribe(state, server_name, remote_node) do
    state =
      case Map.fetch(state.subscriptions, server_name) do
        {:ok, %{node: ^remote_node}} -> state
        {:ok, _stale} -> drop_server(state, server_name)
        :error -> state
      end

    already_active? =
      match?(%{^server_name => %{node: ^remote_node}}, state.subscriptions) or
        match?(%{^server_name => %{node: ^remote_node}}, state.pending)

    if already_active? do
      state
    else
      forwarder = self()
      subscribe_fun = state.subscribe_remote_fun

      # A server can reconnect, even to the same node, while an older attempt runs; only the latest one counts.
      attempt = make_ref()

      Task.start(fn ->
        result = subscribe_fun.(remote_node, forwarder, filter: :high_signal)
        send(forwarder, {:subscribe_result, server_name, remote_node, attempt, result})
      end)

      pending_entry = %{node: remote_node, attempt: attempt}
      %{state | pending: Map.put(state.pending, server_name, pending_entry)}
    end
  end

  @spec apply_subscribe_result(
          state(),
          String.t(),
          node(),
          reference(),
          {:ok, LogSubscriber.subscription()} | {:error, term()}
        ) :: state()
  defp apply_subscribe_result(state, server_name, remote_node, attempt, result) do
    case Map.fetch(state.pending, server_name) do
      {:ok, %{node: ^remote_node, attempt: ^attempt}} ->
        state = %{state | pending: Map.delete(state.pending, server_name)}
        apply_current_result(state, server_name, remote_node, result)

      _abandoned ->
        discard_abandoned_result(state, remote_node, result)
    end
  end

  @spec apply_current_result(
          state(),
          String.t(),
          node(),
          {:ok, LogSubscriber.subscription()} | {:error, term()}
        ) :: state()
  defp apply_current_result(state, server_name, remote_node, result) do
    case result do
      {:ok, %{pid: sub_pid, ref: sub_ref}} when is_pid(sub_pid) and is_reference(sub_ref) ->
        mon = Process.monitor(sub_pid)
        entry = %{node: remote_node, pid: sub_pid, ref: sub_ref, monitor: mon}

        state = %{
          state
          | subscriptions: Map.put(state.subscriptions, server_name, entry),
            refs: Map.put(state.refs, sub_ref, server_name),
            monitors: Map.put(state.monitors, mon, server_name)
        }

        {early, state} = take_early_events(state, sub_ref)
        Enum.each(early, &maybe_forward_event(state, server_name, &1))
        settle_early_events(state)

      {:error, reason} ->
        Minga.Log.debug(:distribution, fn ->
          "Remote log subscription unavailable for #{server_name}: #{inspect(reason)}"
        end)

        settle_early_events(state)

      _other ->
        settle_early_events(state)
    end
  end

  # The result is from an attempt the server has dropped or replaced, so it must leave `pending` alone.
  @spec discard_abandoned_result(
          state(),
          node(),
          {:ok, LogSubscriber.subscription()} | {:error, term()}
        ) :: state()
  defp discard_abandoned_result(state, remote_node, {:ok, sub}) do
    unsubscribe_fun = state.unsubscribe_remote_fun
    Task.start(fn -> unsubscribe_fun.(remote_node, sub) end)
    {_abandoned, state} = take_early_events(state, Map.get(sub, :ref))
    settle_early_events(state)
  end

  defp discard_abandoned_result(state, _remote_node, _result), do: state

  # The relay can send events before {:subscribe_result, ...} tells us its ref, so hold them while one is pending.
  @spec hold_early_event(state(), reference(), LogMessageEvent.t()) :: state()
  defp hold_early_event(%{pending: pending} = state, _ref, _event) when map_size(pending) == 0,
    do: state

  defp hold_early_event(%{early_count: count} = state, _ref, _event)
       when count >= @max_early_events,
       do: state

  defp hold_early_event(state, ref, event) do
    if LogSubscriber.forwardable?(event, :high_signal) do
      %{
        state
        | early_events: Map.update(state.early_events, ref, [event], &[event | &1]),
          early_count: state.early_count + 1
      }
    else
      state
    end
  end

  @spec take_early_events(state(), reference() | nil) :: {[LogMessageEvent.t()], state()}
  defp take_early_events(state, ref) do
    {held, early_events} = Map.pop(state.early_events, ref, [])

    {Enum.reverse(held),
     %{state | early_events: early_events, early_count: state.early_count - length(held)}}
  end

  # Held events whose ref no pending subscription can claim belong to dropped or failed subscriptions.
  @spec settle_early_events(state()) :: state()
  defp settle_early_events(%{pending: pending} = state) when map_size(pending) == 0,
    do: %{state | early_events: %{}, early_count: 0}

  defp settle_early_events(state), do: state

  @spec maybe_forward_event(state(), String.t(), LogMessageEvent.t()) :: :ok
  defp maybe_forward_event(state, server_name, event) do
    case Map.fetch(state.subscriptions, server_name) do
      {:ok, %{node: remote_node}} ->
        if LogSubscriber.forwardable?(event, :high_signal) do
          local_event = %LogMessageEvent{
            text: "[#{server_name}] #{event.text}",
            level: event.level,
            subsystem: Map.get(event, :subsystem),
            occurred_at: Map.get(event, :occurred_at),
            origin_node: remote_node,
            lifecycle?: Map.get(event, :lifecycle?, false)
          }

          Events.broadcast(:log_message, local_event, state.events_registry)
        else
          :ok
        end

      :error ->
        :ok
    end
  end

  @spec drop_server(state(), String.t(), keyword()) :: state()
  defp drop_server(state, server_name, opts \\ []) do
    notify_remote? = Keyword.get(opts, :notify_remote?, false)
    pending = Map.delete(state.pending, server_name)

    case Map.pop(state.subscriptions, server_name) do
      {nil, _subs} ->
        settle_early_events(%{state | pending: pending})

      {%{node: remote_node, pid: sub_pid, ref: ref, monitor: mon}, subs} ->
        Process.demonitor(mon, [:flush])

        maybe_notify_unsubscribe(
          notify_remote?,
          state.unsubscribe_remote_fun,
          remote_node,
          sub_pid,
          ref
        )

        settle_early_events(%{
          state
          | pending: pending,
            subscriptions: subs,
            refs: Map.delete(state.refs, ref),
            monitors: Map.delete(state.monitors, mon)
        })
    end
  end

  @spec maybe_notify_unsubscribe(
          boolean(),
          unsubscribe_remote_fun(),
          node(),
          pid(),
          reference()
        ) :: :ok
  defp maybe_notify_unsubscribe(false, _unsubscribe_fun, _remote_node, _sub_pid, _ref), do: :ok

  defp maybe_notify_unsubscribe(true, unsubscribe_fun, remote_node, sub_pid, ref) do
    Task.start(fn -> unsubscribe_fun.(remote_node, %{pid: sub_pid, ref: ref}) end)
    :ok
  end

  @spec default_subscribe_remote(node(), pid(), keyword()) ::
          {:ok, LogSubscriber.subscription()} | {:error, term()}
  defp default_subscribe_remote(remote_node, subscriber_pid, opts) do
    :erpc.call(
      remote_node,
      MingaAgent.RemoteAPI,
      :subscribe_messages,
      [subscriber_pid, opts],
      5_000
    )
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec default_unsubscribe_remote(node(), LogSubscriber.subscription()) :: :ok
  defp default_unsubscribe_remote(remote_node, sub) do
    if remote_node in Node.list(:connected) do
      :erpc.call(remote_node, MingaAgent.RemoteAPI, :unsubscribe_messages, [sub], 5_000)
    else
      :ok
    end
  rescue
    _error -> :ok
  catch
    :exit, _reason -> :ok
  end
end
