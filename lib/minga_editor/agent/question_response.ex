defmodule MingaEditor.Agent.QuestionResponse do
  @moduledoc "Submits a response to the displayed Session without blocking the editor."

  alias MingaAgent.{Question, Session}
  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.Commands.Agent, as: Commands
  alias MingaEditor.FocusOwner
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Conversations
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State

  @type authority :: pid() | SessionClient.Attachment.t() | nil

  @doc "Whether the active Session's composer is waiting on a question."
  @spec waiting?(State.t()) :: boolean()
  def waiting?(state), do: match?(%PendingQuestion{}, pending(state))

  @doc "Samples the editor's monotonic millisecond clock for question arrival guards."
  @spec monotonic_now(State.t()) :: integer()
  def monotonic_now(%State{agent_connection: %{monotonic_clock: nil}}),
    do: System.monotonic_time(:millisecond)

  def monotonic_now(%State{agent_connection: %{monotonic_clock: clock}}), do: clock.()

  @doc "The current question owns keys only in its focused conversation, never the source file or composer."
  @spec focused(State.t()) :: PendingQuestion.t() | nil
  def focused(
        %State{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} =
          state
      ) do
    if match?(%{surface: :agent, responder: :editor_view}, FocusOwner.derive(state)) and
         not Minga.Editing.owns_next_key?(state) and
         not MingaEditor.Input.CUA.TUISpaceLeader.pending?(state) do
      pending(state)
    end
  end

  def focused(%State{}), do: nil

  @doc "Focuses the displayed question in its conversation instead of opening another prompt."
  @spec focus(State.t()) :: State.t()
  def focus(state) do
    case pending(state) do
      %PendingQuestion{} = question -> focus_window(state, question)
      nil -> NoticeWorkflow.publish(state, "No Agent question is waiting.")
    end
  end

  @doc "Applies a click only to the exact offer and step it was shown for."
  @spec action(
          State.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def action(state, offer, step, code, index) do
    case pending(state) do
      %PendingQuestion{offer: ^offer, step: ^step, submitting: false} = question ->
        state = focus_window(state, question)

        case focused(state) do
          %PendingQuestion{offer: ^offer, step: ^step} = current ->
            apply_transition(state, PendingQuestion.action(current, code, index))

          _stale ->
            state
        end

      _stale ->
        state
    end
  end

  @doc "Routes a card's pure transition back to its owned editor state."
  @spec apply_transition(State.t(), PendingQuestion.transition()) :: State.t()
  def apply_transition(state, {:stay, question}), do: install(state, question)

  def apply_transition(state, {:later, question}),
    do: state |> install(question) |> Commands.scope_focus_input()

  def apply_transition(state, {:submit, question, response}) do
    SessionsSidebarWorkflow.guard_read_only_peek(state, fn state ->
      state |> install(question) |> submit(question, response)
    end)
  end

  @spec pending(State.t()) :: PendingQuestion.t() | nil
  defp pending(%State{shell_runtime: %{state: %TraditionalState{} = shell}} = state) do
    session = Conversations.session(state)

    case TraditionalState.agent(shell).pending_question do
      %PendingQuestion{session: ^session} = question -> question
      _other -> nil
    end
  end

  defp pending(_state), do: nil

  @spec focus_window(State.t(), PendingQuestion.t()) :: State.t()
  defp focus_window(state, %PendingQuestion{session: session}) do
    id = state.last_conversation

    case Enum.find_value(state.workspace.windows.map, fn
           {window, %{content: {:agent_chat, ^id}}} when is_binary(id) -> window
           _other -> nil
         end) do
      nil ->
        state

      window ->
        if Conversations.session(state) == session do
          state
          |> MingaEditor.WindowFocus.focus(window)
          |> Commands.scope_unfocus_input()
        else
          state
        end
    end
  end

  @spec install(State.t(), PendingQuestion.t()) :: State.t()
  defp install(state, question) do
    agent = TraditionalState.agent(state.shell_runtime.state)
    Workflow.install_agent_state(state, AgentState.update_question(agent, question))
  end

  @doc "Schedules a response against the exact question and current driver attachment."
  @spec submit(State.t(), PendingQuestion.t(), Question.response()) :: State.t()
  def submit(%State{effect_scheduler: nil} = state, pending, _response),
    do: failed(state, pending.offer, :scheduler_unavailable)

  def submit(state, %{session: session} = pending, response) when node(session) != node() do
    driver = SessionClient.driver(state, session)

    MingaEditor.Remote.Operation.session(
      state,
      session,
      __MODULE__,
      pending.offer,
      fn ->
        respond(pending, response, driver)
      end,
      key: {:question, session, pending.offer}
    )
  end

  def submit(%State{effect_scheduler: scheduler} = state, pending, response) do
    editor = self()
    driver = driver(state, pending.session, editor)
    supervisor = EffectScheduler.task_supervisor(scheduler)

    case Task.Supervisor.start_child(supervisor, fn ->
           send_response(editor, pending, response, driver)
         end) do
      {:ok, _worker} -> state
      {:error, _reason} -> failed(state, pending.offer, :scheduler_unavailable)
    end
  catch
    :exit, _reason -> failed(state, pending.offer, :scheduler_unavailable)
  end

  @spec remote_result(State.t(), pos_integer(), term()) :: State.t()
  def remote_result(state, _, :ok), do: state
  def remote_result(state, offer, {:error, reason}), do: failed(state, offer, reason)

  @doc "Reports submission failure only in the workspace that still shows the question."
  @spec failed(State.t(), pos_integer(), term()) :: State.t()
  def failed(state, offer, reason) do
    case TraditionalState.agent(state.shell_runtime.state).pending_question do
      %PendingQuestion{offer: ^offer} = question ->
        state
        |> install(PendingQuestion.retry(question))
        |> NoticeWorkflow.publish(message(reason))

      _changed ->
        state
    end
  end

  @spec driver(State.t(), pid(), pid()) :: authority()
  defp driver(%State{agent_connection: %{agent_ingest: ingest}}, session, _editor)
       when node(session) == node() and is_pid(ingest),
       do: ingest

  defp driver(state, session, _editor) when node(session) != node(),
    do: SessionClient.driver(state, session)

  defp driver(_state, _session, editor), do: editor

  @spec send_response(pid(), PendingQuestion.t(), Question.response(), authority()) :: :ok
  defp send_response(editor, pending, response, driver) do
    case respond(pending, response, driver) do
      :ok ->
        :ok

      {:error, reason} ->
        send(editor, {:agent_question_response_failed, pending.offer, reason})
        :ok
    end
  end

  @spec respond(PendingQuestion.t(), Question.response(), authority()) :: :ok | {:error, term()}
  defp respond(%PendingQuestion{session: session, target: target}, response, driver)
       when node(session) == node() and is_pid(driver) do
    Session.respond_to_question_as(session, driver, target, response)
  catch
    :exit, _reason -> {:error, :session_unavailable}
  end

  defp respond(%PendingQuestion{target: target}, response, driver),
    do: SessionClient.drive(driver, {:question, target, response})

  @spec message(term()) :: String.t()
  defp message(:invalid_answer), do: "Enter an answer or choose Don't answer."
  defp message(:not_driver), do: "Only the session driver can answer this question."
  defp message(:question_not_found), do: "That Agent question is no longer available."
  defp message(_reason), do: "Could not answer the Agent question. Try again."
end
