defmodule MingaEditor.RenderModel.UI.SubagentPeekBuilder do
  @moduledoc "Captures task-tree facts at the Editor boundary and places the two panes at render time."

  alias Minga.Design.Tokens
  alias Minga.RenderModel.UI.SubagentPeek
  alias MingaEditor.Agent.MarkdownHighlight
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
  alias MingaEditor.UI.Picker.ThinkingLevelSource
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
         {parent, peek} <- windows_for(windows, task_id),
         {:ok, %Window{content: {:agent_chat, _conversation_id}}} <-
           Windows.fetch(windows, parent) do
      subagents = Tasks.subagents(connection.tasks, entry)
      steps = steps(entry, subagents)

      if steps == [] and subagents == [] do
        {nil, nil}
      else
        capture_peek(state, entry, subagents, steps, parent, peek)
      end
    else
      _not_visible -> {nil, nil}
    end
  end

  def capture(%State{}), do: {nil, nil}

  @spec capture_peek(
          State.t(),
          Entry.t(),
          [Subagent.t()],
          [SubagentPeek.step()],
          Window.id(),
          Window.t() | nil
        ) :: {SubagentPeek.t(), TranscriptProjection.t() | nil}
  defp capture_peek(state, entry, subagents, steps, parent, peek) do
    {pane, details, source} =
      pane_for(
        peek,
        state.workspace.windows.active,
        {entry, subagents},
        state.agent_connection,
        TaskWorkflow.task_time(state),
        state.appearance.theme.syntax
      )

    {%SubagentPeek{parent_window_id: parent, steps: steps, pane: pane, details: details}, source}
  end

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
      _unplaced -> %{model | pane: nil, details: nil}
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
      {_id, %Window{content: {:subagent_peek, {parent, {^task_id, _}}}} = peek} -> {parent, peek}
      _other -> nil
    end)
  end

  @spec pane_for(
          Window.t() | nil,
          Window.id(),
          {Entry.t(), [Subagent.t()]},
          State.AgentConnection.t(),
          integer(),
          map()
        ) ::
          {SubagentPeek.pane() | nil, SubagentPeek.details() | nil,
           TranscriptProjection.t() | nil}
  defp pane_for(
         %Window{id: id, content: {:subagent_peek, {_, {_, key} = identity}}},
         active,
         {entry, subagents},
         connection,
         now,
         syntax
       ) do
    siblings = Subagent.siblings(subagents, key)

    case Enum.find_index(siblings, &(&1.id == key)) do
      nil ->
        {nil, nil, nil}

      index ->
        selected = Enum.at(siblings, index)

        {prompt, cursor, sending?, notice} =
          Composer.presentation(connection.peek_composer, identity)

        {source, brief_open?} = child_source(connection.peek_session, identity)
        mixed_hosts? = Enum.any?(subagents, &is_binary(&1.host))
        token = Subagent.action_token(identity)
        full_brief = selected.kickoff || selected.brief

        {%{
           window_id: id,
           token: token,
           parent: Entry.title(entry),
           title: SubagentPeek.task_summary(selected.brief),
           state: selected.state,
           elapsed: format_elapsed(selected, mixed_hosts?, now),
           siblings:
             Enum.map(siblings, fn sibling ->
               sibling_token = Subagent.action_token({entry.task_id, sibling.id})
               {sibling_token, SubagentPeek.task_summary(sibling.brief), sibling.state}
             end),
           index: index + 1,
           brief: full_brief,
           brief_open?: brief_open?,
           result: selected.result,
           prompt: prompt,
           cursor: cursor,
           focused?: active == id,
           editing?: active == id and connection.peek_composer.focused == {id, identity},
           sending?: sending?,
           notice: notice
         }, build_details(id, token, selected, entry, full_brief, syntax), source}
    end
  end

  defp pane_for(nil, _active, _entry, _connection, _now, _syntax), do: {nil, nil, nil}

  @spec build_details(
          Window.id(),
          String.t(),
          Subagent.t(),
          Entry.t(),
          String.t(),
          map()
        ) :: SubagentPeek.details()
  defp build_details(window_id, token, selected, parent_entry, full_brief, syntax) do
    {model, model_source} = model_provenance(selected, parent_entry)
    {thinking_level, thinking_source} = thinking_provenance(selected, parent_entry)
    ordered_brief = SubagentPeek.order_brief_assignment_first(full_brief, selected.brief)
    blocks = MarkdownHighlight.render_blocks(ordered_brief, syntax, 0)

    %{
      window_id: window_id,
      token: token,
      assignment: full_task_assignment(selected.brief, full_brief),
      model: model,
      model_source: model_source,
      thinking_level: thinking_level,
      thinking_source: thinking_source,
      brief_blocks: blocks
    }
  end

  @spec full_task_assignment(String.t(), String.t()) :: String.t()
  defp full_task_assignment(raw_task, full_brief) do
    case String.trim(raw_task) do
      "" -> SubagentPeek.extract_assignment(full_brief)
      trimmed -> trimmed
    end
  end

  @spec model_provenance(Subagent.t(), Entry.t()) :: {String.t(), SubagentPeek.setting_source()}
  defp model_provenance(%Subagent{model: model}, _parent)
       when not is_binary(model) or model == "" or model == "unknown",
       do: {"", :unavailable}

  # v155 requires non-empty model values to use :inherited or :explicit.
  # When the parent model is nil it cannot be the source, so only a non-nil match marks :inherited.
  defp model_provenance(%Subagent{model: model}, %Entry{} = parent) do
    parent_model = parent.connection_model || parent.model
    source = if is_binary(parent_model) and model == parent_model, do: :inherited, else: :explicit
    {model, source}
  end

  @spec thinking_provenance(Subagent.t(), Entry.t()) ::
          {String.t(), SubagentPeek.setting_source()}
  defp thinking_provenance(%Subagent{thinking_options: []}, _parent), do: {"", :unsupported}

  defp thinking_provenance(%Subagent{thinking_level: level}, _parent)
       when not is_binary(level) or level == "",
       do: {"", :unavailable}

  defp thinking_provenance(%Subagent{thinking_level: level}, %Entry{} = parent) do
    label = ThinkingLevelSource.display_name(level)

    source =
      if is_binary(parent.thinking_level) and level == parent.thinking_level,
        do: :inherited,
        else: :explicit

    {label, source}
  end

  @spec child_source(ChildSession.t() | nil, Subagent.identity()) ::
          {TranscriptProjection.t() | nil, boolean()}
  defp child_source(%ChildSession{identity: identity} = child, identity),
    do: {child.transcript, child.brief_open?}

  defp child_source(_reader, _identity), do: {nil, false}

  # A call includes queued children and children that never acquired a session. Only attached children are targets.
  @spec steps(Entry.t(), [Subagent.t()]) :: [SubagentPeek.step()]
  defp steps(entry, subagents) do
    admitted = Enum.group_by(Map.values(entry.child_activity), & &1.call)
    attached = Enum.group_by(subagents, & &1.call)

    for {call, id} <- Enum.sort_by(entry.task_calls, &elem(&1, 1)),
        requests = Map.get(admitted, call, []),
        targets = Map.get(attached, call, []),
        requests != [] or targets != [] do
      token =
        case targets do
          [first | _] -> Subagent.action_token({entry.task_id, first.id})
          [] -> ""
        end

      {label, states} = step_activity(requests, targets)
      {id, token, label, report(states)}
    end
  end

  @spec step_activity([map()], [Subagent.t()]) :: {String.t(), [Subagent.state(), ...]}
  defp step_activity([], [_ | _] = targets),
    do: {step_label(targets, & &1.brief), Enum.map(targets, & &1.state)}

  defp step_activity([_ | _] = requests, _targets),
    do: {step_label(requests, & &1.task), Enum.map(requests, &Subagent.request_state(&1.status))}

  @spec step_label([member, ...], (member -> String.t())) :: String.t() when member: var
  defp step_label([member], brief), do: SubagentPeek.task_summary(brief.(member))
  defp step_label(members, _brief), do: "#{length(members)} subagents"

  @spec report([Subagent.state(), ...]) :: String.t()
  defp report([state]), do: Tokens.state_word(state)

  defp report(states) do
    counts = Enum.frequencies(states)
    working = Map.get(counts, :working, 0)
    failed = Map.get(counts, :failed, 0)
    stopped = Map.get(counts, :stopped, 0)
    done = Map.get(counts, :done, 0)

    state =
      cond do
        working > 0 -> :working
        failed > 0 -> :failed
        stopped > 0 -> :stopped
        true -> :done
      end

    details =
      ["#{done} of #{length(states)} reports in"] ++
        if(failed > 0, do: ["#{failed} failed"], else: []) ++
        if(stopped > 0, do: ["#{stopped} stopped"], else: [])

    Enum.join([Tokens.state_word(state) | details], " · ")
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
