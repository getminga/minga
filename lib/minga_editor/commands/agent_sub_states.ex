defmodule MingaEditor.Commands.AgentSubStates do
  @moduledoc """
  Agent sub-state command handlers: search, mention completion, diff review, tool approval.

  These handle key input within transient sub-states of the agent scope.
  Extracted from `Commands.Agent` to reduce module size.
  """

  alias MingaEditor.Agent.PendingApproval
  alias MingaAgent.FileMention
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.SlashModelCompletion
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias Minga.Buffer
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState

  import Bitwise

  @type state :: EditorState.t()

  @doc "Starts search mode in the chat."
  @spec start_search(state()) :: state()
  def start_search(state) do
    scroll = state.workspace.agent_ui.panel.scroll.offset
    update_agent_ui(state, &UIState.start_search(&1, scroll))
  end

  @doc "Jumps to the next search match."
  @spec next_match(state()) :: state()
  def next_match(state) do
    if state.workspace.agent_ui.panel.search.input_active do
      state
    else
      state = update_agent_ui(state, &UIState.next_search_match/1)
      scroll_to_current_match(state)
    end
  end

  @doc "Jumps to the previous search match."
  @spec prev_match(state()) :: state()
  def prev_match(state) do
    if state.workspace.agent_ui.panel.search.input_active do
      state
    else
      state = update_agent_ui(state, &UIState.prev_search_match/1)
      scroll_to_current_match(state)
    end
  end

  # ── Mention completion handling ────────────────────────────────────────────

  @doc "Handles a key during active mention completion."
  @spec handle_mention_key(state(), non_neg_integer(), non_neg_integer()) :: state()
  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{
              panel: %{mention_completion: %{model_lookup: _, candidates: [_ | _]} = comp}
            }
          }
        } = state,
        9,
        0
      ),
      do: accept_model_completion(state, comp, false)

  def handle_mention_key(state, cp, 0) when cp in [57_352, 0xF700, 0x415B1B],
    do:
      update_panel(state, fn p ->
        %{p | mention_completion: FileMention.select_prev(p.mention_completion)}
      end)

  def handle_mention_key(state, cp, 0) when cp in [57_353, 0xF701, 0x425B1B],
    do:
      update_panel(state, fn p ->
        %{p | mention_completion: FileMention.select_next(p.mention_completion)}
      end)

  def handle_mention_key(state, 9, mods) do
    if band(mods, 0x01) != 0 do
      update_panel(state, fn p ->
        comp = FileMention.select_prev(p.mention_completion)
        %{p | mention_completion: comp}
      end)
    else
      update_panel(state, fn p ->
        comp = FileMention.select_next(p.mention_completion)
        %{p | mention_completion: comp}
      end)
    end
  end

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{
              panel: %{mention_completion: %{model_lookup: _, candidates: [_ | _]} = comp}
            }
          }
        } = state,
        13,
        0
      ) do
    accept_model_completion(state, comp, true)
  end

  def handle_mention_key(state, 13, _mods), do: accept_completion(state)

  def handle_mention_key(state, 27, _mods) do
    update_panel(state, fn p -> %{p | mention_completion: nil} end)
  end

  def handle_mention_key(state, 127, _mods) do
    comp = state.workspace.agent_ui.panel.mention_completion

    if slash_completion?(comp) do
      slash_backspace(state, comp)
    else
      mention_backspace(state, comp)
    end
  end

  # A key held with Control, Alt or Command is a chord, not text for the query: ⌘. must still stop the agent.
  def handle_mention_key(state, cp, mods)
      when cp in 32..0x10FFFF and cp not in 0xD800..0xDFFF and band(mods, 0x0E) == 0 do
    comp = state.workspace.agent_ui.panel.mention_completion

    if slash_completion?(comp) do
      slash_insert_char(state, comp, <<cp::utf8>>)
    else
      mention_insert_char(state, <<cp::utf8>>)
    end
  end

  def handle_mention_key(state, _cp, _mods), do: state

  @doc "Triggers @-mention file completion if at word boundary."
  @spec trigger_mention(state()) :: state()
  def trigger_mention(state) do
    if should_trigger_mention?(state) do
      state = AgentCommands.input_char(state, "@")
      start_mention_completion(state)
    else
      AgentCommands.input_char(state, "@")
    end
  end

  @doc "Returns true when the prompt cursor is inside the leading slash command token."
  @spec slash_command_token_at_cursor?(state()) :: boolean()
  def slash_command_token_at_cursor?(state), do: slash_command_token_at_cursor(state) != nil

  @doc "Triggers /slash command completion from the current slash command token."
  @spec trigger_slash_completion(state()) :: state()
  def trigger_slash_completion(state) do
    case slash_command_token_at_cursor(state) do
      {prefix, anchor_line, anchor_col} ->
        refresh_slash_completion(state, prefix, anchor_line, anchor_col)

      nil ->
        update_slash_completion(nil, state)
    end
  end

  @doc "Reopens model argument completion after ordinary composer insertion."
  @spec refresh_model_argument(state()) :: state()
  def refresh_model_argument(state) do
    case slash_command_token_at_cursor(state) do
      {prefix, line, col} ->
        if SlashCommand.model_argument_input?(prefix),
          do: refresh_slash_completion(state, prefix, line, col),
          else: dismiss_model_argument(state)

      nil ->
        dismiss_model_argument(state)
    end
  end

  @spec dismiss_model_argument(state()) :: state()
  defp dismiss_model_argument(
         %{workspace: %{agent_ui: %{panel: %{mention_completion: %{model_lookup: _}}}}} = state
       ),
       do: update_slash_completion(nil, state)

  defp dismiss_model_argument(state), do: state

  @doc "Installs a completed lookup only in the exact still-active model argument."
  @spec finish_model_lookup(state(), pid(), reference(), [map()]) :: {:ok, state()} | :stale
  def finish_model_lookup(state, session, id, entries) do
    panel = state.workspace.agent_ui.panel

    with ^session <- MingaEditor.State.Conversations.session(state),
         %{
           input_focused: true,
           mention_completion: %{
             model_lookup: {:pending, ^session, ^id},
             prefix: prefix,
             anchor_line: line,
             anchor_col: col
           }
         } <- panel do
      case slash_command_token_at_cursor(state) do
        {^prefix, ^line, ^col} ->
          {:ok, install_model_candidates(state, prefix, line, col, {:listed, session, entries})}

        _changed ->
          {:ok, update_slash_completion(nil, state)}
      end
    else
      _changed -> :stale
    end
  end

  # ── Tool approval commands ─────────────────────────────────────────────────

  @doc "Approves the pending tool execution."
  @spec approve_tool(state()) :: state()
  def approve_tool(state), do: respond_to_displayed_approval(state, :approve)

  @doc "Approves this tool for the rest of the session."
  @spec trust_tool_session(state()) :: state()
  def trust_tool_session(state), do: respond_to_displayed_approval(state, :approve_session)

  @doc "Approves this tool for the current turn."
  @spec trust_tool_turn(state()) :: state()
  def trust_tool_turn(state), do: respond_to_displayed_approval(state, :approve_turn)

  @doc "Denies the pending tool execution."
  @spec deny_tool(state()) :: state()
  def deny_tool(state), do: respond_to_displayed_approval(state, :reject)

  @doc "Resolves the displayed target through its original Session attachment."
  @spec respond_to_tool_approval(state(), ApprovalTarget.t(), Session.approval_decision()) ::
          state()
  def respond_to_tool_approval(state, %ApprovalTarget{} = target, decision) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case AgentState.approval_for(agent, target) do
      {:ok, %PendingApproval{session_pid: session_pid} = binding} ->
        result = AgentSession.respond_to_approval_pid(state, session_pid, target, decision)
        apply_approval_response(state, binding, result)

      {:error, reason} ->
        publish_approval_failure(state, reason)
    end
  end

  @spec respond_to_displayed_approval(state(), Session.approval_decision()) :: state()
  defp respond_to_displayed_approval(state, decision) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case agent.pending_approval do
      %PendingApproval{approval: %PublicApproval{target: target}} ->
        respond_to_tool_approval(state, target, decision)

      nil ->
        publish_approval_failure(state, :approval_not_presented)
    end
  end

  @spec apply_approval_response(state(), PendingApproval.t(), :ok | {:error, term()}) :: state()
  defp apply_approval_response(
         state,
         %PendingApproval{session_pid: session_pid, approval: %PublicApproval{target: target}},
         :ok
       ) do
    MingaEditor.Agent.TaskWorkflow.resolved(state, session_pid, target)
  end

  defp apply_approval_response(
         state,
         %PendingApproval{session_pid: session_pid, approval: %PublicApproval{target: target}},
         {:error, reason}
       )
       when reason in [:no_pending_approval, :approval_not_found] do
    state
    |> MingaEditor.Agent.TaskWorkflow.resolved(session_pid, target)
    |> publish_approval_failure(reason)
  end

  defp apply_approval_response(state, %PendingApproval{}, {:error, reason}),
    do: publish_approval_failure(state, reason)

  @spec publish_approval_failure(state(), term()) :: state()
  defp publish_approval_failure(state, reason) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, approval_failure_message(reason))
  end

  @spec approval_failure_message(term()) :: String.t()
  defp approval_failure_message(:approval_not_presented), do: "No tool approval is displayed"

  defp approval_failure_message(:stale_attachment),
    do: "This approval is no longer displayed; no decision was applied"

  defp approval_failure_message(:stale_session),
    do: "This approval belongs to a different session"

  defp approval_failure_message(:stale_request),
    do: "This approval belongs to an earlier request"

  # Answered in the tasks drawer, a notification or another frontend first.
  defp approval_failure_message(reason)
       when reason in [:approval_not_found, :no_pending_approval],
       do: MingaEditor.Agent.TaskWorkflow.already_answered()

  defp approval_failure_message(:not_driver),
    do: "Only the attached driver can resolve this tool approval"

  defp approval_failure_message(reason) do
    Minga.Log.error(:agent, "[Agent] tool approval response failed: #{inspect(reason)}")
    "Tool approval failed: #{inspect(reason)}"
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec slash_completion?(map() | nil) :: boolean()
  defp slash_completion?(comp), do: is_map(comp) and Map.has_key?(comp, :slash_candidates)

  @spec accept_completion(state()) :: state()
  defp accept_completion(state) do
    comp = state.workspace.agent_ui.panel.mention_completion

    if slash_completion?(comp) do
      accept_slash_completion(state, comp)
    else
      accept_mention_completion(state)
    end
  end

  @spec mention_backspace(state(), map()) :: state()
  defp mention_backspace(state, comp) do
    if comp.prefix == "" do
      state = AgentCommands.input_backspace(state)
      update_panel(state, fn p -> %{p | mention_completion: nil} end)
    else
      state = AgentCommands.input_backspace(state)
      new_prefix = String.slice(comp.prefix, 0..-2//1)

      update_panel(state, fn p ->
        %{p | mention_completion: FileMention.update_prefix(comp, new_prefix)}
      end)
    end
  end

  @spec slash_backspace(state(), map()) :: state()
  defp slash_backspace(state, _comp) do
    state |> AgentCommands.input_backspace() |> trigger_slash_completion()
  end

  @spec slash_insert_char(state(), map(), String.t()) :: state()
  defp slash_insert_char(state, _comp, char) do
    state |> AgentCommands.input_char(char) |> trigger_slash_completion()
  end

  @spec refresh_slash_completion(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp refresh_slash_completion(state, input, line, col) do
    if SlashCommand.model_argument_input?(input) do
      refresh_model_completion(state, input, line, col)
    else
      case SlashCommand.completion_candidates(state, input) do
        [] ->
          update_slash_completion(nil, state)

        candidates ->
          update_slash_completion(slash_completion_state(candidates, input, line, col), state)
      end
    end
  end

  @spec refresh_model_completion(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp refresh_model_completion(state, input, line, col) do
    session = MingaEditor.State.Conversations.session(state)
    previous = state.workspace.agent_ui.panel.mention_completion

    case {session, previous} do
      {session, %{model_lookup: {:listed, session, _} = lookup}} when is_pid(session) ->
        install_model_candidates(state, input, line, col, lookup)

      {session, %{model_lookup: {:pending, session, _} = lookup}} when is_pid(session) ->
        install_model_candidates(state, input, line, col, lookup)

      {session, _} when is_pid(session) ->
        case SlashModelCompletion.request(state, session) do
          {:ok, id} -> install_model_candidates(state, input, line, col, {:pending, session, id})
          :error -> update_slash_completion(nil, state)
        end

      _ ->
        update_slash_completion(nil, state)
    end
  end

  @spec install_model_candidates(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          tuple()
        ) :: state()
  defp install_model_candidates(state, input, line, col, lookup) do
    candidates =
      case lookup do
        {:listed, _, entries} -> SlashCommand.model_completion_candidates(entries, input)
        {:pending, _, _} -> []
      end

    comp = slash_completion_state(candidates, input, line, col)
    update_slash_completion(Map.put(comp, :model_lookup, lookup), state)
  end

  @spec slash_completion_state(
          [SlashCommand.completion_candidate()],
          String.t(),
          non_neg_integer(),
          non_neg_integer()
        ) :: map()
  defp slash_completion_state(candidates, input, anchor_line, anchor_col) do
    %{
      prefix: input,
      all_files: [],
      candidates: Enum.map(candidates, & &1.insert),
      selected: 0,
      anchor_line: anchor_line,
      anchor_col: anchor_col,
      slash_candidates: Enum.map(candidates, &{&1.label, &1.description})
    }
  end

  @spec update_slash_completion(map() | nil, state()) :: state()
  defp update_slash_completion(nil, state) do
    update_panel(state, fn p -> %{p | mention_completion: nil} end)
  end

  defp update_slash_completion(comp, state) do
    update_panel(state, fn p -> %{p | mention_completion: comp} end)
  end

  @spec slash_command_token_at_cursor(state()) ::
          {String.t(), non_neg_integer(), non_neg_integer()} | nil
  defp slash_command_token_at_cursor(state) do
    panel = state.workspace.agent_ui.panel

    with {0, col} <- MingaEditor.Agent.PromptBuffer.input_cursor(panel),
         pid when is_pid(pid) <- panel.prompt_buffer,
         [current_line] <- Buffer.lines(pid, 0, 2) do
      before_cursor = String.slice(current_line, 0, col)

      if leading_slash_token?(before_cursor),
        do: {String.trim_leading(before_cursor, "/"), 0, 0}
    else
      _other -> nil
    end
  end

  @spec leading_slash_token?(String.t()) :: boolean()
  defp leading_slash_token?("/"), do: true
  defp leading_slash_token?("/model " <> _argument), do: true

  defp leading_slash_token?("/" <> rest) do
    not String.contains?(rest, [" ", "\t", "\n"])
  end

  defp leading_slash_token?(_text), do: false

  @spec accept_model_completion(state(), map(), boolean()) :: state()
  defp accept_model_completion(
         state,
         %{
           model_lookup: {:listed, session, _},
           prefix: prefix,
           anchor_line: line,
           anchor_col: col
         } = comp,
         submit?
       ) do
    with ^session <- MingaEditor.State.Conversations.session(state),
         {^prefix, ^line, ^col} <- slash_command_token_at_cursor(state),
         insert when is_binary(insert) <- Enum.at(comp.candidates, comp.selected) do
      text = "/" <> insert <> " "
      state = sync_mention_to_buffer(state, text, 0, String.length(text))
      state = update_slash_completion(nil, state)
      if submit?, do: AgentCommands.submit_slash_command(state, text), else: state
    else
      _changed -> update_slash_completion(nil, state)
    end
  end

  @spec accept_slash_completion(state(), map()) :: state()
  defp accept_slash_completion(state, comp) do
    case Enum.at(comp.candidates, comp.selected) do
      nil ->
        update_panel(state, fn p -> %{p | mention_completion: nil} end)

      insert ->
        replace_slash_input(state, comp, insert)
    end
  end

  @spec replace_slash_input(state(), map(), String.t()) :: state()
  defp replace_slash_input(state, comp, insert) do
    panel = state.workspace.agent_ui.panel
    {line, _col} = MingaEditor.Agent.PromptBuffer.input_cursor(panel)
    lines = MingaEditor.Agent.PromptBuffer.input_lines(panel)
    current = Enum.at(lines, line, "")
    anchor_col = comp.anchor_col

    before = String.slice(current, 0, anchor_col)

    after_prefix =
      String.slice(
        current,
        anchor_col + 1 + String.length(comp.prefix),
        String.length(current)
      )

    new_line = before <> "/" <> insert <> " " <> after_prefix
    new_col = anchor_col + 1 + String.length(insert) + 1
    new_lines = List.replace_at(lines, line, new_line)
    new_content = Enum.join(new_lines, "\n")

    state = sync_mention_to_buffer(state, new_content, line, new_col)
    state = update_slash_completion(nil, state)
    if insert == "model", do: refresh_model_argument(state), else: state
  end

  @spec mention_insert_char(state(), String.t()) :: state()
  defp mention_insert_char(state, " ") do
    state = update_panel(state, fn p -> %{p | mention_completion: nil} end)
    AgentCommands.input_char(state, " ")
  end

  defp mention_insert_char(state, char) do
    state = AgentCommands.input_char(state, char)
    comp = state.workspace.agent_ui.panel.mention_completion
    new_prefix = comp.prefix <> char

    update_panel(state, fn p ->
      %{p | mention_completion: FileMention.update_prefix(comp, new_prefix)}
    end)
  end

  @spec should_trigger_mention?(state()) :: boolean()
  defp should_trigger_mention?(state) do
    panel = state.workspace.agent_ui.panel
    {line, col} = MingaEditor.Agent.PromptBuffer.input_cursor(panel)
    current_line = Enum.at(MingaEditor.Agent.PromptBuffer.input_lines(panel), line, "")
    col == 0 or String.at(current_line, col - 1) in [" ", "\t", nil]
  end

  @spec start_mention_completion(state()) :: state()
  defp start_mention_completion(state) do
    files = list_project_files()
    {line, col} = MingaEditor.Agent.PromptBuffer.input_cursor(state.workspace.agent_ui.panel)
    completion = FileMention.new_completion(files, line, col - 1)
    update_panel(state, fn p -> %{p | mention_completion: completion} end)
  end

  @spec accept_mention_completion(state()) :: state()
  defp accept_mention_completion(state) do
    comp = state.workspace.agent_ui.panel.mention_completion

    case FileMention.selected_path(comp) do
      nil ->
        update_panel(state, fn p -> %{p | mention_completion: nil} end)

      path ->
        panel = state.workspace.agent_ui.panel
        {line, _col} = MingaEditor.Agent.PromptBuffer.input_cursor(panel)
        lines = MingaEditor.Agent.PromptBuffer.input_lines(panel)
        current = Enum.at(lines, line)
        anchor_col = comp.anchor_col

        before = String.slice(current, 0, anchor_col)

        after_prefix =
          String.slice(
            current,
            anchor_col + 1 + String.length(comp.prefix),
            String.length(current)
          )

        new_line = before <> "@" <> path <> " " <> after_prefix
        new_col = anchor_col + 1 + String.length(path) + 1
        new_lines = List.replace_at(lines, line, new_line)
        new_content = Enum.join(new_lines, "\n")

        state = sync_mention_to_buffer(state, new_content, line, new_col)
        update_panel(state, fn p -> %{p | mention_completion: nil} end)
    end
  end

  @spec list_project_files() :: [String.t()]
  defp list_project_files, do: cached_project_files()

  @spec cached_project_files() :: [String.t()]
  defp cached_project_files do
    Minga.Project.files()
  catch
    :exit, _ -> []
  end

  @spec scroll_to_current_match(state()) :: state()
  defp scroll_to_current_match(state) do
    case state.workspace.agent_ui.panel.search do
      nil ->
        state

      search ->
        case Enum.at(search.matches, search.current) do
          nil -> state
          {id, _start, _end} -> scroll_to_message(state, id)
        end
    end
  end

  @spec scroll_to_message(state(), pos_integer()) :: state()
  defp scroll_to_message(state, id) do
    case TranscriptProjection.start_line(state.workspace.agent_ui.panel.transcript, id) do
      nil -> state
      line_idx -> update_agent_ui(state, &UIState.set_scroll(&1, line_idx))
    end
  end

  # ── State update helpers (delegated to AA) ─────────────────────────────────

  @spec update_agent_ui(state(), (UIState.t() -> UIState.t())) :: state()
  defp update_agent_ui(state, fun),
    do:
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        state,
        fun.(state.workspace.agent_ui)
      )

  @spec sync_mention_to_buffer(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp sync_mention_to_buffer(state, content, line, col) do
    panel = state.workspace.agent_ui.panel

    if is_pid(panel.prompt_buffer) do
      Buffer.replace_content(panel.prompt_buffer, content)
      Buffer.move_to(panel.prompt_buffer, {line, col})
    end

    state
  end

  @spec update_panel(state(), (Panel.t() -> Panel.t())) :: state()
  defp update_panel(state, fun) do
    MingaEditor.Shell.Traditional.Workflow.install_agent_panel(
      state,
      fun.(state.workspace.agent_ui.panel)
    )
  end
end
