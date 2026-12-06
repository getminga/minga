defmodule MingaEditor.Agent.WorkspaceStatus do
  @moduledoc "Derives the chat and modeline status from the conversation being presented."

  alias MingaEditor.Agent.{PendingQuestion, Tasks, UIState}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow

  @type t :: AgentState.display_status() | :needs_you

  @spec active(EditorState.t()) :: t()
  def active(%EditorState{} = state), do: for_conversation(state, state.last_conversation)

  @doc "The conversation named by the focused surface, or the remembered conversation in ordinary editing."
  @spec modeline_id(EditorState.t()) :: Conversation.id() | nil
  def modeline_id(%EditorState{} = state) do
    case TaskReviewWorkflow.modeline_review(state) do
      {%{task: task}, _focus, _selection} -> task
      nil -> Conversations.focused_id(state) || state.last_conversation
    end
  end

  @spec for_conversation(EditorState.t(), Conversation.id() | nil) :: t()
  def for_conversation(%EditorState{} = state, id) do
    live = live_agent(state.shell_runtime.state)

    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: %UIState{chat_lifecycle: {:failed, _failure}}}} ->
        :needs_you

      {:ok, %Conversation{session: pid}} when not is_pid(pid) ->
        :idle

      {:ok, %Conversation{session: pid} = conversation} ->
        if state.last_conversation == id and Conversations.focused_id(state) == id and
             match?(%AgentState{session: ^pid}, live),
           do: live_status(live, conversation.ui),
           else: conversation.status

      :error ->
        :idle
    end
  end

  @doc "The task row bound to the named conversation, never the row of a replacement session."
  @spec entry(EditorState.t(), Conversation.id() | nil) :: Entry.t() | nil
  def entry(%EditorState{} = state, id) when is_binary(id) do
    with {:ok, %Conversation{session: session}} when is_pid(session) <-
           Conversations.fetch(state, id),
         {:ok, entry} <- Tasks.fetch(state.agent_connection.tasks, session, id) do
      entry
    else
      _unbound -> nil
    end
  end

  def entry(%EditorState{}, nil), do: nil

  @doc "Includes failed starts before a live task exists, so the drawer and modeline count the same attention without storing duplicate tasks."
  @spec tasks_for_drawer(EditorState.t()) :: Tasks.t()
  def tasks_for_drawer(
        %EditorState{agent_connection: %{tasks: tasks}, conversations: conversations} = state
      ) do
    Enum.reduce(conversations, tasks, fn
      {id, %Conversation{ui: %UIState{chat_lifecycle: {:failed, failure}}}}, projection ->
        if drawer_started_failure?(failure) or visible_entry?(entry(state, id)) do
          projection
        else
          Tasks.project_failed_conversation(projection, id, failure.headline, failure.message)
        end

      _other, projection ->
        projection
    end)
  end

  @doc "Counts only the drawer's visible attention rows, even when several conversations need attention at once."
  @spec needs_you_count(EditorState.t()) :: non_neg_integer()
  def needs_you_count(%EditorState{} = state) do
    state
    |> tasks_for_drawer()
    |> Tasks.tree()
    |> Enum.count(&attention_node?(state, &1))
  end

  @spec attention_node?(EditorState.t(), Tasks.node_t()) :: boolean()
  def attention_node?(state, %{item: %Entry{task_id: id, pid: pid}} = node) do
    Tasks.attention_node?(node) or
      match?(
        {:ok, %Conversation{session: ^pid, ui: %UIState{chat_lifecycle: {:failed, _}}}},
        Conversations.fetch(state, id)
      )
  end

  def attention_node?(_state, node), do: Tasks.attention_node?(node)

  @spec visible_entry?(Entry.t() | nil) :: boolean()
  defp visible_entry?(%Entry{} = entry), do: Entry.goal?(entry)
  defp visible_entry?(nil), do: false

  # A drawer-started task's row already owns its lifetime. A new task retires its old failed row.
  @spec drawer_started_failure?(MingaEditor.Agent.StartFailure.t()) :: boolean()
  defp drawer_started_failure?(%{remedy: {:retry, %{follow_up: {:prompt, _, id}}}}),
    do: is_reference(id)

  defp drawer_started_failure?(%{remedy: {:retry, %{follow_up: {:task_prompt, _, id, _, _}}}}),
    do: is_reference(id)

  defp drawer_started_failure?(_failure), do: false

  @spec working(EditorState.t()) :: [String.t()]
  def working(%EditorState{agent_connection: %{tasks: tasks}}) do
    for %{item: %Tasks.Entry{title: title} = entry} <- Tasks.tree(tasks),
        Tasks.Entry.state(entry) == :working,
        do: title || "a task"
  end

  @spec live_agent(term()) :: AgentState.t() | nil
  def live_agent(%TraditionalState{} = shell_state), do: TraditionalState.agent(shell_state)
  def live_agent(_shell_state), do: nil

  @spec live_status(AgentState.t() | nil, UIState.t() | nil) :: t()
  def live_status(_live, %UIState{chat_lifecycle: {:failed, _failure}}), do: :needs_you
  def live_status(%AgentState{pending_question: %PendingQuestion{}}, _ui), do: :needs_you
  def live_status(%AgentState{} = live, _ui), do: AgentState.display_status(live)
  def live_status(nil, _ui), do: :idle
end
