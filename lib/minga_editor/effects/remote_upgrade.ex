defmodule MingaEditor.Effects.RemoteUpgrade do
  @moduledoc """
  Scheduled effect that runs `Minga.Remote.Bootstrap.upgrade/2` off the Editor mailbox and reports completion back to `MingaEditor.Remote.HostDrift`.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Remote.Bootstrap
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.HostDrift
  alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback

  @enforce_keys [:server_name]
  defstruct [:server_name, auto?: false, bootstrap: Bootstrap]

  @type t :: %__MODULE__{
          server_name: String.t(),
          auto?: boolean(),
          bootstrap: module()
        }

  @request_timeout_ms 120_000

  @doc "Starts an asynchronous remote host upgrade if one is not already in flight for `server_name`."
  @spec schedule(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def schedule(%EditorState{} = state, server_name, opts \\ []) when is_binary(server_name) do
    auto? = Keyword.get(opts, :auto?, false)
    bootstrap = Keyword.get(opts, :bootstrap, Bootstrap)

    if Feedback.remote_upgrade_in_flight?(state.feedback, server_name) do
      if auto?,
        do: state,
        else: NoticeWorkflow.publish(state, "Upgrade already in progress for #{server_name}")
    else
      %{state | feedback: Feedback.mark_remote_upgrade_in_flight(state.feedback, server_name)}
      |> dispatch_request(server_name, auto?, bootstrap)
      |> HostsDrawerWorkflow.refresh_if_shown()
    end
  end

  @doc "Enqueues the effect on `EffectScheduler` when an upgrade reservation was already acquired."
  @spec enqueue(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def enqueue(%EditorState{} = state, server_name, opts \\ []) when is_binary(server_name) do
    auto? = Keyword.get(opts, :auto?, false)
    bootstrap = Keyword.get(opts, :bootstrap, Bootstrap)

    state
    |> dispatch_request(server_name, auto?, bootstrap)
    |> HostsDrawerWorkflow.refresh_if_shown()
  end

  @spec dispatch_request(EditorState.t(), String.t(), boolean(), module()) :: EditorState.t()
  defp dispatch_request(%EditorState{effect_scheduler: nil} = state, server_name, _auto?, _mod) do
    %{state | feedback: Feedback.finish_remote_upgrade(state.feedback, server_name)}
  end

  defp dispatch_request(%EditorState{} = state, server_name, auto?, bootstrap) do
    request =
      Request.new(
        %__MODULE__{server_name: server_name, auto?: auto?, bootstrap: bootstrap},
        {:remote_upgrade, server_name},
        Policy.latest_wins(),
        timeout_ms: @request_timeout_ms
      )

    _admitted = EffectScheduler.schedule(state.effect_scheduler, request)

    if auto? do
      state
    else
      NoticeWorkflow.publish(state, "Upgrading remote host #{server_name}...")
    end
  catch
    :exit, _reason ->
      %{state | feedback: Feedback.finish_remote_upgrade(state.feedback, server_name)}
  end

  @impl true
  @spec run(t()) :: {:ok, map()} | {:error, term()}
  def run(%__MODULE__{server_name: server_name, bootstrap: bootstrap}) do
    bootstrap.upgrade(server_name, [])
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{
          request: %Request{effect: %__MODULE__{server_name: server_name, auto?: auto?}},
          value: value
        } = outcome
      ) do
    {HostDrift.apply_upgrade_result(state, server_name, auto?, value), outcome}
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: true
end
