defmodule MingaEditor.Agent.WorkspaceStatus do
  @moduledoc "Derives the chat and session-wide modeline status from all active conversations."

  alias Minga.Design.Tokens
  alias MingaEditor.Agent.{Activity, PendingQuestion, Tasks, UIState}
  alias MingaEditor.Agent.Tasks.{Entry, Starting}
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}

  @type t :: AgentState.display_status() | :needs_you

  @type working_agent :: %{
          id: Conversation.id() | nil,
          title: String.t(),
          file: String.t() | nil,
          focused?: boolean()
        }

  @type session_summary :: %{
          needs_you_count: non_neg_integer(),
          working_count: non_neg_integer(),
          working_agents: [working_agent()],
          failed_count: non_neg_integer(),
          waiting_count: non_neg_integer(),
          focused_id: Conversation.id() | nil,
          focused_title: String.t() | nil
        }

  @spec active(EditorState.t()) :: t()
  def active(%EditorState{} = state), do: for_conversation(state, state.last_conversation)

  @doc "The conversation named by the focused surface, the remembered conversation, or the sole working top-level agent."
  @spec modeline_id(EditorState.t()) :: Conversation.id() | nil
  def modeline_id(%EditorState{} = state) do
    case TaskReviewWorkflow.modeline_review(state) do
      {%{task: task}, _focus, _selection} ->
        task

      nil ->
        Conversations.focused_id(state) || remembered_or_sole_working_id(state)
    end
  end

  @doc "True when `id` is currently the sole working conversation presented for direct opening from the modeline."
  @spec presented_conversation?(EditorState.t(), Conversation.id()) :: boolean()
  def presented_conversation?(%EditorState{} = state, id) when is_binary(id) do
    not is_binary(Conversations.focused_id(state)) and sole_working_id(state) == id
  end

  @doc "Aggregates top-level conversation states across the entire session (excluding child subagents)."
  @spec session_summary(EditorState.t()) :: session_summary()
  def session_summary(%EditorState{} = state) do
    focused_id = Conversations.focused_id(state)
    nodes = state |> tasks_for_drawer() |> Tasks.tree()

    {working_rev, failed_count, waiting_count} =
      Enum.reduce(nodes, {[], 0, 0}, &accumulate_top_level_node(&1, &2, state, focused_id))

    tracked_ids =
      for %{item: %Entry{task_id: id}} <- nodes,
          is_binary(id),
          into: MapSet.new(),
          do: id

    working_agents =
      working_rev
      |> Enum.reverse()
      |> append_untracked_working_conversations(tracked_ids, state, focused_id)

    %{
      needs_you_count: needs_you_count(state),
      working_count: length(working_agents),
      working_agents: working_agents,
      failed_count: failed_count,
      waiting_count: waiting_count,
      focused_id: focused_id,
      focused_title: focused_title(state, focused_id)
    }
  end

  @doc "Returns the display title for the currently focused conversation, or nil when no conversation is focused."
  @spec focused_title(EditorState.t()) :: String.t() | nil
  def focused_title(%EditorState{} = state),
    do: focused_title(state, Conversations.focused_id(state))

  @spec focused_title(EditorState.t(), Conversation.id() | nil) :: String.t() | nil
  defp focused_title(_state, nil), do: nil

  defp focused_title(%EditorState{} = state, id) when is_binary(id) do
    conversation_title(state, id) || "New agent"
  end

  @spec conversation_title(EditorState.t(), Conversation.id() | nil) :: String.t() | nil
  defp conversation_title(_state, nil), do: nil

  defp conversation_title(%EditorState{} = state, id) when is_binary(id) do
    case entry(state, id) do
      %Entry{title: title} when is_binary(title) and title != "" ->
        title

      _other ->
        fallback_conversation_title(state, id)
    end
  end

  @spec fallback_conversation_title(EditorState.t(), Conversation.id()) :: String.t() | nil
  defp fallback_conversation_title(state, id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{remote_session: %{session_id: session, server_name: server}}} ->
        "#{session} · #{server}"

      {:ok,
       %Conversation{
         ui: %UIState{
           chat_lifecycle: {:failed, %{remedy: {:retry, %{follow_up: follow_up}}}}
         }
       }} ->
        follow_up_goal(follow_up)

      _other ->
        nil
    end
  end

  @spec follow_up_goal(term()) :: String.t() | nil
  defp follow_up_goal({:prompt, goal, _}) when is_binary(goal) and goal != "", do: goal
  defp follow_up_goal({:task_prompt, goal, _, _, _}) when is_binary(goal) and goal != "", do: goal
  defp follow_up_goal(_other), do: nil

  @spec remembered_or_sole_working_id(EditorState.t()) :: Conversation.id() | nil
  defp remembered_or_sole_working_id(%EditorState{last_conversation: id})
       when is_binary(id),
       do: id

  defp remembered_or_sole_working_id(%EditorState{} = state), do: sole_working_id(state)

  @spec sole_working_id(EditorState.t()) :: Conversation.id() | nil
  defp sole_working_id(%EditorState{} = state) do
    case session_summary(state).working_agents do
      [%{id: id}] when is_binary(id) -> id
      _other -> nil
    end
  end

  @spec accumulate_top_level_node(
          Tasks.node_t(),
          {[working_agent()], non_neg_integer(), non_neg_integer()},
          EditorState.t(),
          Conversation.id() | nil
        ) :: {[working_agent()], non_neg_integer(), non_neg_integer()}
  defp accumulate_top_level_node(
         %{depth: 0, item: %Entry{task_id: id} = entry} = node,
         {working, failed, waiting},
         state,
         focused_id
       ) do
    case Entry.state(entry) do
      :working ->
        agent = %{
          id: id,
          title: entry.title || conversation_title(state, id) || "Agent",
          file: entry_current_file(entry, id) || conversation_current_file(state, id),
          focused?: is_binary(id) and id == focused_id
        }

        {[agent | working], failed, waiting}

      :failed ->
        if attention_node?(state, node),
          do: {working, failed, waiting},
          else: {working, failed + 1, waiting}

      :waiting ->
        {working, failed, waiting + 1}

      _other ->
        {working, failed, waiting}
    end
  end

  defp accumulate_top_level_node(
         %{depth: 0, item: %Starting{} = start},
         {working, failed, waiting},
         _state,
         _focused_id
       ) do
    if Starting.state(start) == :working do
      agent = %{id: nil, title: start.title, file: nil, focused?: false}
      {[agent | working], failed, waiting}
    else
      {working, failed, waiting}
    end
  end

  defp accumulate_top_level_node(_node, acc, _state, _focused_id), do: acc

  @spec append_untracked_working_conversations(
          [working_agent()],
          MapSet.t(Conversation.id()),
          EditorState.t(),
          Conversation.id() | nil
        ) :: [working_agent()]
  defp append_untracked_working_conversations(
         working_agents,
         tracked_ids,
         %EditorState{conversations: conversations} = state,
         focused_id
       ) do
    extras =
      for {id, %Conversation{ui: ui}} <- conversations,
          not MapSet.member?(tracked_ids, id),
          Tokens.agent_status_state(for_conversation(state, id)) == :working do
        %{
          id: id,
          title: conversation_title(state, id) || "Agent",
          file: ui_current_file(ui, id),
          focused?: id == focused_id
        }
      end

    working_agents ++ extras
  end

  @spec entry_current_file(Entry.t(), Conversation.id() | nil) :: String.t() | nil
  defp entry_current_file(%Entry{activity: activity}, id) do
    case Activity.current_file(activity, Activity.task_author(id)) do
      {_identity, path} -> Path.basename(path)
      nil -> nil
    end
  end

  @spec conversation_current_file(EditorState.t(), Conversation.id() | nil) :: String.t() | nil
  defp conversation_current_file(%EditorState{} = state, id) when is_binary(id) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{ui: ui}} -> ui_current_file(ui, id)
      :error -> nil
    end
  end

  defp conversation_current_file(_state, _id), do: nil

  @spec ui_current_file(UIState.t() | nil, Conversation.id() | nil) :: String.t() | nil
  defp ui_current_file(%UIState{activity: activity}, id) do
    case Activity.current_file(activity, Activity.task_author(id)) do
      {_identity, path} -> Path.basename(path)
      nil -> nil
    end
  end

  defp ui_current_file(nil, _id), do: nil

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

  @doc "Returns the workspace's active project root, consulting `project_server` when the tab's `file_tree` has none."
  @spec active_project_root(EditorState.t()) :: String.t() | nil
  def active_project_root(%EditorState{workspace: %SessionState{} = workspace} = state) do
    case SessionState.project_root(workspace) do
      root when is_binary(root) and root != "" -> root
      _nil_or_empty -> project_server_root(state)
    end
  end

  def active_project_root(_state), do: nil

  @spec project_server_root(EditorState.t()) :: String.t() | nil
  defp project_server_root(%EditorState{interaction: %{project_server: nil}}), do: nil

  defp project_server_root(%EditorState{interaction: %{project_server: server}}) do
    Minga.Project.root(server)
  catch
    :exit, _reason -> nil
  end

  @spec live_status(AgentState.t() | nil, UIState.t() | nil) :: t()
  def live_status(_live, %UIState{chat_lifecycle: {:failed, _failure}}), do: :needs_you
  def live_status(%AgentState{pending_question: %PendingQuestion{}}, _ui), do: :needs_you
  def live_status(%AgentState{} = live, _ui), do: AgentState.display_status(live)
  def live_status(nil, _ui), do: :idle
end
