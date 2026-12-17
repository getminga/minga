defmodule MingaEditor.RenderModel.UI.SubagentPeekBuilder do
  @moduledoc "Captures task-tree facts at the Editor boundary and places the two panes at render time."

  alias Minga.RenderModel.UI.SubagentPeek
  alias MingaEditor.Agent.SubagentPeekComposer, as: Composer
  alias MingaEditor.Agent.SubagentPeekSession, as: ChildSession
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.{Entry, Subagent}
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.State
  alias MingaEditor.RenderModel.UI.AgentChatResident
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @doc "Captures the displayed parent's exact activation list and any focused peek."
  @spec capture(State.t()) :: {SubagentPeek.t() | nil, TranscriptProjection.t() | nil}
  def capture(
        %State{workspace: %{agent_ui: %{chat_lifecycle: {:conversation, pid}} = ui}} = state
      ) do
    windows = state.workspace.windows
    connection = state.agent_connection

    with task_id when is_binary(task_id) <- UIState.task_id(ui),
         {:ok, %Entry{} = entry} <- Tasks.fetch(connection.tasks, pid, task_id),
         [_ | _] = subagents <- Tasks.subagents(connection.tasks, entry),
         {parent, peek} <- windows_for(windows, task_id),
         {:ok, %Window{content: {:agent_chat, _conversation_id}}} <-
           Windows.fetch(windows, parent) do
      {pane, source} =
        pane_for(
          peek,
          windows.active,
          {entry, subagents},
          connection,
          TaskWorkflow.task_time(state)
        )

      model = %SubagentPeek{
        parent_window_id: parent,
        steps: steps(entry.task_id, subagents),
        pane: pane
      }

      {model, source}
    else
      _not_visible -> {nil, nil}
    end
  end

  def capture(%State{}), do: {nil, nil}

  @doc "Places parent and child using the existing window tree's pane rectangles."
  @spec build(Context.t()) :: SubagentPeek.t()
  def build(%Context{workspace: %{subagent_peek: %SubagentPeek{pane: nil} = model}}), do: model

  def build(%Context{
        workspace: %{subagent_peek: %SubagentPeek{} = model} = workspace,
        layout: layout
      }) do
    with %{content: parent_rect} <- Map.get(layout.window_layouts, model.parent_window_id),
         %{content: peek_rect} <- Map.get(layout.window_layouts, model.pane.window_id) do
      %{
        model
        | parent_rect: parent_rect,
          peek_rect: peek_rect,
          transcript: resident_transcript(workspace.peek_transcript)
      }
    else
      _unplaced -> %{model | pane: nil}
    end
  end

  def build(%Context{}), do: %SubagentPeek{}

  @spec resident_transcript(AgentChatResident.t() | nil) :: SubagentPeek.transcript()
  defp resident_transcript(%AgentChatResident{} = resident) do
    {messages, truncated?} = AgentChatResident.resident_messages(resident)
    {resident.epoch, messages, truncated?}
  end

  defp resident_transcript(nil), do: nil

  @spec windows_for(Windows.t(), String.t()) :: {Window.id(), Window.t() | nil}
  defp windows_for(windows, task_id) do
    Enum.find_value(windows.map, {windows.active, nil}, fn
      {_id, %Window{content: {:subagent_peek, {parent, {^task_id, _, _}}}} = peek} ->
        {parent, peek}

      _other ->
        nil
    end)
  end

  @spec pane_for(
          Window.t() | nil,
          Window.id(),
          {Entry.t(), [Subagent.t()]},
          State.AgentConnection.t(),
          integer()
        ) ::
          {SubagentPeek.pane() | nil, TranscriptProjection.t() | nil}
  defp pane_for(
         %Window{id: id, content: {:subagent_peek, {_, {_, key, pid} = identity}}},
         active,
         {entry, subagents},
         connection,
         now
       ) do
    siblings = Subagent.siblings(subagents, {key, pid})

    case Enum.find_index(siblings, &match?(%Subagent{id: ^key, pid: ^pid}, &1)) do
      nil ->
        {nil, nil}

      index ->
        selected = Enum.at(siblings, index)

        {prompt, cursor, sending?, notice} =
          Composer.presentation(connection.peek_composer, identity)

        {source, brief_open?} = child_source(connection.peek_session, identity)
        mixed_hosts? = Enum.any?(subagents, &is_binary(&1.host))

        {%{
           window_id: id,
           token: Subagent.action_token(identity),
           parent: Entry.title(entry),
           title: selected.title,
           state: selected.state,
           elapsed: format_elapsed(selected, mixed_hosts?, now),
           siblings:
             Enum.map(siblings, fn sibling ->
               token = Subagent.action_token(Subagent.identity(entry.task_id, sibling))
               {token, sibling.title, sibling.state}
             end),
           index: index + 1,
           brief: selected.brief,
           brief_open?: brief_open?,
           result: selected.result,
           prompt: prompt,
           cursor: cursor,
           focused?: active == id,
           editing?: active == id and connection.peek_composer.focused == {id, identity},
           sending?: sending?,
           notice: notice
         }, source}
    end
  end

  defp pane_for(nil, _active, _entry, _connection, _now), do: {nil, nil}

  @spec child_source(ChildSession.t() | nil, Subagent.identity()) ::
          {TranscriptProjection.t() | nil, boolean()}
  defp child_source(%ChildSession{identity: identity} = child, identity),
    do: {child.transcript, child.brief_open?}

  defp child_source(_reader, _identity), do: {nil, false}

  # One step per `task` call, on the transcript row the call drew; it opens the call's first child.
  @spec steps(String.t(), [Subagent.t()]) :: [SubagentPeek.step()]
  defp steps(task, subagents) do
    for [%Subagent{entry_id: id} = first | _] = siblings <- Subagent.calls(subagents),
        is_integer(id),
        do:
          {id, Subagent.action_token(Subagent.identity(task, first)), started(siblings),
           report(siblings)}
  end

  @spec started([Subagent.t(), ...]) :: String.t()
  defp started([%Subagent{title: title}]), do: "Started #{title}"
  defp started(siblings), do: "Started #{length(siblings)} subagents"

  @spec report([Subagent.t(), ...]) :: String.t()
  defp report(siblings) do
    case Subagent.reports(siblings) do
      {0, _started} -> ""
      {received, started} -> "#{received} of #{started} reports in"
    end
  end

  @spec format_elapsed(Subagent.t(), boolean(), integer()) :: String.t()
  defp format_elapsed(%Subagent{host: host} = child, _mixed_hosts?, now) when is_binary(host),
    do: "#{elapsed(child, now)} · #{host}"

  defp format_elapsed(child, true, now), do: "#{elapsed(child, now)} · local"
  defp format_elapsed(child, false, now), do: elapsed(child, now)

  @spec elapsed(Subagent.t(), integer()) :: String.t()
  defp elapsed(child, now) do
    ending = if child.state == :working, do: now, else: child.changed_at
    seconds = div(max(ending - child.started_at, 0), 1_000)
    if seconds < 60, do: "#{seconds}s", else: "#{div(seconds, 60)}m"
  end
end
