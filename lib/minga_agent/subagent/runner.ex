defmodule MingaAgent.Subagent.Runner do
  @moduledoc """
  Drives one child agent for its parent Session.

  The runner starts the child's session through `MingaAgent.SessionManager` as a background subagent (so the editor lists it beneath its parent task), gives it the parent's session-wide tool trust, sends it each prompt the parent asks for, and watches its events. When a request it sent ends, the runner reads the child's final answer and reports it to the parent as `{:child_agent_event, id, runner, {:settled, outcome, text}}`. A `reviewer` child must answer with a valid result; the runner reminds it up to three times and then reports it failed.

  The runner never decides a child's recorded status: `MingaAgent.Session.ChildLedger`, owned by the parent Session, does. The runner lives as long as the child's session. When the parent exits, the runner stops the child's session and exits too.
  """

  use GenServer, restart: :temporary

  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.Subagent.AgentType
  alias MingaAgent.Subagent.Handle
  alias MingaAgent.Subagent.SessionOptions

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
          prompt: String.t(),
          session_manager: GenServer.server()
        ]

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
           first_prompt: String.t(),
           manager: GenServer.server(),
           child: pid() | nil,
           session_id: String.t() | nil,
           phase: phase(),
           stop_target: {String.t(), String.t()} | nil,
           last_error: String.t() | nil
         }

  @doc "Starts a runner. It starts the child's session after `init/1` returns, so the parent is never called while it waits."
  @spec start_link(opts()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "Sends a follow-up prompt to the child. The parent has already counted it as running."
  @spec follow_up(pid(), String.t()) :: :ok
  def follow_up(runner, prompt) when is_pid(runner) and is_binary(prompt),
    do: GenServer.cast(runner, {:follow_up, prompt})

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
      first_prompt: Keyword.fetch!(opts, :prompt),
      manager: Keyword.get(opts, :session_manager, SessionManager),
      child: nil,
      session_id: nil,
      phase: :starting,
      stop_target: nil,
      last_error: nil
    }

    {:ok, state, {:continue, :start}}
  end

  @impl GenServer
  def handle_continue(:start, state) do
    case start_child(state) do
      {:ok, state} ->
        report(state, {:started, state.session_id, child_model(state)})
        {:noreply, send_prompt(state, state.first_prompt, 0)}

      {:error, message} ->
        report(state, {:settled, :failed, message})
        {:stop, :normal, state}
    end
  end

  @impl GenServer
  def handle_cast({:follow_up, prompt}, %{phase: :idle} = state),
    do: {:noreply, send_prompt(state, prompt, 0)}

  def handle_cast({:follow_up, _prompt}, state), do: {:noreply, state}

  # A message for a working child joins its current request; the request's end reports the answer.
  # A child that went idle before the runner saw it starts a new turn with the message instead.
  # That turn is now the request: the stale idle event is ignored and the new turn's end settles it.
  def handle_cast({:steer, prompt}, %{phase: {:awaiting, reminders, _seen?}} = state) do
    case safe_call(fn -> Session.send_prompt(state.child, prompt) end) do
      {:queued, :steering} ->
        {:noreply, state}

      :ok ->
        {:noreply, %{state | phase: {:awaiting, reminders, false}}}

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
    _ = safe_call(fn -> Session.stop_turn(state.child, target) end)
    {:noreply, state}
  end

  def handle_cast(:stop, %{phase: {:awaiting, _reminders, _seen?}} = state) do
    _ = safe_call(fn -> Session.abort(state.child) end)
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

  def handle_info({:DOWN, _ref, :process, child, _reason}, %{child: child} = state) do
    state =
      if busy?(state),
        do: settle(state, :failed, "The child agent's session ended unexpectedly."),
        else: state

    {:stop, :normal, %{state | child: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Child session ──────────────────────────────────────────────────────────

  @spec start_child(state()) :: {:ok, state()} | {:error, String.t()}
  defp start_child(state) do
    with {:ok, session_opts} <- child_session_opts(state),
         {:ok, %Handle{} = handle} <-
           SessionManager.start_background_subagent(state.manager, state.parent, state.task,
             session_opts: session_opts,
             model: Keyword.get(session_opts, :model_name),
             deliver_prompt: false,
             call: state.call,
             child_id: state.id
           ) do
      Process.monitor(handle.pid)
      follow_child(%{state | child: handle.pid, session_id: handle.session_id})
    else
      {:error, message} when is_binary(message) -> {:error, message}
      {:error, reason} -> {:error, "Could not start the child agent: #{inspect(reason)}"}
    end
  catch
    :exit, reason -> {:error, "Could not start the child agent: #{inspect(reason, limit: 5)}"}
  end

  @spec follow_child(state()) :: {:ok, state()} | {:error, String.t()}
  defp follow_child(state) do
    case safe_call(fn -> Session.subscribe(state.child, self(), [role: :viewer], 15_000) end) do
      :ok ->
        share_parent_trust(state)
        {:ok, state}

      _failed ->
        stop_child_session(state)
        {:error, "Could not follow the child agent's session."}
    end
  end

  @spec child_session_opts(state()) :: {:ok, keyword()} | {:error, String.t()}
  defp child_session_opts(state) do
    case SessionOptions.build(
           parent_session: state.parent,
           provider_opts: [tool_allowlist: AgentType.tool_allowlist(state.agent)]
         ) do
      # The child is named by its task, not by the instructions its first prompt wraps around it.
      {:ok, opts} ->
        {:ok, Keyword.put(opts, :conversation_title, state.task)}

      {:error, {:provider_resolution_failed, reason}} ->
        {:error, "Could not resolve the child agent's provider: #{reason}"}
    end
  end

  # The child acts with the parent's approvals.
  # Tools the user trusted for the parent's whole session are trusted for the child too.
  @spec share_parent_trust(state()) :: :ok
  defp share_parent_trust(state) do
    case safe_call(fn -> Session.list_tool_trust(state.parent) end) do
      %{} = trust -> Enum.each(trust, &trust_in_child(state.child, &1))
      _unavailable -> :ok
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

  @spec stop_child_session(state()) :: :ok
  defp stop_child_session(%{session_id: nil}), do: :ok

  defp stop_child_session(state) do
    _ = safe_call(fn -> SessionManager.stop_session(state.manager, state.session_id) end)
    :ok
  end

  # ── Requests ───────────────────────────────────────────────────────────────

  @spec send_prompt(state(), String.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp send_prompt(state, prompt, reminders, attempt \\ 0) do
    case safe_call(fn -> Session.send_prompt(state.child, prompt) end) do
      :ok ->
        %{state | phase: {:awaiting, reminders, false}, last_error: nil}

      {:queued, :steering} ->
        %{state | phase: {:awaiting, reminders, true}, last_error: nil}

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
    report(state, {:settled, outcome, text})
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
    case safe_call(fn -> Session.messages(state.child) end) do
      messages when is_list(messages) ->
        messages
        |> Enum.reverse()
        |> Enum.take_while(&(not user_message?(&1)))
        |> Enum.find_value(fallback, &assistant_text/1)

      _unavailable ->
        fallback
    end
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
