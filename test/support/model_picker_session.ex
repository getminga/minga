defmodule MingaAgent.Test.ModelPickerSession do
  @moduledoc "Isolated model-candidate query endpoint for picker presentation tests."
  use GenServer

  @type candidates :: [MingaAgent.ModelCandidate.t()]
  @type state :: {candidates(), GenServer.server() | nil}

  @spec start_link(candidates() | state()) :: GenServer.on_start()
  def start_link(init_arg), do: GenServer.start_link(__MODULE__, init_arg)

  @impl true
  @spec init(candidates() | state()) :: {:ok, state()}
  def init({candidates, registry}), do: {:ok, {candidates, registry}}
  def init(candidates), do: {:ok, {candidates, nil}}

  @impl true
  @spec handle_call(
          :get_available_models
          | :inference_route_context
          | {:set_model_for_target, MingaAgent.Session.ConnectionTarget.t(), String.t()}
          | {:set_provider_for_target, MingaAgent.Session.ConnectionTarget.t(), String.t(),
             keyword()},
          GenServer.from(),
          state()
        ) ::
          {:reply,
           {:ok, candidates()}
           | {:ok, GenServer.server(), keyword()}
           | :ok
           | {:error, :unsupported | :missing_model}, state()}

  def handle_call(:inference_route_context, _from, {_candidates, nil} = state),
    do: {:reply, {:error, :unsupported}, state}

  def handle_call(:inference_route_context, _from, {_candidates, registry} = state),
    do: {:reply, {:ok, registry, []}, state}

  def handle_call(:get_available_models, _from, {candidates, _registry} = state),
    do: {:reply, {:ok, candidates}, state}

  def handle_call(
        {:set_model_for_target, %{session: session}, id},
        _from,
        {candidates, _} = state
      )
      when session == self() do
    if Enum.any?(candidates, &(MingaAgent.ModelSelection.id(&1.selection) == id)),
      do: {:reply, :ok, state},
      else: {:reply, {:error, :missing_model}, state}
  end

  def handle_call(
        {:set_model_for_target, %{session: session}, _selection, _level},
        _from,
        state
      )
      when session == self(),
      do: {:reply, :ok, state}

  # Accepts any provider switch for its own target; the test reads the requested change from the effect.
  def handle_call({:set_provider_for_target, %{session: session}, _id, _opts}, _from, state)
      when session == self(),
      do: {:reply, :ok, state}
end
