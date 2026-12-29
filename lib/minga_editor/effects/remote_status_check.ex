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
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:server_name, :remote_node]
  defstruct [:server_name, :remote_node]

  @type t :: %__MODULE__{
          server_name: String.t(),
          remote_node: node()
        }

  @request_timeout_ms 5_000

  @doc "Schedules a non-blocking `RemoteAPI.status/0` probe for a connected remote host."
  @spec schedule(EditorState.t(), String.t(), node()) :: EditorState.t()
  def schedule(%EditorState{effect_scheduler: nil} = state, _server_name, _remote_node),
    do: state

  def schedule(%EditorState{} = state, server_name, remote_node)
      when is_binary(server_name) and is_atom(remote_node) do
    if remote_node == node() do
      state
    else
      request =
        Request.new(
          %__MODULE__{server_name: server_name, remote_node: remote_node},
          {:remote_status_check, server_name},
          Policy.latest_wins(),
          timeout_ms: @request_timeout_ms
        )

      _admitted = EffectScheduler.schedule(state.effect_scheduler, request)
      state
    end
  catch
    :exit, _reason -> state
  end

  @impl true
  @spec run(t()) :: {:ok, MingaAgent.RemoteAPI.status_info()} | {:error, term()}
  def run(%__MODULE__{remote_node: remote_node}) do
    {:ok, :erpc.call(remote_node, MingaAgent.RemoteAPI, :status, [], @request_timeout_ms)}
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
    {HostDrift.apply_remote_status(state, server_name, status_info, remote_node: remote_node),
     outcome}
  end

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, status_info}}) when is_map(status_info), do: true
  def render?(%Outcome{}), do: false
end
