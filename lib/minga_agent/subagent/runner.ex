defmodule MingaAgent.Subagent.Runner do
  @moduledoc """
  Drives one child agent for its parent Session.

  The runner starts the child's session through `MingaAgent.SessionManager` as a background subagent (so the editor lists it beneath its parent task), gives it the parent's session-wide tool trust, sends it each prompt the parent asks for, and watches its events. When a request it sent ends, the runner reads the child's final answer and reports it to the parent as `{:child_agent_event, id, runner, {:settled, outcome, text, run_seq}}`. A `reviewer` child must answer with a valid result; the runner reminds it up to three times and then reports it failed.

  The runner never decides a child's recorded status: `MingaAgent.Session.ChildLedger`, owned by the parent Session, does. The runner lives as long as the child's session. When the parent exits, the runner stops the child's session and exits too.
  """

  use GenServer, restart: :temporary

  alias Minga.Distribution.ConnectionManager
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent.AgentType
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.Subagent.Router
  alias MingaAgent.Subagent.SessionOptions
  alias MingaAgent.SubagentContext

  @max_reminders 3
  @prompt_retry_ms 50
  @prompt_retry_attempts 200
  @working [:thinking, :tool_executing]

  @typedoc "Options for `start_link/1`."
  @type opts :: [
          parent: pid(),
          id: String.t(),
          agent: AgentType.t(),
          task: String.t(),
          call: MingaAgent.Tool.Invocation.key() | nil,
          host: Router.host_target(),
          platform: Router.platform_target(),
          worktree: boolean() | nil,
          prompt: String.t(),
          session_manager: GenServer.server(),
          run_seq: pos_integer(),
          router_opts: keyword(),
          remote_call_fun: (node(), module(), atom(), list(), timeout() -> term())
        ]

  @typep parent_context :: {SubagentContext.t(), %{String.t() => Session.trust_scope()}}
  @typep launch_result :: {:ok, state(), Handle.t()} | {:error, String.t()}

  @typep remote_route :: %{
           server_name: String.t(),
           node: node(),
           token: String.t(),
           worktree_path: String.t() | nil,
           branch: String.t() | nil,
           repo_root: String.t() | nil
         }

  @typep phase ::
           :starting
           | :idle
           | {:sending, String.t(), non_neg_integer(), non_neg_integer(), reference()}
           | {:awaiting, non_neg_integer(), boolean()}

  @typep state :: %{
           parent: pid(),
           id: String.t(),
           agent: AgentType.t(),
           task: String.t(),
           call: MingaAgent.Tool.Invocation.key() | nil,
           host: Router.host_target(),
           platform: Router.platform_target(),
           worktree: boolean() | nil,
           first_prompt: String.t(),
           manager: GenServer.server(),
           router_opts: keyword(),
           remote_call_fun: (node(), module(), atom(), list(), timeout() -> term()),
           route: remote_route() | nil,
           child: pid() | nil,
           session_id: String.t() | nil,
           phase: phase(),
           run_seq: pos_integer(),
           stop_target: {String.t(), String.t()} | nil,
           last_error: String.t() | nil
         }

  @doc "Starts a runner. It starts the child's session after `init/1` returns, so the parent is never called while it waits."
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Sends a follow-up prompt for `run_seq` to the child. The parent has already counted it as running."
  @spec follow_up(pid(), String.t(), pos_integer()) :: :ok
  def follow_up(runner, prompt, run_seq)
      when is_pid(runner) and is_binary(prompt) and is_integer(run_seq) and run_seq >= 1,
      do: GenServer.cast(runner, {:follow_up, prompt, run_seq})

  @doc """
  Adds a message to the child's current request.

  When that request has already settled, the runner reports `{:steer_missed, prompt}` to the parent after its settle report, and the parent sends the message as a counted follow-up.
  """
  @spec steer(pid(), String.t()) :: :ok
  def steer(runner, prompt) when is_pid(runner) and is_binary(prompt),
    do: GenServer.cast(runner, {:steer, prompt})

  @doc "Stops the child's current request. The child keeps its session for a later follow-up."
  @spec stop(pid()) :: :ok
  def stop(runner) when is_pid(runner), do: GenServer.cast(runner, :stop)

  @doc "Ends the child's session and the runner."
  @spec shut_down(pid()) :: :ok
  def shut_down(runner) when is_pid(runner), do: GenServer.cast(runner, :shut_down)

  @impl GenServer
  def init(opts) do
    parent = Keyword.fetch!(opts, :parent)
    Process.monitor(parent)

    state = %{
      parent: parent,
      id: Keyword.fetch!(opts, :id),
      agent: Keyword.fetch!(opts, :agent),
      task: Keyword.fetch!(opts, :task),
      call: Keyword.get(opts, :call),
      host: Keyword.get(opts, :host, :auto),
      platform: Keyword.get(opts, :platform, :any),
      worktree: Keyword.get(opts, :worktree),
      first_prompt: Keyword.fetch!(opts, :prompt),
      manager: Keyword.get(opts, :session_manager, SessionManager),
      router_opts: Keyword.get(opts, :router_opts, []),
      remote_call_fun: Keyword.get(opts, :remote_call_fun, &:erpc.call/5),
      route: nil,
      child: nil,
      session_id: nil,
      phase: :starting,
      run_seq: Keyword.get(opts, :run_seq, 1),
      stop_target: nil,
      last_error: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    case safe_call(fn -> Session.child_start_context(state.parent, state.id, state.run_seq) end) do
      {:ok, context, trust} ->
        case start_child(state, {context, trust}) do
          {:ok, started, handle} ->
            accept_started_child(started, handle)

          {:error, message} ->
            report(state, {:settled, :failed, message, state.run_seq})
            {:stop, :normal, state}
        end

      _retired_or_gone ->
        {:stop, :normal, state}
    end
  end

  @impl GenServer
  def handle_cast({:follow_up, prompt, run_seq}, %{phase: :idle} = state),
    do: {:noreply, send_prompt(%{state | run_seq: run_seq}, prompt, 0)}

  def handle_cast({:follow_up, _prompt, _run_seq}, state), do: {:noreply, state}

  # A message for a working child joins its current request; the request's end reports the answer.
  # A child that went idle before the runner saw it starts a new turn with the message instead.
  # That turn is now the request: the stale idle event is ignored and the new turn's end settles it.
  def handle_cast({:steer, prompt}, %{phase: {:awaiting, reminders, _seen?}} = state) do
    case send_child_prompt(state, prompt) do
      {:queued, :steering} ->
        {:noreply, state}

      :ok ->
        {:noreply, %{state | phase: {:awaiting, reminders, false}}}

      {:error, reason} when reason in [:retired_child, :prompt_authorization_unavailable] ->
        # Never turn an unauthorized steer into a follow-up. The in-flight request can still settle.
        {:noreply, state}

      _refused ->
        report(state, {:steer_missed, prompt})
        {:noreply, state}
    end
  end

  # The child's session is not ready for the request's prompt yet, so the message goes with it.
  def handle_cast(
        {:steer, prompt},
        %{phase: {:sending, pending, reminders, attempt, ref}} = state
      ),
      do:
        {:noreply,
         %{state | phase: {:sending, pending <> "\n\n" <> prompt, reminders, attempt, ref}}}

  def handle_cast({:steer, prompt}, state) do
    report(state, {:steer_missed, prompt})
    {:noreply, state}
  end

  def handle_cast(:stop, %{phase: {:sending, _prompt, _reminders, _attempt, timer}} = state) do
    Process.cancel_timer(timer)
    {:noreply, settle(state, :cancelled, "Stopped before it started.")}
  end

  def handle_cast(
        :stop,
        %{phase: {:awaiting, _reminders, _seen?}, stop_target: {_, _} = target} = state
      ) do
    _ = stop_child_turn(state, target)
    {:noreply, state}
  end

  def handle_cast(:stop, %{phase: {:awaiting, _reminders, _seen?}} = state) do
    _ = abort_child_session(state)
    {:noreply, settle(state, :cancelled, final_answer(state, ""))}
  end

  def handle_cast(:stop, state), do: {:noreply, state}

  def handle_cast(:shut_down, state) do
    stop_child_session(state)
    {:stop, :normal, state}
  end

  @impl GenServer
  def handle_info(
        {:retry_prompt, ref},
        %{phase: {:sending, prompt, reminders, attempt, ref}} = state
      ),
      do: {:noreply, send_prompt(state, prompt, reminders, attempt + 1)}

  def handle_info({:retry_prompt, _stale}, state), do: {:noreply, state}

  def handle_info({:agent_event, child, event}, %{child: child} = state),
    do: {:noreply, observe(state, event)}

  def handle_info({:agent_event, _other, _event}, state), do: {:noreply, state}

  def handle_info({:DOWN, _ref, :process, parent, _reason}, %{parent: parent} = state) do
    stop_child_session(state)
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, _ref, :process, child, reason}, %{child: child} = state) do
    state =
      if busy?(state),
        do: settle(state, :failed, child_down_message(state, reason)),
        else: state

    {:stop, :normal, %{state | child: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Child session ──────────────────────────────────────────────────────────

  @spec accept_started_child(state(), Handle.t()) ::
          {:noreply, state()} | {:stop, :normal, state()}
  defp accept_started_child(state, handle) do
    case safe_call(fn -> Session.accept_child_start(state.parent, state.run_seq, handle) end) do
      :ok ->
        {:noreply, send_prompt(state, state.first_prompt, 0)}

      _retired_or_gone ->
        discard_started_child(state)
        {:stop, :normal, state}
    end
  end

  @spec start_child(state(), parent_context()) :: launch_result()
  defp start_child(state, {parent_ctx, _trust} = parent) do
    router_args =
      Keyword.merge(
        [
          host: state.host,
          platform: state.platform,
          worktree: state.worktree,
          project_root: parent_ctx.project_root
        ],
        state.router_opts
      )

    case Router.resolve(router_args) do
      {:ok, :local} ->
        start_local_child(state, parent)

      {:ok, {:remote, worker}} ->
        start_remote_or_fallback(state, worker, parent)

      {:error, message} ->
        {:error, message}
    end
  end

  @spec start_remote_or_fallback(state(), Router.remote_target(), parent_context()) ::
          launch_result()
  defp start_remote_or_fallback(state, worker, parent) do
    case start_remote_child(state, worker, parent) do
      {:ok, _started, _handle} = success ->
        success

      {:error, :draining, _message} ->
        ConnectionManager.mark_draining(worker.node)

        if state.host == :auto do
          Minga.Log.info(
            :agent,
            "[Subagent] Remote worker #{worker.server_name} is draining; falling back to local execution"
          )

          start_local_child(state, parent)
        else
          {:error, "Remote host #{inspect(worker.server_name)} is draining and refused the task."}
        end

      {:error, _reason, message} ->
        if state.host == :auto do
          Minga.Log.warning(
            :agent,
            "[Subagent] Remote start on #{worker.server_name} failed (#{message}); falling back to local execution"
          )

          start_local_child(state, parent)
        else
          {:error, message}
        end
    end
  end

  @spec start_remote_child(state(), Router.remote_target(), parent_context()) ::
          {:ok, state(), Handle.t()} | {:error, atom(), String.t()}
  defp start_remote_child(state, worker, {parent_ctx, trust}) do
    remote_opts = [
      repo_root: worker.matched_repo_path || parent_ctx.project_root,
      worktree?: worker.worktree?,
      task: state.task,
      child_id: state.id,
      call: state.call,
      tool_allowlist: AgentType.tool_allowlist(state.agent),
      parent_context: parent_ctx,
      trusted_tools: for({name, :session} <- trust, do: name)
    ]

    # An older broker must refuse before launching anything; its legacy start publishes eagerly.
    case remote_call(
           state,
           worker.node,
           RemoteAPI,
           :prepare_remote_subagent,
           [remote_opts],
           15_000
         ) do
      {:ok, %{session_id: session_id, pid: pid, token: token} = info} ->
        attach_remote(state, worker, info, session_id, pid, token)

      {:error, :draining} ->
        {:error, :draining, "Remote host #{inspect(worker.server_name)} is draining."}

      {:error, {:exception, :undef, [{RemoteAPI, :prepare_remote_subagent, _, _} | _]}} ->
        {:error, :unsupported_prepare,
         "Remote host #{inspect(worker.server_name)} needs a Minga update to run child agents. Update the worker or choose a different host."}

      {kind, reason} when kind in [:error, :exit] ->
        {:error, :start_failed,
         "Could not start remote child on #{worker.server_name}: #{inspect(reason, limit: 5)}"}
    end
  end

  @spec attach_remote(
          state(),
          Router.remote_target(),
          map(),
          String.t(),
          pid(),
          String.t()
        ) :: {:ok, state(), Handle.t()} | {:error, atom(), String.t()}
  defp attach_remote(state, worker, info, session_id, pid, token) do
    case remote_call(
           state,
           worker.node,
           RemoteAPI,
           :attach,
           [session_id, token, self(), [role: :driver]],
           15_000
         ) do
      {:ok, _attach_result} ->
        Process.monitor(pid)

        route = %{
          server_name: worker.server_name,
          node: worker.node,
          token: token,
          worktree_path: Map.get(info, :worktree_path),
          branch: Map.get(info, :branch),
          repo_root: Map.get(info, :repo_root)
        }

        handle =
          Handle.new(
            session_id: session_id,
            pid: pid,
            parent_pid: state.parent,
            task: state.task,
            model: Map.get(info, :model),
            call: state.call,
            child_id: state.id,
            started_at: DateTime.utc_now(),
            host: worker.server_name,
            node: worker.node,
            worktree_path: route.worktree_path,
            branch: route.branch,
            token: token
          )

        {:ok, %{state | child: pid, session_id: session_id, route: route}, handle}

      {kind, reason} when kind in [:error, :exit] ->
        cleanup_failed_remote_attach(state, worker.node, session_id, token, info)

        {:error, :attach_failed,
         "Could not attach to remote child on #{worker.server_name}: #{inspect(reason, limit: 5)}"}
    end
  end

  @spec cleanup_failed_remote_attach(state(), node(), String.t(), String.t(), map()) :: :ok
  defp cleanup_failed_remote_attach(state, remote_node, session_id, token, info) do
    _ = remote_call(state, remote_node, RemoteAPI, :stop_session, [session_id, token], 5_000)

    case {Map.get(info, :repo_root), Map.get(info, :worktree_path)} do
      {repo_root, worktree_path} when is_binary(repo_root) and is_binary(worktree_path) ->
        remove_opts =
          case Map.get(info, :branch) do
            branch when is_binary(branch) and branch != "" -> [branch: branch]
            _ -> []
          end

        _ =
          remote_call(
            state,
            remote_node,
            RemoteAPI,
            :remove_remote_worktree,
            [repo_root, worktree_path, remove_opts],
            5_000
          )

        :ok

      _ ->
        :ok
    end
  end

  @spec start_local_child(state(), parent_context()) :: launch_result()
  defp start_local_child(state, {parent_ctx, trust}) do
    with {:ok, session_opts} <- child_session_opts(state, parent_ctx),
         {:ok, %Handle{} = handle} <-
           SessionManager.start_background_subagent(state.manager, state.parent, state.task,
             session_opts: session_opts,
             model: Keyword.get(session_opts, :model_name),
             publish?: false,
             call: state.call,
             child_id: state.id
           ) do
      Process.monitor(handle.pid)

      follow_child(
        %{state | child: handle.pid, session_id: handle.session_id, route: nil},
        handle,
        trust
      )
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, reason} -> {:error, "Could not start the child agent: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "Could not start the child agent: #{inspect(reason, limit: 5)}"}
  end

  @spec follow_child(state(), Handle.t(), %{String.t() => Session.trust_scope()}) ::
          launch_result()
  defp follow_child(state, handle, trust) do
    case safe_call(fn -> Session.subscribe(state.child, self(), [role: :viewer], 15_000) end) do
      :ok ->
        Enum.each(trust, &trust_in_child(state.child, &1))
        {:ok, state, %{handle | model: child_model(state) || handle.model}}

      _failed ->
        stop_child_session(state)
        {:error, "Could not follow the child agent's session."}
    end
  end

  @spec child_session_opts(state(), SubagentContext.t()) ::
          {:ok, keyword()} | {:error, String.t()}
  defp child_session_opts(state, context) do
    case SessionOptions.build(
           parent_context: context,
           provider_opts: [tool_allowlist: AgentType.tool_allowlist(state.agent)]
         ) do
      # The child is named by its task, not by the instructions its first prompt wraps around it.
      {:ok, opts} ->
        {:ok, Keyword.put(opts, :conversation_title, state.task)}

      {:error, {:provider_resolution_failed, reason}} ->
        {:error, "Could not resolve the child agent's provider: #{reason}"}
    end
  end

  @spec trust_in_child(pid(), {String.t(), Session.trust_scope()}) :: :ok
  defp trust_in_child(child, {name, :session}) do
    _ = safe_call(fn -> Session.set_tool_trust(child, name, :session) end)
    :ok
  end

  defp trust_in_child(_child, _turn_scoped), do: :ok

  @spec child_model(state()) :: String.t() | nil
  defp child_model(state) do
    case safe_call(fn -> Session.subagent_context(state.child) end) do
      %{model: model} when is_binary(model) -> model
      _unknown -> nil
    end
  end

  @spec discard_started_child(state()) :: :ok
  defp discard_started_child(%{route: %{node: node, token: token} = route} = state),
    do: cleanup_failed_remote_attach(state, node, state.session_id, token, route)

  defp discard_started_child(state), do: stop_child_session(state)

  @spec stop_child_session(state()) :: :ok
  defp stop_child_session(%{session_id: nil}), do: :ok
  defp stop_child_session(%{child: nil, route: %{}}), do: :ok

  defp stop_child_session(%{route: %{node: remote_node, token: token}} = state) do
    _ =
      remote_call(state, remote_node, RemoteAPI, :stop_session, [state.session_id, token], 5_000)

    :ok
  end

  defp stop_child_session(state) do
    _ = safe_call(fn -> SessionManager.stop_session(state.manager, state.session_id) end)
    :ok
  end

  # ── Requests ───────────────────────────────────────────────────────────────

  @spec send_prompt(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp send_prompt(state, prompt, reminders, attempt \\ 0) do
    case send_child_prompt(state, prompt) do
      :ok ->
        %{state | phase: {:awaiting, reminders, false}, last_error: nil}

      {:queued, :steering} ->
        %{state | phase: {:awaiting, reminders, true}, last_error: nil}

      {:error, :retired_child} ->
        %{state | phase: :idle}

      {:error, :prompt_authorization_unavailable} ->
        settle(
          state,
          :failed,
          "The parent session did not respond to authorize the child's prompt."
        )

      {:error, :provider_not_ready} when attempt < @prompt_retry_attempts ->
        ref = make_ref()
        Process.send_after(self(), {:retry_prompt, ref}, @prompt_retry_ms)
        %{state | phase: {:sending, prompt, reminders, attempt, ref}}

      {:error, reason} ->
        settle(
          %{state | phase: {:awaiting, reminders, false}},
          :failed,
          "The child agent could not take its request: #{inspect(reason, limit: 5)}"
        )

      {:exit, reason} ->
        settle(
          %{state | phase: {:awaiting, reminders, false}},
          :failed,
          "The child agent could not take its request: #{inspect(reason, limit: 5)}"
        )
    end
  end

  @spec observe(state(), term()) :: state()
  defp observe(state, {:stop_target_changed, target}), do: %{state | stop_target: target}

  defp observe(state, {:error, message}) when is_binary(message),
    do: %{state | last_error: message}

  defp observe(%{phase: {:awaiting, reminders, _seen?}} = state, {:status_changed, status})
       when status in @working,
       do: %{state | phase: {:awaiting, reminders, true}}

  defp observe(%{phase: {:awaiting, reminders, true}} = state, {:status_changed, :idle}),
    do: finish_request(state, reminders)

  defp observe(%{phase: {:awaiting, _reminders, _seen?}} = state, {:status_changed, :stopped}),
    do: settle(state, :cancelled, final_answer(state, "Stopped before it answered."))

  defp observe(%{phase: {:awaiting, _reminders, _seen?}} = state, {:status_changed, :error}),
    do: settle(state, :failed, state.last_error || "The child agent's request failed.")

  defp observe(state, _event), do: state

  @spec finish_request(state(), non_neg_integer()) :: state()
  defp finish_request(state, reminders) do
    answer = final_answer(state, "(the child agent finished with no text output)")

    case AgentType.validate_result(state.agent, answer) do
      {:ok, result} ->
        settle(state, :completed, result)

      {:error, problem} when reminders < @max_reminders ->
        send_prompt(state, AgentType.reminder(state.agent, problem), reminders + 1)

      {:error, problem} ->
        settle(
          state,
          :failed,
          "The #{state.agent} did not return a valid result after #{@max_reminders} reminders (#{problem}). Its last answer:\n\n#{answer}"
        )
    end
  end

  @spec settle(state(), :completed | :failed | :cancelled, String.t()) :: state()
  defp settle(state, outcome, text) do
    report(state, {:settled, outcome, text, state.run_seq})
    %{state | phase: :idle}
  end

  @spec report(state(), term()) :: :ok
  defp report(state, event) do
    send(state.parent, {:child_agent_event, state.id, self(), event})
    :ok
  end

  # The final answer is the child's last assistant message after the latest prompt.
  @spec final_answer(state(), String.t()) :: String.t()
  defp final_answer(state, fallback) do
    case fetch_child_messages(state) do
      messages when is_list(messages) ->
        messages
        |> Enum.reverse()
        |> Enum.take_while(&(not user_message?(&1)))
        |> Enum.find_value(fallback, &assistant_text/1)

      _unavailable ->
        fallback
    end
  end

  @spec fetch_child_messages(state()) :: [term()] | {:error, term()} | {:exit, term()}
  defp fetch_child_messages(%{route: %{node: remote_node, token: token}} = state) do
    case remote_call(
           state,
           remote_node,
           RemoteAPI,
           :session_messages,
           [state.session_id, token, state.child],
           10_000
         ) do
      {:ok, messages} when is_list(messages) -> messages
      other -> other
    end
  end

  defp fetch_child_messages(state) do
    safe_call(fn -> Session.messages(state.child) end)
  end

  @spec send_child_prompt(state(), String.t()) :: term()
  defp send_child_prompt(state, prompt) do
    case safe_call(fn ->
           Session.authorize_child_prompt(state.parent, state.id, state.run_seq)
         end) do
      :ok -> dispatch_child_prompt(state, prompt)
      {:error, :retired_child} = retired -> retired
      {:exit, _reason} -> {:error, :prompt_authorization_unavailable}
    end
  end

  @spec dispatch_child_prompt(state(), String.t()) :: term()
  defp dispatch_child_prompt(%{route: %{node: remote_node, token: token}} = state, prompt) do
    remote_call(
      state,
      remote_node,
      RemoteAPI,
      :send_prompt,
      [state.session_id, token, self(), prompt],
      15_000
    )
  end

  defp dispatch_child_prompt(state, prompt) do
    safe_call(fn -> Session.send_prompt(state.child, prompt) end)
  end

  @spec stop_child_turn(state(), {String.t(), String.t()}) :: term()
  defp stop_child_turn(%{route: %{node: remote_node, token: token}} = state, target) do
    remote_call(
      state,
      remote_node,
      RemoteAPI,
      :stop_turn,
      [state.session_id, token, state.child, target],
      10_000
    )
  end

  defp stop_child_turn(state, target) do
    safe_call(fn -> Session.stop_turn(state.child, target) end)
  end

  @spec abort_child_session(state()) :: term()
  defp abort_child_session(%{route: %{node: remote_node, token: token}} = state) do
    remote_call(
      state,
      remote_node,
      RemoteAPI,
      :abort_session,
      [state.session_id, token],
      10_000
    )
  end

  defp abort_child_session(state) do
    safe_call(fn -> Session.abort(state.child) end)
  end

  @spec child_down_message(state(), term()) :: String.t()
  defp child_down_message(
         %{route: %{server_name: server_name, node: remote_node} = route} = state,
         :noconnection
       ) do
    worktree_note =
      case {route.worktree_path, route.branch} do
        {wt, branch} when is_binary(wt) and is_binary(branch) ->
          " Worktree #{wt} (branch #{branch}) and session #{state.session_id} remain preserved on #{server_name}."

        _ ->
          " Session #{state.session_id} remains preserved on #{server_name}."
      end

    "Lost connection to remote host #{server_name} (#{remote_node}) while the child agent was running.#{worktree_note}"
  end

  defp child_down_message(%{route: %{server_name: server_name}}, _reason) do
    "The remote child agent's session on #{server_name} ended unexpectedly."
  end

  defp child_down_message(_state, _reason) do
    "The child agent's session ended unexpectedly."
  end

  @spec remote_call(state(), node(), module(), atom(), list(), timeout()) :: term()
  defp remote_call(state, node, mod, fun, args, timeout) do
    state.remote_call_fun.(node, mod, fun, args, timeout)
  rescue
    error in ErlangError ->
      {:error, error.original}

    error ->
      {:error, error}
  catch
    :exit, reason -> {:exit, reason}
  end

  @spec assistant_text(term()) :: String.t() | nil
  defp assistant_text({:assistant, text}) when is_binary(text) do
    case String.trim(text) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp assistant_text(_message), do: nil

  @spec user_message?(term()) :: boolean()
  defp user_message?({:user, _text}), do: true
  defp user_message?({:user, _text, _images}), do: true
  defp user_message?({:user, _text, _images, :sent_now}), do: true
  defp user_message?(_message), do: false

  @spec busy?(state()) :: boolean()
  defp busy?(%{phase: {:awaiting, _, _}}), do: true
  defp busy?(%{phase: {:sending, _, _, _, _}}), do: true
  defp busy?(_state), do: false

  @spec safe_call((-> result)) :: result | {:exit, term()} when result: term()
  defp safe_call(fun) do
    fun.()
  catch
    :exit, reason -> {:exit, reason}
  end
end
