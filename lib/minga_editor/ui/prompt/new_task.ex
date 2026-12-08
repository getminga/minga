defmodule MingaEditor.UI.Prompt.NewTask do
  @moduledoc """
  The "New task ›" prompt, opened with `c` in the tasks drawer.

  The goal becomes the task's name and first prompt. The conversation opens
  beside source unless started from the Project Home action. Escape cancels
  and leaves the previous surface in place.

  The task runs on the model of the conversation in front when it has one, so a model picked there carries over; otherwise it runs on the configured default.
  """

  @behaviour MingaEditor.UI.Prompt.Handler

  alias MingaEditor.Agent.{TaskWorkflow, UIState}
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.State
  alias MingaEditor.State.Conversations
  alias MingaEditor.Agent.SelectionAttachment
  alias MingaEditor.Shell.Traditional.{Drawers, ModalWorkflow}
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.PromptUI

  @doc "Captures the selection before the tasks drawer leaves Visual mode."
  @spec context(State.t(), boolean()) :: map()
  def context(state, background \\ false) do
    workspace = state.workspace
    drawer = state.shell_runtime.state.drawers

    {offers, error} =
      case SelectionAttachment.capture(state) do
        {:ok, snapshot} -> {[{make_ref(), snapshot}], nil}
        {:error, :no_selection} -> {[], nil}
        {:error, :source_too_large} -> {[], "Selection exceeds 32 KiB"}
        {:error, :source_unavailable} -> {[], "Selection unavailable"}
      end

    %{
      opening: make_ref(),
      offers: offers,
      error: error,
      background: background,
      return:
        {workspace.windows.active, workspace.buffers.active, workspace.editing.mode,
         workspace.editing.mode_state, workspace.agent_ui.panel.input_focused,
         Drawers.top(drawer), drawer.focused?}
    }
  end

  @spec open(State.t(), map()) :: State.t()
  def open(state, context),
    do: PromptUI.open(state, __MODULE__, kind: :new_task, context: context)

  @doc "The current New Task opening, including when suspended under its child chooser."
  @spec origin(State.t()) :: {{:new_task, reference()}, list()} | nil
  def origin(%State{shell_runtime: %{state: %{modal: modal}}}) do
    case modal do
      {:prompt, %PromptPayload{prompt_ui: %{kind: :new_task, context: context}}} ->
        {{:new_task, context.opening}, context.offers}

      {:picker, %{return_prompt: %PromptPayload{prompt_ui: %{kind: :new_task, context: context}}}} ->
        {{:new_task, context.opening}, context.offers}

      _other ->
        nil
    end
  end

  @doc "Returns the original source buffer, only while the same pane still owns it."
  @spec source_buffer(State.t(), reference()) :: pid() | nil
  def source_buffer(
        %State{
          shell_runtime: %{
            state: %{
              modal:
                {:prompt,
                 %{
                   prompt_ui: %{
                     kind: :new_task,
                     context: %{opening: opening, return: {window, buffer, _, _, _, _, _}}
                   }
                 }}
            }
          },
          workspace: %{windows: %{active: window}, buffers: %{active: buffer}}
        },
        opening
      )
      when is_pid(buffer), do: buffer

  def source_buffer(_state, _opening), do: nil

  @spec attach(State.t(), reference(), MingaAgent.DraftAttachment.text_snapshot()) :: State.t()
  def attach(
        %State{
          shell_runtime: %{
            state: %{modal: {:prompt, %PromptPayload{prompt_ui: prompt} = payload}}
          }
        } = state,
        opening,
        snapshot
      ) do
    case PromptState.attach_task_context(prompt, opening, snapshot) do
      {:ok, next} ->
        ModalWorkflow.transition(state, {:prompt, PromptPayload.put_prompt_ui(payload, next)})

      {:error, :context_limit} ->
        NoticeWorkflow.publish(state, "Context exceeds the snapshot limit.")

      {:error, :stale_opening} ->
        state
    end
  end

  def attach(state, _, _), do: state

  @spec remove(State.t(), reference(), reference()) :: State.t()
  def remove(
        %State{
          shell_runtime: %{
            state: %{modal: {:prompt, %PromptPayload{prompt_ui: prompt} = payload}}
          }
        } = state,
        opening,
        occurrence
      ) do
    next = PromptState.remove_task_context(prompt, opening, occurrence)
    ModalWorkflow.transition(state, {:prompt, PromptPayload.put_prompt_ui(payload, next)})
  end

  def remove(state, _, _), do: state

  @impl true
  @spec on_cancel(State.t(), map() | nil) :: State.t()
  def on_cancel(state, %{background: false, return: return}),
    do: TasksDrawerWorkflow.cancel_new_task(state, return)

  def on_cancel(state, _context), do: state

  @impl true
  @spec label() :: String.t()
  def label, do: title() <> " › "

  @doc "The prompt's name, which the modeline shows while the goal owns the keyboard."
  @spec title() :: String.t()
  def title, do: "New background agent"

  @impl true
  @spec on_submit(String.t(), State.t()) :: State.t()
  def on_submit(text, state), do: on_submit(text, state, nil)

  @impl true
  @spec on_submit(String.t(), State.t(), map() | nil) :: State.t()
  def on_submit(text, state, context) do
    case String.trim(text) do
      "" ->
        NoticeWorkflow.publish(state, "An agent needs a goal: type what Minga should do")

      _nonblank ->
        goal = text

        attachments =
          if context, do: Enum.map(Map.get(context, :offers, []), &elem(&1, 1)), else: []

        {state, row, conversation} =
          TaskWorkflow.admit(state, goal,
            model: UIState.model_selection(state.workspace.agent_ui),
            attachments: attachments
          )

        state = state |> TasksDrawerWorkflow.select_row(row) |> TasksDrawerWorkflow.close()

        if match?(%{background: true}, context),
          do: state,
          else: Conversations.open_in_split(state, conversation)
    end
  end
end
