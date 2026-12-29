defmodule MingaEditor.Remote.Operation do
  @moduledoc "Editor-generation ownership of remote requests. Only the exact admitted continuation receives a reply."
  alias Minga.Distribution.Work
  alias MingaEditor.State
  alias MingaEditor.State.Remote
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Effect.{Outcome, Request}

  @callback remote_result(State.t(), term(), term()) :: State.t()

  @doc "Keeps the editor's cached offers tied to the manager that issued them, even between requests."
  @spec watch_manager(State.t(), pid() | nil) :: State.t()
  def watch_manager(state, nil), do: state
  def watch_manager(%{remote: %{manager_monitor: {pid, _}}} = state, pid), do: state

  def watch_manager(%{remote: %{manager_monitor: {old, ref}}} = state, pid) do
    Process.demonitor(ref, [:flush])
    state |> MingaEditor.Commands.RemoteHosts.owner_down(old, ref) |> watch_manager(pid)
  end

  def watch_manager(state, pid) do
    ref = :erlang.monitor(:process, pid, [{:tag, :remote_manager_down}])
    %{state | remote: Remote.put_manager_monitor(state.remote, {pid, ref})}
  end

  @doc "Revokes cached results only for the dead incarnation, not another manager at the same name."
  @spec retire_manager(State.t(), pid()) :: State.t()
  def retire_manager(state, pid) do
    state = revoke_effects(state, fn _, row -> row.owner == pid end)

    state =
      for {name, %{row: %{owner: ^pid}}} <- state.remote.session_lists, reduce: state do
        current ->
          remote = Remote.put_server_status(current.remote, name, :disconnected)
          MingaEditor.Remote.Discovery.disconnect(%{current | remote: remote}, name)
      end

    case state.remote.file_listing do
      %{row: %{owner: ^pid} = row} -> MingaEditor.Commands.RemoteFiles.disconnect(state, row)
      _ -> state
    end
  end

  @spec start(State.t(), Work.target(), module(), term(), (-> term()), keyword()) :: State.t()
  def start(state, target, handler, context, work, opts \\ []) do
    case Work.start(target, :editor, work, opts) do
      {:ok, ref} ->
        next = %{state | remote: Remote.track(state.remote, ref, handler, context, target)}
        if is_map(target), do: watch_manager(next, target.owner), else: next

      {:error, _} = error ->
        handler.remote_result(state, context, error)
    end
  end

  @spec session(State.t(), pid(), module(), term(), (-> term()), keyword()) :: State.t()
  def session(state, session, handler, context, work, opts \\ []) do
    driver = SessionClient.driver(state, session)
    target = if driver, do: driver.destination || node(session), else: node(session)
    start(state, target, __MODULE__, {session, driver, handler, context}, work, opts)
  end

  @spec remote_result(State.t(), term(), term()) :: State.t()
  def remote_result(state, {session, driver, handler, context}, result) do
    if driver == SessionClient.driver(state, session),
      do: handler.remote_result(state, context, result),
      else: state
  end

  @doc "Registers the one admitted candidate for a host resource, including the endpoint that authorized it."
  @spec track_effect(State.t(), Request.t(), Work.target()) :: State.t()
  def track_effect(state, request, target) do
    state = if is_map(target), do: watch_manager(state, target.owner), else: state
    %{state | remote: Remote.put_effect(state.remote, request.resource, request.id, target)}
  end

  @spec finish_effect(State.t(), Outcome.t(), (State.t() -> State.t())) ::
          {State.t(), Outcome.t()}
  def finish_effect(state, %Outcome{request: %{resource: key, id: id}} = outcome, install) do
    case state.remote.effects[key] do
      {^id, target} ->
        if Outcome.terminal?(outcome) do
          next = %{state | remote: Remote.finish_effect(state.remote, key)}
          finish_current(next, outcome, target, install)
        else
          {state, outcome}
        end

      _ ->
        if outcome.grant, do: Minga.Distribution.AttachmentGrant.release(outcome.grant)
        {state, Outcome.stale(outcome, :superseded)}
    end
  end

  defp finish_current(state, outcome, target, install) do
    if authorized_result?(outcome.request.resource, target) and accept_grant?(outcome, target) do
      {install.(state), outcome}
    else
      if outcome.grant, do: Minga.Distribution.AttachmentGrant.release(outcome.grant)

      {retire_effect(state, outcome.request.resource, target),
       Outcome.stale(outcome, :disconnected)}
    end
  end

  @doc "Checks the live driver and consumes the exact registered session result before applying its payload."
  @spec accept_session?(State.t(), Outcome.t()) :: boolean()
  def accept_session?(_, %Outcome{request: %{session_origin: nil}}), do: true

  def accept_session?(state, %Outcome{request: request} = outcome) do
    if Request.current?(request, state) do
      not Outcome.terminal?(outcome) or accept_grant?(outcome, request.destination)
    else
      if outcome.grant, do: Minga.Distribution.AttachmentGrant.release(outcome.grant)
      false
    end
  end

  # This local deadline carries no worker payload. A remote {:error, :timeout}
  # still requires the same one-shot handoff as any successful result.
  defp accept_grant?(%Outcome{expired?: true, value: {:failed, :timeout}}, _), do: true
  defp accept_grant?(_, target) when is_atom(target), do: true
  defp accept_grant?(%{grant: nil}, _), do: false

  defp accept_grant?(outcome, row),
    do:
      Minga.Distribution.AttachmentGrant.consume(
        outcome.grant,
        {row, {self(), outcome.request.id}}
      )

  @doc "Releases only superseded host requests. An upgrade owns consent through its own daemon restart."
  @spec reconcile(State.t()) :: State.t()
  def reconcile(state),
    do: revoke_effects(state, fn key, row -> not authorized_result?(key, row) end)

  defp revoke_effects(state, revoke?) do
    for {key, {id, row}} when is_map(row) <- state.remote.effects,
        revoke?.(key, row),
        reduce: state do
      current ->
        MingaEditor.EffectScheduler.revoke(current.effect_scheduler, id)
        retire_effect(%{current | remote: Remote.finish_effect(current.remote, key)}, key, row)
    end
  end

  defp authorized_result?({:remote_upgrade, name}, %{name: name} = row),
    do: Minga.Distribution.ConnectionManager.upgrade_consent(row) == :ok

  defp authorized_result?(_, target), do: Work.current?(target)

  defp retire_effect(state, {:remote_status_check, _}, row),
    do: MingaEditor.Shell.Traditional.HostsDrawerWorkflow.probe(state, row, :unavailable)

  defp retire_effect(state, {:remote_upgrade, name}, _) do
    %{state | feedback: MingaEditor.State.Feedback.finish_remote_upgrade(state.feedback, name)}
  end

  defp retire_effect(state, _, _), do: state

  @spec complete(State.t(), reference(), term()) :: State.t()
  def complete(state, ref, result) do
    case Remote.take(state.remote, ref) do
      {nil, _} ->
        state

      {{handler, context, target}, remote} ->
        result =
          if is_nil(target) or Work.current?(target),
            do: Work.accept(ref, result),
            else: {:error, :disconnected}

        handler.remote_result(%{state | remote: remote}, context, result)
    end
  end
end
