defmodule MingaAgent.RemoteAPI.LogSubscriber do
  @moduledoc """
  Per-subscriber relay process on a daemon node that forwards filtered `:log_message` events to a remote subscriber PID.

  Monitors the subscriber PID across Erlang distribution so disconnecting or dying subscribers clean up their event bus subscription automatically.
  """

  use GenServer

  alias Minga.Events
  alias Minga.Events.LogMessageEvent

  @type filter :: :high_signal | :all

  @type subscription :: %{pid: pid(), ref: reference()}

  @typep state :: %{
           subscriber: pid(),
           monitor: reference(),
           ref: reference(),
           filter: filter()
         }

  @doc "Starts an unlinked log relay for `subscriber` so caller `:erpc` exit does not terminate it."
  @spec start(pid(), filter(), keyword()) :: {:ok, subscription()} | {:error, term()}
  def start(subscriber, filter, opts \\ [])
      when is_pid(subscriber) and filter in [:high_signal, :all] and is_list(opts) do
    events_registry = Keyword.get(opts, :events_registry, Events.default_registry())
    sub_ref = make_ref()

    case GenServer.start(__MODULE__, {subscriber, filter, events_registry, sub_ref}) do
      {:ok, pid} -> {:ok, %{pid: pid, ref: sub_ref}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Stops a running log subscriber relay."
  @spec stop(subscription() | pid()) :: :ok
  def stop(%{pid: pid}) when is_pid(pid), do: stop(pid)

  def stop(pid) when is_pid(pid) do
    GenServer.cast(pid, :unsubscribe)
  end

  @doc "Returns true when `event` passes `filter` and did not originate from another remote host."
  @spec forwardable?(LogMessageEvent.t(), filter()) :: boolean()
  def forwardable?(%LogMessageEvent{} = event, filter) when filter in [:high_signal, :all] do
    if Map.get(event, :origin_node) != nil do
      false
    else
      matches_filter?(event, filter)
    end
  end

  @spec matches_filter?(LogMessageEvent.t(), filter()) :: boolean()
  defp matches_filter?(_event, :all), do: true

  defp matches_filter?(%LogMessageEvent{level: level}, :high_signal)
       when level in [:warning, :error],
       do: true

  defp matches_filter?(%LogMessageEvent{} = event, :high_signal), do: lifecycle_notice?(event)

  @spec lifecycle_notice?(LogMessageEvent.t()) :: boolean()
  defp lifecycle_notice?(event) do
    case Map.fetch(event, :lifecycle?) do
      {:ok, true} ->
        true

      {:ok, false} ->
        false

      :error ->
        event.level == :info and is_nil(event.subsystem) and
          not String.starts_with?(event.text, [
            "[info] ",
            "[debug] ",
            "[GUI/info] ",
            "[GUI/debug] "
          ])
    end
  end

  @impl GenServer
  @spec init({pid(), filter(), Events.registry(), reference()}) :: {:ok, state()}
  def init({subscriber, filter, events_registry, sub_ref}) do
    monitor = Process.monitor(subscriber)
    Events.subscribe(:log_message, events_registry)
    {:ok, %{subscriber: subscriber, monitor: monitor, ref: sub_ref, filter: filter}}
  end

  @impl GenServer
  def handle_cast(:unsubscribe, state) do
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info(
        {:minga_event, :log_message, %LogMessageEvent{} = event},
        %{subscriber: subscriber, ref: sub_ref, filter: filter} = state
      ) do
    if forwardable?(event, filter) do
      send(subscriber, {:remote_log_message, sub_ref, event})
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, pid, _reason}, %{monitor: ref, subscriber: pid} = state) do
    {:stop, :normal, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
