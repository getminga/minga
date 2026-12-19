defmodule Minga.Test.ParserQueryFixture do
  @moduledoc "A parser endpoint whose queries the test can answer, drop, or deliver out of order."

  use GenServer
  alias Minga.Parser.EventCorrelation

  @spec start_link(pid()) :: GenServer.on_start()
  def start_link(owner), do: GenServer.start_link(__MODULE__, owner)

  @impl true
  @spec init(pid()) :: {:ok, pid()}
  def init(owner), do: {:ok, owner}

  @impl true
  @spec handle_call(term(), GenServer.from(), pid()) ::
          {:reply, term(), pid()} | {:noreply, pid()}
  def handle_call({:subscribe, _subscriber}, _from, owner), do: {:reply, :ok, owner}
  def handle_call({:unregister_buffer, _buffer}, _from, owner), do: {:reply, :ok, owner}
  def handle_call({:buffer_id, _buffer}, _from, owner), do: {:reply, nil, owner}

  def handle_call({:register_buffer_correlated, _buffer, _config, _label}, _from, owner),
    do: {:reply, EventCorrelation.new(make_ref(), 0), owner}

  def handle_call({:query, buffer, sequence, query, timeout}, from, owner) do
    send(owner, {:parser_query, from, buffer, sequence, query, timeout})
    {:noreply, owner}
  end

  @impl true
  @spec handle_cast(term(), pid()) :: {:noreply, pid()}
  def handle_cast(_presentation_update, owner), do: {:noreply, owner}
end
