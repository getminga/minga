defmodule MingaEditor.Effects.RemoteStatusCheck do
  @moduledoc """
  Scheduled effect that fetches `MingaAgent.RemoteAPI.status/0` from a connected remote node off the Editor mailbox and routes version-drift evaluation through `MingaEditor.Remote.HostDrift`.
  """

  @behaviour MingaEditor.Effect

  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.HostDrift
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:server_name, :remote_node]
  defstruct [:server_name, :remote_node, :destination]

  @type t :: %__MODULE__{
          server_name: String.t(),
          remote_node: node(),
          destination: Minga.Distribution.ConnectionManager.destination() | nil
        }

  @request_timeout_ms 5_000

  @doc "Schedules a non-blocking `RemoteAPI.status/0` probe for a connected remote host."
  @spec schedule(EditorState.t(), String.t(), node()) :: EditorState.t()
  def schedule(%EditorState{effect_scheduler: nil} = state, _server_name, _remote_node),
    do: state

  def schedule(%EditorState{} = state, server_name, remote_node)
      when is_binary(server_name) and is_atom(remote_node) do
    case Minga.Distribution.ConnectionManager.connected(server_name, state.remote.manager) do
      %{node: ^remote_node} = row -> schedule_destination(state, row)
      _ -> state
    end
  end

  @doc "Probes the displayed attempt without resolving its alias again."
  @spec schedule_destination(EditorState.t(), Minga.Distribution.ConnectionManager.destination()) ::
          EditorState.t()
  def schedule_destination(%EditorState{effect_scheduler: nil} = state, _row), do: state

  def schedule_destination(state, %{name: name, node: peer} = row) do
    key = {:remote_status_check, name}

    case state.remote.effects[key] do
      {_, ^row} ->
        HostsDrawerWorkflow.probe(state, row, :pending)

      _ ->
        request =
          Request.new(
            %__MODULE__{server_name: name, remote_node: peer, destination: row},
            key,
            Policy.latest_wins(),
            timeout_ms: @request_timeout_ms
          )
          |> Request.for_host(row, :attempt)

        dispatch(state, row, request)
    end
  end

  defp dispatch(state, row, request) do
    with :ok <- Minga.Distribution.Work.offered(row),
         {:ok, _, _} <- EffectScheduler.schedule(state.effect_scheduler, request) do
      state
      |> MingaEditor.Remote.Operation.track_effect(request, row)
      |> HostsDrawerWorkflow.probe(row, :pending)
    else
      _ -> HostsDrawerWorkflow.probe(state, row, :unavailable)
    end
  catch
    :exit, _reason -> HostsDrawerWorkflow.probe(state, row, :unavailable)
  end

  @impl true
  @spec run(t()) :: {:ok, MingaAgent.RemoteAPI.status_info()} | {:error, term()}
  def run(%__MODULE__{remote_node: remote_node, destination: row}) do
    if row && Minga.Distribution.ConnectionManager.offered?(row),
      do: {:ok, :erpc.call(remote_node, MingaAgent.RemoteAPI, :status, [], @request_timeout_ms)},
      else: {:error, :disconnected}
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{
          request: %Request{
            effect: %__MODULE__{server_name: server_name, remote_node: remote_node}
          },
          value: {:completed, status_info}
        } = outcome
      )
      when is_map(status_info) do
    MingaEditor.Remote.Operation.finish_effect(state, outcome, fn current ->
      row = outcome.request.effect.destination

      current
      |> HostsDrawerWorkflow.probe(row, :ready)
      |> HostDrift.apply_remote_status(server_name, status_info,
        remote_node: remote_node,
        destination: row
      )
    end)
  end

  def apply(state, %Outcome{} = outcome),
    do:
      MingaEditor.Remote.Operation.finish_effect(
        state,
        outcome,
        &HostsDrawerWorkflow.probe(&1, outcome.request.effect.destination, :unavailable)
      )

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{} = outcome), do: Outcome.terminal?(outcome)
end
