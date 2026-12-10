defmodule MingaAgent.Test.LevelProvider do
  @moduledoc """
  An extension provider stub for models with thinking levels (#5453).

  It records the `set_model/2` and `set_thinking_level/2` calls it receives and the `:model` and `:thinking_level` it was started with. A prompt stays open until the test sends `{:finish, request_id}` to the provider (the open request's id is `request_id` in its state), so a test can act while a turn runs.
  """

  @behaviour MingaAgent.Provider

  use GenServer

  alias Minga.Test.Call
  alias MingaAgent.Event

  @impl MingaAgent.Provider
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl MingaAgent.Provider
  def send_prompt(pid, request), do: Call.call(pid, {:send_prompt, request})

  @impl MingaAgent.Provider
  def abort(_pid, _request_id), do: :ok

  @impl MingaAgent.Provider
  def new_session(_pid), do: :ok

  @impl MingaAgent.Provider
  def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

  @impl MingaAgent.Provider
  def set_model(pid, model), do: Call.call(pid, {:record, {:set_model, model}})

  @impl MingaAgent.Provider
  def set_thinking_level(pid, level), do: Call.call(pid, {:record, {:set_thinking_level, level}})

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       subscriber: Keyword.fetch!(opts, :subscriber),
       model: Keyword.get(opts, :model),
       level: Keyword.get(opts, :thinking_level),
       calls: [],
       request_id: nil
     }}
  end

  @impl GenServer
  def handle_call({:record, call}, _from, state),
    do: {:reply, :ok, %{state | calls: state.calls ++ [call]}}

  def handle_call({:send_prompt, %{request_id: request_id}}, _from, state) do
    send(state.subscriber, {:agent_provider_event, request_id, %Event.AgentStart{}})
    {:reply, :ok, %{state | request_id: request_id}}
  end

  @impl GenServer
  def handle_info({:finish, request_id}, state) do
    send(state.subscriber, {:agent_provider_event, request_id, %Event.TextDelta{delta: "done"}})
    send(state.subscriber, {:agent_provider_event, request_id, %Event.AgentEnd{usage: nil}})
    {:noreply, state}
  end
end
