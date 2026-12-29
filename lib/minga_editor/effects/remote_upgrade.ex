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
  defstruct [:server_name, :destination, auto?: false, bootstrap: Bootstrap]

  @type t :: %__MODULE__{
          server_name: String.t(),
          auto?: boolean(),
          destination: Minga.Distribution.ConnectionManager.destination() | nil,
          bootstrap: module()
        }

  @request_timeout_ms 120_000

  @doc "Starts an asynchronous remote host upgrade if one is not already in flight for `server_name`."
  @spec schedule(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def schedule(%EditorState{} = state, server_name, opts \\ []) when is_binary(server_name) do
    auto? = Keyword.get(opts, :auto?, false)
    bootstrap = Keyword.get(opts, :bootstrap, Bootstrap)

    row =
      Keyword.get_lazy(opts, :destination, fn ->
        Minga.Distribution.ConnectionManager.connected(server_name, state.remote.manager)
      end)

    if Feedback.remote_upgrade_in_flight?(state.feedback, server_name) do
      if auto?,
        do: state,
        else: NoticeWorkflow.publish(state, "Upgrade already in progress for #{server_name}")
    else
      %{state | feedback: Feedback.mark_remote_upgrade_in_flight(state.feedback, server_name)}
      |> dispatch_request(server_name, auto?, bootstrap, row)
      |> HostsDrawerWorkflow.refresh_if_shown()
    end
  end

  @doc "Enqueues the effect on `EffectScheduler` when an upgrade reservation was already acquired."
  @spec enqueue(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def enqueue(%EditorState{} = state, server_name, opts \\ []) when is_binary(server_name) do
    auto? = Keyword.get(opts, :auto?, false)
    bootstrap = Keyword.get(opts, :bootstrap, Bootstrap)

    row =
      Keyword.get_lazy(opts, :destination, fn ->
        Minga.Distribution.ConnectionManager.connected(server_name, state.remote.manager)
      end)

    state
    |> dispatch_request(server_name, auto?, bootstrap, row)
    |> HostsDrawerWorkflow.refresh_if_shown()
  end

  defp dispatch_request(state, server_name, auto?, bootstrap, row) do
    with %{name: ^server_name, status: :connected} <- row,
         :ok <- Minga.Distribution.Work.offered(row),
         request =
           Request.new(
             %__MODULE__{
               server_name: server_name,
               auto?: auto?,
               bootstrap: bootstrap,
               destination: row
             },
             {:remote_upgrade, server_name},
             Policy.fifo(0),
             timeout_ms: @request_timeout_ms
           )
           # Restart ends this dial, but not the user's upgrade consent.
           # Keep the host lane and check the grant at dispatch and settlement.
           |> Request.for_host(row, :upgrade),
         {:ok, _, _} <- EffectScheduler.schedule(state.effect_scheduler, request) do
      state = MingaEditor.Remote.Operation.track_effect(state, request, row)

      if auto?,
        do: state,
        else: NoticeWorkflow.publish(state, "Upgrading remote host #{server_name}...")
    else
      _ -> unavailable(state, server_name)
    end
  catch
    :exit, _ -> unavailable(state, server_name)
  end

  defp unavailable(state, name) do
    %{state | feedback: Feedback.finish_remote_upgrade(state.feedback, name)}
    |> NoticeWorkflow.publish_failure("Upgrade unavailable. Check the connection to #{name}.")
  end

  @impl true
  @spec run(t()) :: {:ok, map()} | {:error, term()}
  def run(%__MODULE__{server_name: server_name, bootstrap: bootstrap, destination: row}) do
    if row && Minga.Distribution.ConnectionManager.offered?(row),
      do: bootstrap.upgrade(server_name, destination: row),
      else: {:error, :disconnected}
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
    MingaEditor.Remote.Operation.finish_effect(
      state,
      outcome,
      &HostDrift.apply_upgrade_result(&1, server_name, auto?, value)
    )
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: true
end
