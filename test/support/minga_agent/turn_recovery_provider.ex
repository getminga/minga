defmodule MingaAgent.Test.TurnRecoveryProvider do
  @moduledoc false
  @behaviour MingaAgent.Provider

  use GenServer

  alias Minga.Test.Call
  alias MingaAgent.Event

  @impl MingaAgent.Provider
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl MingaAgent.Provider
  def send_prompt(pid, request), do: request(pid, :send_prompt, request)

  @impl MingaAgent.Provider
  def continue(pid, request), do: request(pid, :continue, request)

  @impl MingaAgent.Provider
  def abort(pid, request_id), do: request(pid, :abort, request_id)

  @impl MingaAgent.Provider
  def new_session(_pid), do: :ok

  @impl MingaAgent.Provider
  def get_state(pid), do: Call.call(pid, :get_state)

  defp request(pid, operation, input) do
    case Call.call(pid, {operation, input}) do
      :lose_ack -> exit(:timeout)
      reply -> reply
    end
  end

  @impl GenServer
  def init(opts) do
    {:ok, %{subscriber: Keyword.fetch!(opts, :subscriber), observer: nil, script: %{}}}
  end

  @impl GenServer
  def handle_call({:observe, observer, script}, _from, state) do
    {:reply, :ok, %{state | observer: observer, script: script}}
  end

  def handle_call(:get_state, from, state) do
    {action, remaining} = Map.pop(state.script, :get_state)
    next = %{state | script: remaining}

    reply = {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    case action do
      :stall ->
        {:noreply, next}

      {:delay, ms} ->
        Process.send_after(self(), {:preflight_reply, from, reply}, ms)
        {:noreply, next}

      nil ->
        {:reply, reply, next}
    end
  end

  def handle_call({operation, input}, _from, state) do
    send(state.observer, {:provider_call, operation, input})
    {action, remaining} = Map.pop(state.script, operation)
    next = %{state | script: remaining}

    case action do
      :disconnect ->
        {:stop, {:shutdown, :transport_lost}, next}

      :lose_ack ->
        {:reply, :lose_ack, next}

      :stall ->
        {:noreply, next}

      :silent ->
        {:reply, :ok, next}

      {:error, _reason} = error ->
        {:reply, error, next}

      events when is_list(events) ->
        emit(next, input.request_id, [%Event.AgentStart{} | events])
        {:reply, :ok, next}

      nil when operation == :abort ->
        {:reply, :ok, next}

      nil ->
        emit(next, input.request_id, [%Event.AgentStart{}])
        {:reply, :ok, next}
    end
  end

  @impl GenServer
  def handle_info({:preflight_reply, from, reply}, state) do
    GenServer.reply(from, reply)
    {:noreply, state}
  end

  def handle_info({:emit, request_id, event}, state) do
    emit(state, request_id, [event])
    {:noreply, state}
  end

  defp emit(state, request_id, events) do
    Enum.each(events, &send(state.subscriber, {:agent_provider_event, request_id, &1}))
  end
end
