defmodule MingaEditor.Commands.AgentSubStates do
  @moduledoc """
  Agent sub-state command handlers: search, mention completion, diff review, tool approval.

  These handle key input within transient sub-states of the agent scope.
  Extracted from `Commands.Agent` to reduce module size.
  """

  alias MingaEditor.Agent.PendingApproval
  alias MingaAgent.DraftFileMentions
  alias MingaAgent.FileMention
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.Public, as: PublicApproval
  alias MingaAgent.ToolApproval.Target, as: ApprovalTarget
  alias MingaEditor.Agent.ChatSearch
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.MentionCompletion
  alias MingaEditor.Agent.MentionRanking
  alias MingaEditor.Agent.MentionSignals
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.SlashModelCompletion
  alias MingaEditor.Agent.SlashSkillCompletion
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias Minga.Buffer
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Windows
  alias MingaEditor.State.{Conversation, Conversations}

  import Bitwise

  @type state :: EditorState.t()

  @doc "Starts search mode in the chat."
  @spec start_search(state()) :: state()
  def start_search(state) do
    update_agent_ui(state, &UIState.start_transcript_search/1)
  end

  @doc "Runs incremental conversation search as the user types in the `/` prompt."
  @spec incremental_transcript_search(state(), String.t()) :: {state(), boolean()}
  def incremental_transcript_search(state, "") do
    {clear_incremental_search(state, ""), true}
  end

  def incremental_transcript_search(state, query) when is_binary(query) do
    state = ensure_search_started(state)
    entries = TranscriptProjection.presentation(state.workspace.agent_ui.panel.transcript)
    nav_items = TranscriptNav.items(entries)
    matches = ChatSearch.find_matches(entries, query)

    case matches do
      [] ->
        {clear_incremental_search(state, query), false}

      [first_match | _rest] ->
        state =
          state
          |> update_agent_ui(fn ui ->
            ui
            |> UIState.update_search_query(query)
            |> UIState.set_search_matches(matches)
          end)
          |> focus_search_match(entries, nav_items, first_match, query)

        {state, true}
    end
  end

  @spec clear_incremental_search(state(), String.t()) :: state()
  defp clear_incremental_search(state, query) do
    state
    |> update_agent_ui(&restore_incremental_origin(&1, query))
    |> maybe_repin_window()
  end

  @spec restore_incremental_origin(UIState.t(), String.t()) :: UIState.t()
  defp restore_incremental_origin(ui, query) do
    {restored_panel, re_pin_bottom?} = Panel.restore_search_origin(ui.panel)

    updated = %{
      ui
      | panel:
          restored_panel
          |> Panel.update_search_query(query)
          |> Panel.set_search_matches([])
    }

    if re_pin_bottom?,
      do: UIState.trigger_scroll_command(updated, :bottom),
      else: updated
  end

  @doc "Confirms the active conversation search, keeping matches for `n`/`N` navigation."
  @spec confirm_transcript_search(state(), String.t()) :: state()
  def confirm_transcript_search(state, ""), do: cancel_transcript_search(state)

  def confirm_transcript_search(state, query) when is_binary(query) do
    state = ensure_search_started(state)
    entries = TranscriptProjection.presentation(state.workspace.agent_ui.panel.transcript)
    nav_items = TranscriptNav.items(entries)
    matches = ChatSearch.find_matches(entries, query)

    case matches do
      [] ->
        state
        |> cancel_transcript_search()
        |> NoticeWorkflow.publish("No matches for “#{query}” in this conversation")

      [first_match | _rest] ->
        state
        |> update_agent_ui(fn ui ->
          ui
          |> UIState.update_search_query(query)
          |> UIState.set_search_matches(matches)
          |> UIState.confirm_search()
        end)
        |> focus_search_match(entries, nav_items, first_match, query)
    end
  end

  @doc "Cancels the active conversation search and restores pre-search scroll and focus."
  @spec cancel_transcript_search(state()) :: state()
  def cancel_transcript_search(state) do
    state
    |> maybe_repin_window()
    |> update_agent_ui(&UIState.restore_search_origin/1)
  end

  @doc "Jumps to the next search match."
  @spec next_match(state()) :: state()
  def next_match(state), do: step_transcript_search(state, :next)

  @doc "Jumps to the previous search match."
  @spec prev_match(state()) :: state()
  def prev_match(state), do: step_transcript_search(state, :prev)

  @doc "Advances or rewinds to the next/previous match in the active conversation."
  @spec step_transcript_search(state(), :next | :prev) :: state()
  def step_transcript_search(state, direction) when direction in [:next, :prev] do
    state = settle_abandoned_search_prompt(state)

    case state.workspace.agent_ui.panel.search do
      nil ->
        NoticeWorkflow.publish(state, "No previous search pattern")

      %{query: ""} ->
        NoticeWorkflow.publish(state, "No previous search pattern")

      %{input_active: true} ->
        state

      %{query: query, current: prev_current} ->
        advance_transcript_search(state, query, prev_current, direction)
    end
  end

  @spec settle_abandoned_search_prompt(state()) :: state()
  defp settle_abandoned_search_prompt(
         %{
           workspace: %{
             editing: %{mode: mode},
             agent_ui: %{panel: %{search: %{input_active: true}}}
           }
         } =
           state
       )
       when mode != :search do
    cancel_transcript_search(state)
  end

  defp settle_abandoned_search_prompt(state), do: state

  @spec advance_transcript_search(state(), String.t(), non_neg_integer(), :next | :prev) ::
          state()
  defp advance_transcript_search(state, query, prev_current, direction) do
    entries = TranscriptProjection.presentation(state.workspace.agent_ui.panel.transcript)
    nav_items = TranscriptNav.items(entries)

    case ChatSearch.find_matches(entries, query) do
      [] ->
        NoticeWorkflow.publish(state, "Pattern not found: #{query}")

      matches ->
        clamped_current = min(prev_current, length(matches) - 1)

        state =
          update_agent_ui(state, fn ui ->
            search = %{ui.panel.search | matches: matches, current: clamped_current}
            %{ui | panel: %{ui.panel | search: search}}
          end)

        {updated_ui, wrapped?} =
          UIState.step_search_match(state.workspace.agent_ui, direction)

        idx = updated_ui.panel.search.current
        match = Enum.at(matches, idx)

        state
        |> update_agent_ui(fn _ -> updated_ui end)
        |> focus_search_match(entries, nav_items, match, query)
        |> publish_search_step_notice(direction, wrapped?, idx, length(matches))
    end
  end

  @spec ensure_search_started(state()) :: state()
  defp ensure_search_started(state) do
    if UIState.search_input_active?(state.workspace.agent_ui) do
      state
    else
      start_search(state)
    end
  end

  @spec focus_search_match(
          state(),
          [TranscriptProjection.Index.item()],
          [TranscriptNav.item()],
          ChatSearch.match(),
          String.t()
        ) :: state()
  defp focus_search_match(state, entries, nav_items, match, query) do
    {entry_id, _start, _end} = match
    target = ChatSearch.resolve_target(entries, nav_items, match, query)
    scroll_entry_id = if target, do: elem(target, 0), else: entry_id

    state
    |> update_agent_ui(fn ui ->
      ui
      |> UIState.focus_transcript_item(target)
      |> sync_scroll_to_entry(scroll_entry_id)
    end)
    |> unpin_agent_chat_window()
  end

  @spec sync_scroll_to_entry(UIState.t(), pos_integer()) :: UIState.t()
  defp sync_scroll_to_entry(ui, entry_id) do
    case TranscriptProjection.start_line(ui.panel.transcript, entry_id) do
      nil -> ui
      line_idx -> UIState.set_scroll(ui, line_idx)
    end
  end

  @spec unpin_agent_chat_window(state()) :: state()
  defp unpin_agent_chat_window(state), do: set_agent_chat_window_pinned(state, false)

  @spec maybe_repin_window(state()) :: state()
  defp maybe_repin_window(state) do
    case state.workspace.agent_ui.panel.search do
      %{saved_pinned: true} -> set_agent_chat_window_pinned(state, true)
      _other -> state
    end
  end

  @spec set_agent_chat_window_pinned(state(), boolean()) :: state()
  defp set_agent_chat_window_pinned(state, pinned?) do
    case Windows.active_struct(state.workspace.windows) do
      %{id: win_id, content: {:agent_chat, _id}} ->
        %{
          state
          | workspace:
              MingaEditor.Session.State.set_windows(
                state.workspace,
                Windows.set_pinned(state.workspace.windows, win_id, pinned?)
              )
        }

      _other ->
        state
    end
  end

  @spec publish_search_step_notice(
          state(),
          :next | :prev,
          boolean(),
          non_neg_integer(),
          pos_integer()
        ) :: state()
  defp publish_search_step_notice(state, :next, true, idx, count) do
    NoticeWorkflow.publish(
      state,
      "Search hit BOTTOM, continuing at TOP (#{idx + 1} of #{count})"
    )
  end

  defp publish_search_step_notice(state, :prev, true, idx, count) do
    NoticeWorkflow.publish(
      state,
      "Search hit TOP, continuing at BOTTOM (#{idx + 1} of #{count})"
    )
  end

  defp publish_search_step_notice(state, _direction, false, idx, count) do
    NoticeWorkflow.publish(state, "Match #{idx + 1} of #{count}")
  end

  # ── Mention completion handling ────────────────────────────────────────────

  @doc "Handles a key during active mention completion."
  @spec handle_mention_key(state(), non_neg_integer(), non_neg_integer()) :: state()
  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: _} = comp}}
          }
        } = state,
        cp,
        0
      )
      when cp in [57_350, 0xF702, 0x445B1B],
      do: close_model_levels(state, comp)

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: _}}}
          }
        } = state,
        cp,
        0
      )
      when cp in [57_351, 0xF703, 0x435B1B],
      do: state

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: _}}}
          }
        } = state,
        9,
        0
      ),
      do: state

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: choice} = comp}}
          }
        } = state,
        13,
        0
      ),
      do: accept_model_level(state, comp, choice)

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{
              panel: %{mention_completion: %{model_session: _, candidates: [_ | _]} = comp}
            }
          }
        } = state,
        cp,
        0
      )
      when cp in [57_351, 0xF703, 0x435B1B],
      do: open_model_levels(state, comp)

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{
              panel: %{mention_completion: %{model_session: _, candidates: [_ | _]} = comp}
            }
          }
        } = state,
        9,
        0
      ),
      do: accept_model_completion(state, comp, false)

  # Tab selects the highlighted row: it goes into the draft and nothing runs.
  def handle_mention_key(state, 9, 0), do: accept_completion(state, false)

  def handle_mention_key(state, cp, 0) when cp in [57_352, 0xF700, 0x415B1B],
    do:
      update_panel(state, fn p ->
        %{p | mention_completion: MentionCompletion.select_prev(p.mention_completion)}
      end)

  def handle_mention_key(state, cp, 0) when cp in [57_353, 0xF701, 0x425B1B],
    do:
      update_panel(state, fn p ->
        %{p | mention_completion: MentionCompletion.select_next(p.mention_completion)}
      end)

  def handle_mention_key(state, 9, mods) do
    if band(mods, 0x01) != 0 do
      update_panel(state, fn p ->
        comp = MentionCompletion.select_prev(p.mention_completion)
        %{p | mention_completion: comp}
      end)
    else
      update_panel(state, fn p ->
        comp = MentionCompletion.select_next(p.mention_completion)
        %{p | mention_completion: comp}
      end)
    end
  end

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{
              panel: %{mention_completion: %{model_session: _, candidates: [_ | _]} = comp}
            }
          }
        } = state,
        13,
        0
      ) do
    accept_model_completion(state, comp, true)
  end

  def handle_mention_key(state, 13, _mods), do: accept_completion(state, true)

  def handle_mention_key(state, 27, _mods) do
    update_panel(state, fn p -> %{p | mention_completion: nil} end)
  end

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: _}}}
          }
        } = state,
        127,
        _mods
      ),
      do: state

  def handle_mention_key(
        %{
          workspace: %{
            agent_ui: %{panel: %{mention_completion: %{model_level_choice: _}}}
          }
        } = state,
        cp,
        mods
      )
      when cp in 32..0x10FFFF and cp not in 0xD800..0xDFFF and band(mods, 0x0E) == 0,
      do: state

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

  @doc """
  Accepts the completion candidate at `index`, as Enter does with it selected.

  A click on a completion row arrives here once `MingaEditor.Target` has found the row among the offered candidates.
  """
  @spec accept_completion_at(state(), non_neg_integer()) :: state()
  def accept_completion_at(state, index) when is_integer(index) and index >= 0 do
    state
    |> update_panel(fn p ->
      %{p | mention_completion: %{p.mention_completion | selected: index}}
    end)
    |> handle_mention_key(13, 0)
  end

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

  @doc "Opens `/model ` completion in the composer, showing the provider-grouped model list."
  @spec open_model_completion(state()) :: state()
  def open_model_completion(state) do
    text = "/model "

    state
    |> enter_model_completion_input()
    |> set_model_input(text)
    |> refresh_slash_completion("model ", 0, 0)
  end

  @spec set_model_input(state(), String.t()) :: state()
  defp set_model_input(state, text) do
    case state.workspace.agent_ui.panel.history_preview do
      preview when is_pid(preview) ->
        Buffer.replace_content(preview, text)
        Buffer.move_to(preview, {0, String.length(text)})
        state

      nil ->
        sync_mention_to_buffer(state, text, 0, String.length(text))
    end
  end

  # Bare `/model` can run outside Insert; switch Vim to Insert so typing, Enter, and refreshes work.
  @spec enter_model_completion_input(state()) :: state()
  defp enter_model_completion_input(state) do
    state =
      state
      |> MingaEditor.Commands.FileTree.leave_focus()
      |> update_agent_ui(&MingaEditor.Agent.PromptBuffer.set_input_focused(&1, true))

    if state.workspace.editing.mode in [:insert, :cua] do
      state
    else
      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)}
    end
  end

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

  @doc "Refreshes an active model argument when its resident Session publishes discovery rows."
  @spec model_discovery_changed(state(), pid()) :: state()
  def model_discovery_changed(state, session) do
    case active_model_completion(state, session) do
      {:ok, input, line, col, _completion} ->
        refresh_slash_completion(state, input, line, col)

      :inactive ->
        state
    end
  end

  @doc "Refreshes an active model argument when an extension agent provider's status or models change."
  @spec provider_choices_changed(state()) :: state()
  def provider_choices_changed(state) do
    case Conversations.session(state) do
      session when is_pid(session) -> model_discovery_changed(state, session)
      _no_session -> state
    end
  end

  @doc "Refreshes remote model arguments at an authoritative revision, invalidating older requests."
  @spec remote_discovery_changed(state(), pid(), pos_integer(), [String.t()]) :: state()
  def remote_discovery_changed(state, session, revision, ids) do
    case active_model_completion(state, session) do
      {:ok, input, line, col, completion} ->
        if newer_model_revision?(completion, revision) do
          ids = MapSet.new(ids)

          retained =
            Enum.filter(
              lookup_entries(completion.model_lookup),
              &MapSet.member?(ids, elem(&1, 0))
            )

          lookup = request_model_lookup(state, session, retained, true)
          put_model_argument(state, {input, line, col}, session, completion, lookup, revision)
        else
          state
        end

      :inactive ->
        # A background composer must not revive a snapshot from before this event.
        retire_model_completion(state, session, &newer_model_revision?(&1, revision))
    end
  end

  @spec newer_model_revision?(map(), pos_integer()) :: boolean()
  defp newer_model_revision?(completion, revision) do
    case Map.get(completion, :model_revision) do
      current when is_integer(current) -> revision > current
      nil -> true
    end
  end

  @doc "Accepts a worker lookup only into the exact model argument editing session that requested it."
  @spec finish_model_lookup(
          state(),
          pid(),
          reference(),
          SlashModelCompletion.result() | :unavailable
        ) ::
          {:ok, state()} | {:stale, state()}
  def finish_model_lookup(state, session, request_id, result) do
    case active_model_completion(state, session) do
      {:ok, input, line, col,
       %{model_lookup: {:pending, ^session, ^request_id, retained}} = completion} ->
        expected = Map.get(completion, :model_revision)

        case result do
          {entries, revision}
          when is_nil(expected) or (is_integer(revision) and revision >= expected) ->
            lookup = settled_lookup(state, session, completion, {entries, revision})

            state =
              put_model_argument(state, {input, line, col}, session, completion, lookup, revision)

            {:ok, state}

          _stale_or_unavailable ->
            lookup = {retained, {:ready, session, retained}}

            state =
              put_model_argument(state, {input, line, col}, session, completion, lookup, expected)

            {:stale, state}
        end

      _inactive_or_replaced ->
        {:stale,
         retire_model_completion(state, session, fn
           %{model_lookup: {:pending, ^session, ^request_id, _entries}} -> true
           _other -> false
         end)}
    end
  end

  @spec settled_lookup(state(), pid(), map(), SlashModelCompletion.result()) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp settled_lookup(state, session, completion, {entries, nil}) do
    # A native local Session may have registered its resident snapshot while the legacy query ran.
    model_argument_entries(state, session, %{
      completion
      | model_lookup: {:ready, session, entries}
    })
  end

  defp settled_lookup(_state, session, _completion, {entries, _revision}),
    do: {entries, {:ready, session, entries}}

  @spec active_model_completion(state(), pid()) ::
          {:ok, String.t(), non_neg_integer(), non_neg_integer(), map()} | :inactive
  defp active_model_completion(state, session) do
    if active_slash_argument_composer?(state, session) do
      model_argument_at_cursor(state, session, state.workspace.agent_ui.panel.mention_completion)
    else
      :inactive
    end
  end

  @spec active_slash_argument_composer?(state(), pid()) :: boolean()
  defp active_slash_argument_composer?(
         %{shell_runtime: %{state: %{modal: :none}}, workspace: workspace} = state,
         session
       ) do
    panel = workspace.agent_ui.panel

    panel.input_focused and workspace.editing.mode in [:insert, :cua] and
      (workspace.keymap_scope == :agent or
         (workspace.keymap_scope == :editor and panel.visible)) and
      Conversations.session(state) == session
  end

  defp active_slash_argument_composer?(_state, _session), do: false

  @doc "Accepts a worker skill catalog lookup only into the exact `/skill:` editing session that requested it."
  @spec finish_skill_lookup(
          state(),
          pid(),
          reference(),
          SlashSkillCompletion.result() | :unavailable
        ) :: {:ok, state()} | {:stale, state()}
  def finish_skill_lookup(state, session, request_id, result) do
    case active_skill_completion(state, session) do
      {:ok, input, line, col,
       %{skill_lookup: {:pending, ^session, ^request_id, retained}} = completion} ->
        case result do
          skills when is_list(skills) ->
            state =
              put_skill_argument(
                state,
                {input, line, col},
                session,
                completion,
                {skills, {:ready, session, skills}}
              )

            {:ok, state}

          :unavailable ->
            state =
              put_skill_argument(
                state,
                {input, line, col},
                session,
                completion,
                {retained, {:ready, session, retained}}
              )

            {:stale, state}
        end

      _inactive_or_replaced ->
        {:stale,
         retire_skill_completion(state, session, fn
           %{skill_lookup: {:pending, ^session, ^request_id, _skills}} -> true
           _other -> false
         end)}
    end
  end

  @spec active_skill_completion(state(), pid()) ::
          {:ok, String.t(), non_neg_integer(), non_neg_integer(), map()} | :inactive
  defp active_skill_completion(state, session) do
    if active_slash_argument_composer?(state, session) do
      skill_argument_at_cursor(state, session, state.workspace.agent_ui.panel.mention_completion)
    else
      :inactive
    end
  end

  @spec skill_argument_at_cursor(state(), pid(), map() | nil) ::
          {:ok, String.t(), non_neg_integer(), non_neg_integer(), map()} | :inactive
  defp skill_argument_at_cursor(state, session, %{skill_session: session} = completion) do
    case slash_command_token_at_cursor(state) do
      {input, line, col} ->
        if SlashCommand.skill_argument_input?(input),
          do: {:ok, input, line, col, completion},
          else: :inactive

      nil ->
        :inactive
    end
  end

  defp skill_argument_at_cursor(_state, _session, _completion), do: :inactive

  @spec retire_skill_completion(state(), pid(), (map() -> boolean())) :: state()
  defp retire_skill_completion(state, session, retire?) do
    with id when is_binary(id) <- Conversations.id_for_session(state, session),
         {:ok,
          %Conversation{
            session: ^session,
            ui: %{panel: %{mention_completion: %{skill_session: ^session} = completion}} = ui
          }} <- Conversations.fetch(state, id) do
      if retire?.(completion),
        do: clear_model_completion(state, id, ui),
        else: state
    else
      _other -> state
    end
  end

  @spec model_argument_at_cursor(state(), pid(), map() | nil) ::
          {:ok, String.t(), non_neg_integer(), non_neg_integer(), map()} | :inactive
  defp model_argument_at_cursor(state, session, %{model_session: session} = completion) do
    case slash_command_token_at_cursor(state) do
      {input, line, col} ->
        if SlashCommand.model_argument_input?(input),
          do: {:ok, input, line, col, completion},
          else: :inactive

      nil ->
        :inactive
    end
  end

  defp model_argument_at_cursor(_state, _session, _completion), do: :inactive

  @spec retire_model_completion(state(), pid(), (map() -> boolean())) :: state()
  defp retire_model_completion(state, session, retire?) do
    with id when is_binary(id) <- Conversations.id_for_session(state, session),
         {:ok,
          %Conversation{
            session: ^session,
            ui: %{panel: %{mention_completion: %{model_session: ^session} = completion}} = ui
          }} <- Conversations.fetch(state, id) do
      if retire?.(completion),
        do: clear_model_completion(state, id, ui),
        else: state
    else
      _other -> state
    end
  end

  @spec clear_model_completion(state(), String.t(), UIState.t()) :: state()
  defp clear_model_completion(state, id, ui) do
    cleared = UIState.clear_mention_completion(ui)

    if state.last_conversation == id,
      do: MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, cleared),
      else: Conversations.put_ui(state, id, cleared)
  end

  @doc "Reopens model or skill argument completion after ordinary composer insertion."
  @spec refresh_model_argument(state()) :: state()
  def refresh_model_argument(state), do: refresh_composer_completion(state, nil)

  @doc """
  Refreshes slash argument completion or `@file` mention completion after a composer edit.

  Pass `typed_char` when the edit inserted a character so an exact unambiguous file match
  locks immediately (or on a whitespace delimiter when a longer sibling shares the prefix).
  Passing `nil` (for deletions/pastes) reopens or refreshes suggestions without force-locking
  an exact match while the user is deleting back through it.
  """
  @spec refresh_composer_completion(state(), String.t() | nil) :: state()
  def refresh_composer_completion(state, typed_char \\ nil) do
    case slash_command_token_at_cursor(state) do
      {prefix, line, col} ->
        if SlashCommand.model_argument_input?(prefix) or
             SlashCommand.skill_argument_input?(prefix),
           do: refresh_slash_completion(state, prefix, line, col),
           else: state |> dismiss_model_argument() |> refresh_file_mention_after_edit(typed_char)

      nil ->
        state |> dismiss_model_argument() |> refresh_file_mention_after_edit(typed_char)
    end
  end

  @spec dismiss_model_argument(state()) :: state()
  defp dismiss_model_argument(
         %{workspace: %{agent_ui: %{panel: %{mention_completion: %{model_lookup: _}}}}} = state
       ),
       do: update_slash_completion(nil, state)

  defp dismiss_model_argument(
         %{workspace: %{agent_ui: %{panel: %{mention_completion: %{skill_lookup: _}}}}} = state
       ),
       do: update_slash_completion(nil, state)

  defp dismiss_model_argument(state), do: state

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

  @doc "Trusts the displayed shell card's rule for the rest of the session (**Trust like this**)."
  @spec trust_rule_session(state()) :: state()
  def trust_rule_session(state), do: respond_to_displayed_approval(state, :approve_rule_session)

  @doc "Trusts the displayed shell card's rule in every later session in this project (**Always for this project**)."
  @spec trust_rule_project(state()) :: state()
  def trust_rule_project(state), do: respond_to_displayed_approval(state, :approve_rule_project)

  @doc """
  The decision the displayed approval card answers `key` with, from the actions the Session offered, or nil when the card offers nothing on that key (or no card is displayed).
  """
  @spec displayed_decision(state(), String.t()) :: Session.approval_decision() | nil
  def displayed_decision(state, key) when is_binary(key) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case agent.pending_approval do
      %PendingApproval{approval: %PublicApproval{offer: offer}} ->
        MingaAgent.ToolApproval.Offer.decision_for_key(offer, key)

      nil ->
        nil
    end
  end

  @doc "Answers the displayed approval card with `decision`."
  @spec respond_to_displayed(state(), Session.approval_decision()) :: state()
  def respond_to_displayed(state, decision), do: respond_to_displayed_approval(state, decision)

  @doc "Resolves the displayed target through its original Session attachment."
  @spec respond_to_tool_approval(state(), ApprovalTarget.t(), Session.approval_decision()) ::
          state()
  def respond_to_tool_approval(state, %ApprovalTarget{} = target, decision),
    do:
      SessionsSidebarWorkflow.guard_read_only_peek(
        state,
        &do_respond_to_tool_approval(&1, target, decision)
      )

  @spec do_respond_to_tool_approval(state(), ApprovalTarget.t(), Session.approval_decision()) ::
          state()
  defp do_respond_to_tool_approval(state, %ApprovalTarget{} = target, decision) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    case AgentState.approval_for(agent, target) do
      {:ok, %PendingApproval{session_pid: session_pid} = binding}
      when node(session_pid) != node() ->
        AgentSession.answer_remote(
          state,
          session_pid,
          target,
          decision,
          __MODULE__,
          {binding, target}
        )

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

  @spec remote_result(state(), term(), term()) :: state()
  def remote_result(state, {binding, target}, result) do
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

    if AgentState.approval_for(agent, target) == {:ok, binding},
      do: apply_approval_response(state, binding, result),
      else: state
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

  defp approval_failure_message(:decision_not_offered),
    do: "This approval does not offer that choice; no decision was applied"

  defp approval_failure_message(:policy_changed),
    do:
      "The sandbox settings changed while this waited, so it was not run; the agent can ask again"

  defp approval_failure_message(:move_target_changed),
    do:
      "The move destination changed while this waited, so it was not run; the agent can ask again"

  defp approval_failure_message(reason) do
    Minga.Log.error(:agent, "[Agent] tool approval response failed: #{inspect(reason)}")
    "Tool approval failed: #{inspect(reason)}"
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec slash_completion?(map() | nil) :: boolean()
  defp slash_completion?(comp), do: is_map(comp) and Map.has_key?(comp, :slash_candidates)

  # `run?` is true for Enter, which also runs a thinking level row; Tab only fills the row in.
  @spec accept_completion(state(), boolean()) :: state()
  defp accept_completion(state, run?) do
    comp = state.workspace.agent_ui.panel.mention_completion

    if slash_completion?(comp) do
      accept_slash_completion(state, comp, run?)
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
      refresh_active_mention_from_buffer(state)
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
  defp refresh_slash_completion(state, input, anchor_line, anchor_col) do
    cond do
      SlashCommand.model_argument_input?(input) ->
        refresh_model_argument(state, input, anchor_line, anchor_col)

      SlashCommand.skill_argument_input?(input) ->
        refresh_skill_argument(state, input, anchor_line, anchor_col)

      true ->
        case SlashCommand.completion_candidates(state, input) do
          [] ->
            update_slash_completion(nil, state)

          candidates ->
            candidates
            |> slash_completion_state(input, anchor_line, anchor_col, nil)
            |> update_slash_completion(state)
        end
    end
  end

  @typep skill_lookup ::
           {:pending, pid(), reference(), [MingaAgent.Skills.skill()]}
           | {:ready, pid(), [MingaAgent.Skills.skill()]}
           | nil

  @spec refresh_skill_argument(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp refresh_skill_argument(state, input, line, col) do
    case Conversations.session(state) do
      session when is_pid(session) ->
        if MingaEditor.Agent.ProjectMove.moving_session?(state, session) do
          update_slash_completion(nil, state)
        else
          previous = state.workspace.agent_ui.panel.mention_completion
          lookup = skill_argument_entries(state, session, previous)
          put_skill_argument(state, {input, line, col}, session, previous, lookup)
        end

      _no_session ->
        update_slash_completion(nil, state)
    end
  end

  @spec skill_argument_entries(state(), pid(), map() | nil) ::
          {[MingaAgent.Skills.skill()], skill_lookup()}
  defp skill_argument_entries(
         _state,
         session,
         %{skill_lookup: {:ready, session, skills} = lookup}
       ),
       do: {skills, lookup}

  defp skill_argument_entries(
         _state,
         session,
         %{skill_lookup: {:pending, session, _id, skills} = lookup}
       ),
       do: {skills, lookup}

  defp skill_argument_entries(state, session, _previous) do
    remote? = node(session) != node() or SessionClient.driver(state, session) != nil
    request_skill_lookup(state, session, remote?)
  end

  @spec request_skill_lookup(state(), pid(), boolean()) ::
          {[MingaAgent.Skills.skill()], skill_lookup()}
  defp request_skill_lookup(state, session, remote?) do
    request = SlashSkillCompletion.request(session, remote?)

    case SlashSkillCompletion.admit(state, request) do
      :ok -> {[], {:pending, session, request.id, []}}
      :error -> {[], {:ready, session, []}}
    end
  end

  @spec put_skill_argument(
          state(),
          {String.t(), non_neg_integer(), non_neg_integer()},
          pid(),
          map() | nil,
          {[MingaAgent.Skills.skill()], skill_lookup()}
        ) :: state()
  defp put_skill_argument(state, {input, line, col}, session, previous, {skills, lookup}) do
    completion =
      input
      |> SlashCommand.skill_completion_candidates(skills)
      |> slash_completion_state(input, line, col, previous)
      |> Map.merge(%{skill_session: session, skill_lookup: lookup})

    update_slash_completion(completion, state)
  end

  @typep model_lookup ::
           {:pending, pid(), reference(), [SlashCommand.model_entry()]}
           | {:ready, pid(), [SlashCommand.model_entry()]}
           | {:resident, pid(), MingaAgent.ModelDiscovery.token(), [SlashCommand.model_entry()]}
           | nil

  @spec refresh_model_argument(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp refresh_model_argument(state, input, line, col) do
    case Conversations.session(state) do
      session when is_pid(session) ->
        previous = state.workspace.agent_ui.panel.mention_completion

        unless match?(%{model_session: ^session}, previous) do
          Session.request_model_discovery(session)
        end

        install_model_argument(state, input, line, col, session, previous)

      _no_session ->
        update_slash_completion(nil, state)
    end
  end

  @spec install_model_argument(
          state(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          pid(),
          map() | nil
        ) :: state()
  defp install_model_argument(state, input, line, col, session, previous) do
    lookup = model_argument_entries(state, session, previous)

    revision =
      if match?(%{model_session: ^session}, previous), do: Map.get(previous, :model_revision)

    put_model_argument(state, {input, line, col}, session, previous, lookup, revision)
  end

  @spec put_model_argument(
          state(),
          {String.t(), non_neg_integer(), non_neg_integer()},
          pid(),
          map() | nil,
          {[SlashCommand.model_entry()], model_lookup()},
          pos_integer() | nil
        ) :: state()
  defp put_model_argument(
         state,
         {input, line, col},
         session,
         previous,
         {entries, lookup},
         revision
       ) do
    remembered = SlashCommand.remembered_levels(state)
    active_provider = SlashCommand.active_provider(state)

    completion =
      input
      |> SlashCommand.model_completion_candidates(entries, session, remembered, active_provider)
      |> slash_completion_state(input, line, col, previous_model_list(previous))
      |> Map.merge(%{model_session: session, model_lookup: lookup, model_revision: revision})
      |> preserve_model_levels(previous)

    update_slash_completion(completion, state)
  end

  @spec previous_model_list(map() | nil) :: map() | nil
  defp previous_model_list(%{model_level_choice: _, model_list_state: list_state}),
    do: list_state

  defp previous_model_list(previous), do: previous

  @spec preserve_model_levels(map(), map() | nil) :: map()
  defp preserve_model_levels(completion, %{model_level_choice: %ModelChoices{id: id}} = previous) do
    case Enum.find(completion.model_choices, &match?(%ModelChoices{id: ^id}, &1)) do
      %ModelChoices{} = updated_choice ->
        if ModelChoices.choose_level?(updated_choice) do
          selected_level =
            Enum.at(Map.get(previous, :candidates, []), Map.get(previous, :selected, 0))

          build_model_level_completion(completion, updated_choice, selected_level)
        else
          completion
        end

      nil ->
        completion
    end
  end

  defp preserve_model_levels(completion, _previous), do: completion

  @spec model_argument_entries(state(), pid(), map() | nil) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp model_argument_entries(state, session, previous) do
    if node(session) != node() or SessionClient.driver(state, session) != nil do
      fallback_model_entries(state, session, previous, true)
    else
      local_model_entries(state, session, previous)
    end
  end

  @spec local_model_entries(state(), pid(), map() | nil) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp local_model_entries(state, session, previous) do
    if MingaEditor.Agent.ProjectMove.moving_session?(state, session) do
      moving_model_entries(session, previous)
    else
      do_local_model_entries(state, session, previous)
    end
  end

  @spec moving_model_entries(pid(), map() | nil) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp moving_model_entries(session, %{
         model_lookup: {:resident, session, _token, entries} = lookup
       }),
       do: {entries, lookup}

  defp moving_model_entries(session, %{model_lookup: {:ready, session, entries} = lookup}),
    do: {entries, lookup}

  defp moving_model_entries(session, %{
         model_lookup: {:pending, session, _id, entries} = lookup
       }),
       do: {entries, lookup}

  defp moving_model_entries(_session, _previous), do: {[], nil}

  @spec do_local_model_entries(state(), pid(), map() | nil) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp do_local_model_entries(state, session, %{
         model_lookup: {:resident, session, token, entries} = lookup
       }) do
    if Session.model_discovery_current?(session, token),
      do: {entries, lookup},
      else: do_local_model_entries(state, session, nil)
  end

  defp do_local_model_entries(state, session, previous) do
    case SlashCommand.cached_model_entries(session) do
      {:ok, entries, nil} -> {entries, nil}
      {:ok, entries, token} -> {entries, {:resident, session, token, entries}}
      :unavailable -> fallback_model_entries(state, session, previous, false)
    end
  end

  @spec fallback_model_entries(state(), pid(), map() | nil, boolean()) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp fallback_model_entries(
         _state,
         session,
         %{model_lookup: {:ready, session, entries} = lookup},
         _remote?
       ),
       do: {entries, lookup}

  defp fallback_model_entries(
         _state,
         session,
         %{model_lookup: {:pending, session, _id, entries} = lookup},
         _remote?
       ),
       do: {entries, lookup}

  defp fallback_model_entries(state, session, _previous, remote?),
    do: request_model_lookup(state, session, [], remote?)

  @spec request_model_lookup(state(), pid(), [SlashCommand.model_entry()], boolean()) ::
          {[SlashCommand.model_entry()], model_lookup()}
  defp request_model_lookup(state, session, entries, remote?) do
    request = SlashModelCompletion.request(session, remote?)

    case SlashModelCompletion.admit(state, request) do
      :ok -> {entries, {:pending, session, request.id, entries}}
      :error -> {entries, {:ready, session, entries}}
    end
  end

  @spec lookup_entries(model_lookup()) :: [SlashCommand.model_entry()]
  defp lookup_entries({:ready, _, entries}), do: entries
  defp lookup_entries({:pending, _, _, entries}), do: entries
  defp lookup_entries({:resident, _, _, entries}), do: entries
  defp lookup_entries(nil), do: []

  @spec slash_completion_state(
          [SlashCommand.completion_candidate()],
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          map() | nil
        ) :: map()
  defp slash_completion_state(candidates, input, line, col, previous) do
    insertions = Enum.map(candidates, & &1.insert)

    selected =
      case previous do
        %{candidates: old_insertions, selected: selected} ->
          old_insert = Enum.at(old_insertions, selected)
          Enum.find_index(insertions, &(&1 == old_insert)) || 0

        _other ->
          0
      end

    %{
      prefix: input,
      candidates: insertions,
      selected: selected,
      anchor_line: line,
      anchor_col: col,
      slash_candidates: Enum.map(candidates, &{&1.label, &1.description}),
      slash_presentation: Enum.map(candidates, &slash_presentation/1),
      model_choices: Enum.map(candidates, &Map.get(&1, :choice))
    }
  end

  # Trailing tag, section heading, and matched-letter offsets forwarded to semantic rendering.
  @spec slash_presentation(SlashCommand.completion_candidate()) :: %{
          tag: String.t(),
          group: String.t(),
          matches: [non_neg_integer()]
        }
  defp slash_presentation(candidate) do
    %{
      tag: Map.get(candidate, :tag, ""),
      group: Map.get(candidate, :group, ""),
      matches: Map.get(candidate, :matches, [])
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
         pid when is_pid(pid) <- Panel.input_buffer(panel),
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
    SlashCommand.model_argument_input?(rest) or SlashCommand.thinking_argument_input?(rest) or
      not String.contains?(rest, [" ", "\t", "\n"])
  end

  defp leading_slash_token?(_text), do: false

  @spec open_model_levels(state(), map()) :: state()
  defp open_model_levels(state, comp) do
    choice = Enum.at(Map.get(comp, :model_choices, []), comp.selected)

    if match?(%ModelChoices{}, choice) and ModelChoices.choose_level?(choice) do
      comp
      |> build_model_level_completion(choice, nil)
      |> update_slash_completion(state)
    else
      state
    end
  end

  @spec build_model_level_completion(map(), ModelChoices.choice(), String.t() | nil) :: map()
  defp build_model_level_completion(list_comp, %ModelChoices{} = choice, selected_level) do
    heading = ModelChoices.levels_title(choice)

    saved =
      Map.take(list_comp, [
        :candidates,
        :selected,
        :slash_candidates,
        :slash_presentation,
        :model_choices
      ])

    selected =
      (is_binary(selected_level) &&
         Enum.find_index(choice.levels, &(&1.level == selected_level))) ||
        Enum.find_index(choice.levels, & &1.chosen?) || 0

    %{
      list_comp
      | candidates: Enum.map(choice.levels, & &1.level),
        selected: selected,
        slash_candidates: Enum.map(choice.levels, &{&1.label, ""}),
        slash_presentation:
          Enum.map(choice.levels, fn lvl ->
            %{
              tag: if(lvl.chosen?, do: "current", else: ""),
              group: heading,
              matches: []
            }
          end),
        model_choices: Enum.map(choice.levels, fn _ -> nil end)
    }
    |> Map.merge(%{model_level_choice: choice, model_list_state: saved})
  end

  @spec close_model_levels(state(), map()) :: state()
  defp close_model_levels(state, %{model_list_state: saved} = comp) do
    restored =
      comp
      |> Map.drop([:model_level_choice, :model_list_state])
      |> Map.merge(saved)

    update_slash_completion(restored, state)
  end

  @spec accept_model_level(state(), map(), ModelChoices.choice()) :: state()
  defp accept_model_level(state, comp, %ModelChoices{} = choice) do
    case Enum.at(choice.levels, comp.selected) do
      %{level: level} ->
        state = clear_model_level_input(state)
        state = update_slash_completion(nil, state)

        ConnectionAction.schedule_current(state, {:model_level, choice.selection, level})

      nil ->
        update_slash_completion(nil, state)
    end
  end

  @spec clear_model_level_input(state()) :: state()
  defp clear_model_level_input(
         %{workspace: %{agent_ui: %{panel: %{history_preview: preview}}}} = state
       )
       when is_pid(preview),
       do: update_agent_ui(state, &PromptBuffer.return_to_draft/1)

  defp clear_model_level_input(state), do: sync_mention_to_buffer(state, "", 0, 0)

  @spec accept_model_completion(state(), map(), boolean()) :: state()
  defp accept_model_completion(state, %{model_session: session} = comp, submit?) do
    case active_model_completion(state, session) do
      {:ok, prefix, line, col, ^comp}
      when prefix == comp.prefix and line == comp.anchor_line and col == comp.anchor_col ->
        if current_model_lookup?(comp.model_lookup),
          do: insert_model_completion(state, comp, submit?),
          else: refresh_slash_completion(state, prefix, line, col)

      _changed ->
        update_slash_completion(nil, state)
    end
  end

  @spec insert_model_completion(state(), map(), boolean()) :: state()
  defp insert_model_completion(state, comp, submit?) do
    insert = Enum.at(comp.candidates, comp.selected)
    text = "/" <> insert <> " "
    state = update_slash_completion(nil, state)

    if submit? do
      state |> set_model_input(text) |> AgentCommands.submit_slash_command(text)
    else
      sync_mention_to_buffer(state, text, 0, String.length(text))
    end
  end

  @spec current_model_lookup?(model_lookup()) :: boolean()
  defp current_model_lookup?({:resident, session, token, _entries}),
    do: Session.model_discovery_current?(session, token)

  defp current_model_lookup?(_lookup), do: true

  @spec accept_slash_completion(state(), map(), boolean()) :: state()
  defp accept_slash_completion(state, comp, run?) do
    case Enum.at(comp.candidates, comp.selected) do
      nil ->
        update_panel(state, fn p -> %{p | mention_completion: nil} end)

      insert ->
        run_level? = run? and SlashCommand.thinking_argument_input?(comp.prefix)

        state =
          if run_level? and is_pid(state.workspace.agent_ui.panel.history_preview),
            do: update_slash_completion(nil, state),
            else: replace_slash_input(state, comp, insert)

        if run_level?,
          do: AgentCommands.submit_slash_command(state, "/" <> insert),
          else: state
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

    case insert do
      "model" -> refresh_model_argument(state)
      "thinking" -> trigger_slash_completion(state)
      _other -> state
    end
  end

  @spec mention_insert_char(state(), String.t()) :: state()
  defp mention_insert_char(state, char) when char in [" ", "\t"] do
    state = maybe_lock_mention_before_delimiter(state, 0)
    state = update_panel(state, fn p -> %{p | mention_completion: nil} end)
    AgentCommands.input_char(state, char)
  end

  defp mention_insert_char(state, char) do
    state
    |> AgentCommands.input_char(char)
    |> refresh_file_mention_after_edit(char)
  end

  @spec should_trigger_mention?(state()) :: boolean()
  defp should_trigger_mention?(state) do
    panel = state.workspace.agent_ui.panel
    full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")
    {line, col} = input_grapheme_cursor(panel, full_text)
    FileMention.should_trigger_at?(full_text, line, col)
  end

  @spec input_grapheme_cursor(Panel.t(), String.t()) :: {non_neg_integer(), non_neg_integer()}
  defp input_grapheme_cursor(panel, full_text) do
    {line, byte_col} = MingaEditor.Agent.PromptBuffer.input_cursor(panel)
    {line, FileMention.byte_col_to_grapheme_col(full_text, line, byte_col)}
  end

  @doc "Recomputes cached plain-text mention statuses for the composer draft against the conversation's catalog."
  @spec refresh_mention_statuses(state()) :: state()
  def refresh_mention_statuses(state) do
    panel = state.workspace.agent_ui.panel
    maybe_update_mention_statuses(state, panel)
  end

  @spec maybe_update_mention_statuses(state(), Panel.t()) :: state()
  defp maybe_update_mention_statuses(state, %{prompt_buffer: buf} = panel) when is_pid(buf) do
    full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")
    statuses = MentionSignals.mention_statuses(state, full_text)

    if statuses == panel.mention_statuses do
      state
    else
      update_panel(state, fn p -> %{p | mention_statuses: statuses} end)
    end
  end

  defp maybe_update_mention_statuses(state, _panel), do: state

  @spec start_mention_completion(state()) :: state()
  defp start_mention_completion(state) do
    {files, signals} = mention_sources(state)
    panel = state.workspace.agent_ui.panel
    full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")
    {line, col} = input_grapheme_cursor(panel, full_text)
    completion = MentionCompletion.new(files, signals, line, max(col - 1, 0))
    state = update_panel(state, fn p -> %{p | mention_completion: completion} end)
    refresh_mention_statuses(state)
  end

  # The invoking conversation's files and ranking signals, read without disk I/O.
  @spec mention_sources(state()) :: {[String.t()], MentionRanking.Signals.t()}
  defp mention_sources(state) do
    case MentionSignals.catalog(state) do
      {root, files} when is_binary(root) ->
        {files, MentionSignals.gather(state, root)}

      {_no_root, files} ->
        {files, %MentionRanking.Signals{}}
    end
  end

  @spec refresh_active_mention_from_buffer(state()) :: state()
  defp refresh_active_mention_from_buffer(state) do
    panel = state.workspace.agent_ui.panel
    comp = panel.mention_completion
    full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")
    {line, col} = input_grapheme_cursor(panel, full_text)

    case FileMention.mention_token_at_cursor(full_text, line, col, include_unclosed: true) do
      %{anchor_line: a_line, anchor_col: a_col, prefix: prefix} when is_map(comp) ->
        updated =
          comp
          |> Map.merge(%{anchor_line: a_line, anchor_col: a_col})
          |> MentionCompletion.update_prefix(prefix)

        state = update_panel(state, fn p -> %{p | mention_completion: updated} end)
        refresh_mention_statuses(state)

      _none ->
        state = update_panel(state, fn p -> %{p | mention_completion: nil} end)
        refresh_mention_statuses(state)
    end
  end

  @spec refresh_file_mention_after_edit(state(), String.t() | nil) :: state()
  defp refresh_file_mention_after_edit(state, typed_char) do
    panel = state.workspace.agent_ui.panel

    if is_pid(panel.prompt_buffer) and panel.input_focused and
         state.workspace.editing.mode in [:insert, :cua] do
      do_refresh_file_mention(state, panel, typed_char)
    else
      state
    end
  end

  @spec do_refresh_file_mention(state(), Panel.t(), String.t() | nil) :: state()
  defp do_refresh_file_mention(state, panel, typed_char) when typed_char in [" ", "\t", "\n"] do
    state = maybe_lock_mention_before_delimiter(state, -1)
    state = dismiss_file_mention_completion(state, panel)
    refresh_mention_statuses(state)
  end

  defp do_refresh_file_mention(state, panel, _typed_char) do
    full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")

    if :binary.match(full_text, "@") == :nomatch do
      state = dismiss_file_mention_completion(state, panel)
      refresh_mention_statuses(state)
    else
      {line, col} = input_grapheme_cursor(panel, full_text)

      case FileMention.mention_token_at_cursor(full_text, line, col, include_unclosed: true) do
        nil ->
          state = dismiss_file_mention_completion(state, panel)
          refresh_mention_statuses(state)

        token ->
          state = handle_active_mention_token(state, panel, token)
          refresh_mention_statuses(state)
      end
    end
  end

  # Keep manual typing editable until a delimiter (`Space`/`Tab`/`Enter`) or explicit completion
  # acceptance commits the pill, so typing a longer unindexed sibling like `package.json.bak` never
  # locks `package.json` prematurely.
  @spec handle_active_mention_token(state(), Panel.t(), FileMention.token_at_cursor()) :: state()
  defp handle_active_mention_token(state, panel, token) do
    comp = ensure_mention_completion(state, panel.mention_completion, token)

    updated =
      comp
      |> Map.merge(%{anchor_line: token.anchor_line, anchor_col: token.anchor_col})
      |> MentionCompletion.update_prefix(token.prefix)

    update_panel(state, fn p -> %{p | mention_completion: updated} end)
  end

  @spec ensure_mention_completion(state(), map() | nil, FileMention.token_at_cursor()) :: map()
  defp ensure_mention_completion(_state, %{index: %MentionRanking.Index{}} = comp, _token),
    do: comp

  defp ensure_mention_completion(state, _other, token) do
    {files, signals} = mention_sources(state)
    MentionCompletion.new(files, signals, token.anchor_line, token.anchor_col)
  end

  @spec maybe_lock_mention_before_delimiter(state(), 0 | -1) :: state()
  defp maybe_lock_mention_before_delimiter(state, col_offset) do
    panel = state.workspace.agent_ui.panel

    if is_pid(panel.prompt_buffer) do
      full_text = Enum.join(MingaEditor.Agent.PromptBuffer.input_lines(panel), "\n")
      {line, col} = input_grapheme_cursor(panel, full_text)
      check_col = col + col_offset
      lock_mention_before_col(state, panel, full_text, line, check_col, col_offset == -1)
    else
      state
    end
  end

  @spec lock_mention_before_col(
          state(),
          Panel.t(),
          String.t(),
          non_neg_integer(),
          integer(),
          boolean()
        ) :: state()
  defp lock_mention_before_col(state, _panel, _full_text, _line, check_col, _advance?)
       when check_col <= 0,
       do: state

  defp lock_mention_before_col(state, panel, full_text, line, check_col, advance?) do
    case FileMention.mention_token_at_cursor(full_text, line, check_col, include_unclosed: true) do
      nil ->
        state

      token ->
        comp = ensure_mention_completion(state, panel.mention_completion, token)

        if exact_file_match?(Map.get(comp, :index), token.token) do
          lock_mention_token(state, token, normalize_mention_path(token.token), false, advance?)
        else
          state
        end
    end
  end

  @spec exact_file_match?(MentionRanking.Index.t() | nil, String.t()) :: boolean()
  defp exact_file_match?(%MentionRanking.Index{files: files}, path) do
    normalized = normalize_mention_path(path)

    normalized != "" and not MentionRanking.folder?(normalized) and
      MapSet.member?(files, normalized)
  end

  defp exact_file_match?(_index, _path), do: false

  @spec normalize_mention_path(String.t()) :: String.t()
  defp normalize_mention_path("./" <> rest), do: normalize_mention_path(rest)
  defp normalize_mention_path(path), do: path

  @spec dismiss_file_mention_completion(state(), Panel.t()) :: state()
  defp dismiss_file_mention_completion(state, %{mention_completion: %{index: _}}) do
    update_panel(state, fn p -> %{p | mention_completion: nil} end)
  end

  defp dismiss_file_mention_completion(state, _panel), do: state

  @spec lock_mention_token(
          state(),
          FileMention.token_at_cursor(),
          String.t(),
          boolean(),
          boolean()
        ) :: state()
  defp lock_mention_token(state, token, path, add_space?, advance_past_delimiter?) do
    case UIState.add_draft_file_mention(state.workspace.agent_ui, path) do
      {:ok, object_id, updated_ui} ->
        state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, updated_ui)
        panel = state.workspace.agent_ui.panel
        lines = MingaEditor.Agent.PromptBuffer.input_lines(panel)
        line = token.anchor_line
        current = Enum.at(lines, line, "")

        before = String.slice(current, 0, token.anchor_col)
        after_token = String.slice(current, token.end_col, String.length(current))

        spacer =
          if add_space? and not String.starts_with?(after_token, [" ", "\t"]),
            do: " ",
            else: ""

        marker = DraftFileMentions.marker(object_id)
        inserted = marker <> spacer
        new_line = before <> inserted <> after_token

        delimiter_advance = delimiter_advance(after_token, advance_past_delimiter?)

        new_byte_col = byte_size(before) + byte_size(inserted) + delimiter_advance
        new_lines = List.replace_at(lines, line, new_line)
        new_content = Enum.join(new_lines, "\n")

        state = sync_mention_to_buffer_bytes(state, new_content, line, new_byte_col)
        state = update_panel(state, fn p -> %{p | mention_completion: nil} end)
        refresh_mention_statuses(state)

      :exhausted ->
        update_panel(state, fn p -> %{p | mention_completion: nil} end)
    end
  end

  @spec delimiter_advance(String.t(), boolean()) :: 0 | 1
  defp delimiter_advance(<<ch, _::binary>>, true) when ch in [?\s, ?\t], do: 1
  defp delimiter_advance(_after_token, _advance_past_delimiter?), do: 0

  # Accepting a file replaces the whole `@...` token (including any suffix after the caret) with a
  # locked file-mention pill and closes the completion. Accepting a folder replaces the whole token
  # with `@path/` and keeps completing inside it.
  @spec accept_mention_completion(state()) :: state()
  defp accept_mention_completion(state) do
    comp = state.workspace.agent_ui.panel.mention_completion

    case MentionCompletion.selected_path(comp) do
      nil ->
        update_panel(state, fn p -> %{p | mention_completion: nil} end)

      path ->
        panel = state.workspace.agent_ui.panel
        lines = MingaEditor.Agent.PromptBuffer.input_lines(panel)
        full_text = Enum.join(lines, "\n")
        {cursor_line, cursor_col} = input_grapheme_cursor(panel, full_text)
        token = resolve_accept_token(full_text, cursor_line, cursor_col, comp)

        if MentionRanking.folder?(path) do
          accept_folder_completion(state, comp, lines, token, path)
        else
          lock_mention_token(state, token, path, true, false)
        end
    end
  end

  @spec resolve_accept_token(String.t(), non_neg_integer(), non_neg_integer(), map()) ::
          FileMention.token_at_cursor()
  defp resolve_accept_token(full_text, cursor_line, cursor_col, comp) do
    case FileMention.mention_token_at_cursor(full_text, cursor_line, cursor_col,
           include_unclosed: true
         ) do
      nil ->
        %{
          anchor_line: comp.anchor_line,
          anchor_col: comp.anchor_col,
          end_col: comp.anchor_col + 1 + String.length(comp.prefix),
          prefix: comp.prefix,
          token: comp.prefix
        }

      found ->
        found
    end
  end

  @spec accept_folder_completion(
          state(),
          map(),
          [String.t()],
          FileMention.token_at_cursor(),
          String.t()
        ) :: state()
  defp accept_folder_completion(state, comp, lines, token, path) do
    line = token.anchor_line
    current = Enum.at(lines, line, "")
    before = String.slice(current, 0, token.anchor_col)
    after_token = String.slice(current, token.end_col, String.length(current))
    new_line = before <> "@" <> path <> after_token
    new_byte_col = byte_size(before) + 1 + byte_size(path)
    new_lines = List.replace_at(lines, line, new_line)
    new_content = Enum.join(new_lines, "\n")

    state = sync_mention_to_buffer_bytes(state, new_content, line, new_byte_col)

    next =
      comp
      |> Map.merge(%{anchor_line: line, anchor_col: token.anchor_col})
      |> MentionCompletion.update_prefix(path)

    update_panel(state, fn p -> %{p | mention_completion: next} end)
  end

  @spec sync_mention_to_buffer_bytes(state(), String.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp sync_mention_to_buffer_bytes(state, content, line, byte_col) do
    state = update_agent_ui(state, &MingaEditor.Agent.PromptBuffer.adopt_history/1)
    panel = state.workspace.agent_ui.panel

    if is_pid(panel.prompt_buffer) do
      Buffer.replace_content(panel.prompt_buffer, content)
      Buffer.move_to(panel.prompt_buffer, {line, byte_col})
    end

    state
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
    state = update_agent_ui(state, &MingaEditor.Agent.PromptBuffer.adopt_history/1)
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
