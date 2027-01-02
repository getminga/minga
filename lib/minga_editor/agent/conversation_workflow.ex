defmodule MingaEditor.Agent.ConversationWorkflow do
  @moduledoc "Opens and closes a named conversation without replacing the editor's source tree."

  alias MingaEditor.Agent.{
    Arrival,
    ConversationRestore,
    ProjectMove,
    PromptBuffer,
    SubagentPeekWorkflow
  }

  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Commands.Agent
  alias MingaEditor.Layout
  alias MingaEditor.LayoutPreset
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, TaskReviewWorkflow, Workflow}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, Tab, TabBar, Windows}
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.{Window, WindowFocus}

  @type arrival :: :fetch | :remote_snapshot

  @spec open(EditorState.t(), Conversation.id(), arrival()) :: EditorState.t()
  def open(%EditorState{} = state, id, arrival \\ :fetch) do
    with {:ok, _conversation} <- Conversations.fetch(state, id),
         {mounted, {window, _}, placement} <- find_or_split(state, id),
         {:ok, focused} <- WindowFocus.focus_result(mounted, window, arrival) do
      focused = fill_window(focused, window, placement)

      if mounted.workspace.windows.active == window,
        do: activate(focused, id, arrival),
        else: focused
    else
      _unavailable -> unavailable(state)
    end
  end

  @spec find_or_split(EditorState.t(), Conversation.id()) ::
          {EditorState.t(), {Window.id(), Window.t()} | nil, :mounted | :found}
  defp find_or_split(state, id) do
    case Windows.find_conversation(state.workspace.windows, id) do
      nil ->
        # The semantic transcript and composer have one presentation. Swap only
        # that pane when another conversation is chosen; never rebuild the source tree.
        filled? = visible_fills_editor?(state)
        state = close_visible(state, :replace)
        state = state |> LayoutPreset.apply(:agent_right, id) |> Layout.fit_windows()
        state = if filled?, do: fill_editor(state, id), else: state
        {state, Windows.find_conversation(state.workspace.windows, id), :mounted}

      found ->
        {state, found, :found}
    end
  end

  @doc "Gives the conversation's pane the whole editor area, hiding the other panes while it has focus."
  @spec fill_editor(EditorState.t(), Conversation.id()) :: EditorState.t()
  def fill_editor(%EditorState{workspace: %{windows: windows}} = state, id) do
    case Windows.find_conversation(windows, id) do
      {window_id, _window} ->
        windows = Windows.fill_editor(windows, window_id)

        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
        |> Layout.fit_windows()

      nil ->
        state
    end
  end

  @spec visible_fills_editor?(EditorState.t()) :: boolean()
  defp visible_fills_editor?(%EditorState{last_conversation: id, workspace: %{windows: windows}})
       when is_binary(id) do
    match?({_, %Window{fills_editor: true}}, Windows.find_conversation(windows, id))
  end

  defp visible_fills_editor?(_state), do: false

  # A conversation launched from a pane with no file takes that pane's place, once focus has left it.
  @spec fill_window(EditorState.t(), Window.id(), :mounted | :found) :: EditorState.t()
  defp fill_window(state, window, :mounted),
    do: state |> LayoutPreset.fill_empty_launcher(window) |> Layout.fit_windows()

  defp fill_window(state, _window, :found), do: state

  @doc "Mounts or focuses conversation `id` inside a background tab without touching the active workspace."
  @spec open_in_background_tab(EditorState.t(), Tab.id(), Conversation.id()) :: EditorState.t()
  def open_in_background_tab(%EditorState{} = state, tab_id, id)
      when is_integer(tab_id) and is_binary(id) do
    with {:ok, _conversation} <- Conversations.fetch(state, id),
         %TabBar{active_id: active_id} = tab_bar when active_id != tab_id <-
           Runtime.traditional_tab_bar(state.shell_runtime),
         %Tab{context: context} <- TabBar.get(tab_bar, tab_id) do
      bg_state =
        state
        |> EditorState.restore_tab_context(context)
        |> mount_conversation_in_workspace(id)

      new_context = TabContext.snapshot(bg_state.workspace)
      EditorState.install_background_tab_context(state, tab_id, new_context)
    else
      _unavailable -> state
    end
  end

  @spec mount_conversation_in_workspace(EditorState.t(), Conversation.id()) :: EditorState.t()
  defp mount_conversation_in_workspace(%EditorState{} = bg_state, id) do
    case Windows.find_conversation(bg_state.workspace.windows, id) do
      {win_id, _window} ->
        windows = Windows.set_active(bg_state.workspace.windows, win_id)
        ws = SessionState.set_windows(bg_state.workspace, windows)
        %{bg_state | workspace: SessionState.set_keymap_scope(ws, :agent)}

      nil ->
        mount_fresh_conversation_in_workspace(bg_state, id)
    end
  end

  @spec mount_fresh_conversation_in_workspace(EditorState.t(), Conversation.id()) ::
          EditorState.t()
  defp mount_fresh_conversation_in_workspace(bg_state, id) do
    existing_chat =
      Enum.find(bg_state.workspace.windows.map, fn
        {_win_id, %Window{content: {:agent_chat, _}}} -> true
        _other -> false
      end)

    filled? = match?({_win_id, %Window{fills_editor: true}}, existing_chat)

    bg_state =
      case existing_chat do
        {old_win_id, old_win} ->
          remove_background_conversation_window(bg_state, old_win_id, old_win)

        nil ->
          bg_state
      end

    mounted = bg_state |> LayoutPreset.apply(:agent_right, id) |> Layout.fit_windows()

    case Windows.find_conversation(mounted.workspace.windows, id) do
      {new_win_id, _window} ->
        windows = Windows.set_active(mounted.workspace.windows, new_win_id)
        ws = SessionState.set_windows(mounted.workspace, windows)
        focused = %{mounted | workspace: SessionState.set_keymap_scope(ws, :agent)}

        focused = focused |> LayoutPreset.fill_empty_launcher(new_win_id) |> Layout.fit_windows()
        if filled?, do: fill_editor(focused, id), else: focused

      nil ->
        mounted
    end
  end

  @spec remove_background_conversation_window(EditorState.t(), Window.id(), Window.t()) ::
          EditorState.t()
  defp remove_background_conversation_window(bg_state, old_win_id, old_win) do
    bg_state = remove_background_child_windows(bg_state, old_win_id)

    bg_state =
      if Windows.first_ordinary(bg_state.workspace.windows) == nil do
        case mount_source(bg_state, old_win_id) do
          {:ok, mounted, _source} -> mounted
          :error -> bg_state
        end
      else
        bg_state
      end

    bg_state =
      if bg_state.workspace.windows.active == old_win_id do
        case return_window(bg_state.workspace.windows, old_win.launched_from) do
          target when is_integer(target) ->
            windows = Windows.set_active(bg_state.workspace.windows, target)
            %{bg_state | workspace: SessionState.set_windows(bg_state.workspace, windows)}

          nil ->
            bg_state
        end
      else
        bg_state
      end

    remove(bg_state, old_win_id)
  end

  @spec remove_background_child_windows(EditorState.t(), Window.id()) :: EditorState.t()
  defp remove_background_child_windows(bg_state, parent_id) do
    child_ids =
      for {win_id, %Window{content: {:subagent_peek, {^parent_id, _}}}} <-
            bg_state.workspace.windows.map,
          do: win_id

    Enum.reduce(child_ids, bg_state, &remove(&2, &1))
  end

  @doc "Installs the focused conversation's presentation and starts its ordered arrival."
  @spec activate(EditorState.t(), Conversation.id(), arrival()) :: EditorState.t()
  def activate(state, id, arrival \\ :fetch)

  def activate(%EditorState{last_conversation: id} = state, id, arrival) do
    case {arrival, state.agent_connection.arrival, Conversations.fetch(state, id)} do
      {:fetch, nil, {:ok, %Conversation{} = conv}} ->
        activate_current(state, id, conv, arrival)

      _other ->
        resume_pending_move(state, id)
    end
  end

  def activate(%EditorState{} = state, id, arrival) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{session: session, ui: ui, remote_session: remote, remote_driver: driver}} ->
        install_and_arrive(state, id, session, ui, remote, driver, arrival)

      :error ->
        state
    end
  end

  @spec activate_current(EditorState.t(), Conversation.id(), Conversation.t(), arrival()) ::
          EditorState.t()
  defp activate_current(state, id, %Conversation{session: session, ui: ui} = conv, arrival) do
    lifecycle = state.workspace.agent_ui.chat_lifecycle
    bound? = execution_session_bound?(state, session)

    cond do
      rearrive_needed?(lifecycle, conv, bound?) ->
        install_and_arrive(
          state,
          id,
          session,
          ui,
          conv.remote_session,
          conv.remote_driver,
          arrival
        )

      transcript_sync_needed?(lifecycle, conv, bound?, state.workspace.agent_ui.panel) ->
        state
        |> AgentLifecycle.sync_transcript()
        |> resume_pending_move(id)

      true ->
        resume_pending_move(state, id)
    end
  end

  @spec rearrive_needed?(term(), Conversation.t(), boolean()) :: boolean()
  defp rearrive_needed?(
         :unavailable,
         %Conversation{session: session, remote_session: remote},
         _bound?
       ),
       do: is_pid(session) or not is_nil(remote)

  # A source-only tab keeps last_conversation even if a reconnected attachment still owes its replay.
  defp rearrive_needed?(
         _lifecycle,
         %Conversation{
           remote_session: %{connection_status: :connected},
           pending_catchup_events: [_ | _]
         },
         _bound?
       ),
       do: true

  defp rearrive_needed?(lifecycle, %Conversation{session: session}, bound?)
       when is_pid(session),
       do: lifecycle != {:conversation, session} or not bound?

  defp rearrive_needed?(_lifecycle, _conv, _bound?), do: false

  @spec transcript_sync_needed?(
          term(),
          Conversation.t(),
          boolean(),
          MingaEditor.Agent.UIState.Panel.t()
        ) :: boolean()
  defp transcript_sync_needed?(
         {:conversation, session},
         %Conversation{session: session, remote_session: nil},
         true,
         %{transcript: %{index: nil}}
       )
       when is_pid(session),
       do: true

  defp transcript_sync_needed?(_lifecycle, _conv, _bound?, _panel), do: false

  @spec resume_pending_move(EditorState.t(), Conversation.id()) :: EditorState.t()
  defp resume_pending_move(state, id) do
    state
    |> ProjectMove.retire_confirm_prompt()
    |> ProjectMove.resync_pending_folder(id)
    |> ProjectMove.resume_pending_confirm(notify_if_blocked?: true)
  end

  @spec execution_session_bound?(EditorState.t(), pid() | nil) :: boolean()
  defp execution_session_bound?(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}},
         session
       ),
       do: TraditionalState.agent(shell_state).session == session

  defp execution_session_bound?(%EditorState{}, _session), do: true

  @spec install_and_arrive(
          EditorState.t(),
          Conversation.id(),
          pid() | nil,
          MingaEditor.Agent.UIState.t(),
          term(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          arrival()
        ) :: EditorState.t()
  defp install_and_arrive(state, id, session, ui, remote, driver, arrival) do
    state =
      state
      |> Arrival.cancel()
      |> Workflow.install_agent_spinner_stop()
      |> Workflow.install_agent_cache_reset()
      |> Conversations.remember(id)
      |> ProjectMove.retire_confirm_prompt()
      |> Workflow.install_agent_ui(PromptBuffer.ensure(ui))

    state =
      cond do
        arrival == :remote_snapshot ->
          state

        viewer_remote?(remote, driver, session) ->
          state
          |> AgentLifecycle.rebuild_agent_from_session(session)
          |> AgentLifecycle.sync_transcript()

        remote != nil ->
          ConversationRestore.refresh(state, remote)

        is_pid(session) ->
          Arrival.start(state, id, session)

        true ->
          state
      end

    state
    |> ProjectMove.resync_pending_folder(id)
    |> ProjectMove.resume_pending_confirm(notify_if_blocked?: true)
  end

  @spec viewer_remote?(
          term(),
          MingaEditor.Remote.SessionClient.Attachment.t() | nil,
          pid() | nil
        ) :: boolean()
  defp viewer_remote?(%{connection_status: :connected, activation: :idle}, nil, session)
       when is_pid(session),
       do: true

  defp viewer_remote?(_remote, _driver, _session), do: false

  @doc "Rejoins the conversation named by a restored window, if it has focus."
  @spec rejoin_focused(EditorState.t()) :: EditorState.t()
  def rejoin_focused(%EditorState{} = state) do
    case Conversations.focused_id(state) do
      nil -> state
      id -> activate(state, id)
    end
    |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
    |> ProjectMove.retire_confirm_prompt()
    |> ProjectMove.resume_pending_confirm(notify_if_blocked?: true)
  end

  @spec close_visible(EditorState.t()) :: EditorState.t()
  def close_visible(%EditorState{} = state), do: close_visible(state, :close)

  @doc "Closes the window showing conversation `id`, regardless of `last_conversation`."
  @spec close_conversation(EditorState.t(), Conversation.id()) :: EditorState.t()
  def close_conversation(%EditorState{} = state, id) when is_binary(id),
    do: close_conversation(state, id, :close)

  @spec close_visible(EditorState.t(), :close | :replace) :: EditorState.t()
  defp close_visible(%EditorState{last_conversation: id} = state, intent) when is_binary(id),
    do: close_conversation(state, id, intent)

  defp close_visible(%EditorState{} = state, _intent), do: state

  @spec close_conversation(EditorState.t(), Conversation.id(), :close | :replace) ::
          EditorState.t()
  defp close_conversation(%EditorState{} = state, id, intent) when is_binary(id) do
    case Windows.find_conversation(state.workspace.windows, id) do
      {window_id, window} ->
        state
        |> MingaEditor.Commands.RemoteHosts.abandon(id)
        |> close_window(window_id, window.launched_from, intent)

      nil ->
        state
    end
  end

  @spec close_window(EditorState.t(), Window.id(), Window.id() | nil, :close | :replace) ::
          EditorState.t()
  defp close_window(state, window_id, launching_id, intent) do
    state =
      state
      |> SubagentPeekWorkflow.close_for_parent(window_id)
      |> TaskReviewWorkflow.close_for_parent(window_id)

    case state.workspace.windows.active do
      ^window_id ->
        state |> Agent.scope_unfocus_input() |> return_and_remove(window_id, launching_id, intent)

      _source when intent == :replace ->
        # An explicit switch opens the next conversation from the currently focused pane.
        state |> keep_ordinary_pane(window_id, launching_id) |> remove(window_id)

      _source ->
        return_and_remove(state, window_id, launching_id, intent)
    end
  end

  @spec return_and_remove(EditorState.t(), Window.id(), Window.id() | nil, :close | :replace) ::
          EditorState.t()
  defp return_and_remove(state, window_id, launching_id, intent) do
    case return_window(state.workspace.windows, launching_id) do
      nil -> return_to_empty_pane(state, window_id, intent)
      source -> focus_and_remove(state, source, window_id)
    end
  end

  # A conversation that fills the window gives back the empty pane it replaced, under the same id, which
  # shows the home the workspace still holds. Focus moves the ordinary way first, so leaving the
  # conversation runs as it does beside a file.
  @spec return_to_empty_pane(EditorState.t(), Window.id(), :close | :replace) :: EditorState.t()
  defp return_to_empty_pane(state, window_id, intent) do
    case mount_source(state, window_id) do
      {:ok, mounted, source} ->
        mounted
        |> focus_and_remove(source, window_id)
        |> home_after(intent)
        |> MingaEditor.Agent.ConnectionSetup.retire_prompt()

      :error ->
        state
    end
  end

  # A conversation that fills the window may be the only ordinary pane, for example while a popup has focus.
  # It gives its empty pane back before it goes, so the next conversation has a pane to open from.
  @spec keep_ordinary_pane(EditorState.t(), Window.id(), Window.id() | nil) :: EditorState.t()
  defp keep_ordinary_pane(state, window_id, launching_id) do
    with nil <- return_window(state.workspace.windows, launching_id),
         {:ok, mounted, _source} <- mount_source(state, window_id) do
      mounted
    else
      _kept -> state
    end
  end

  @spec focus_and_remove(EditorState.t(), Window.id(), Window.id()) :: EditorState.t()
  defp focus_and_remove(state, source, window_id) do
    case WindowFocus.focus_result(state, source) do
      {:ok, focused} -> remove(focused, window_id)
      {:error, _reason} -> state
    end
  end

  # With no home left to show, closing enters a fresh home, as it always has.
  # A replaced conversation keeps the workspace as it is, because the next conversation takes the pane at once.
  @spec home_after(EditorState.t(), :close | :replace) :: EditorState.t()
  defp home_after(%EditorState{workspace: %{launchpad: nil}} = state, :close) do
    %{state | workspace: SessionState.enter_home(state.workspace, [])}
    |> MingaEditor.State.Launchpad.refresh_readiness()
  end

  defp home_after(state, _intent), do: state

  @doc """
  Focuses the conversation's source without closing the conversation or moving its cursor.

  A conversation that fills the window has no pane to return to, so it first gets back the empty pane it replaced, on its left. A file opened from it then shows beside the conversation, as it does when the conversation was opened beside a file.
  """
  @spec focus_source(EditorState.t()) :: EditorState.t()
  def focus_source(%EditorState{last_conversation: id} = state) when is_binary(id),
    do: focus_source(state, id)

  def focus_source(%EditorState{} = state), do: state

  @doc "Focuses the source pane for conversation `id`, regardless of `last_conversation`."
  @spec focus_source(EditorState.t(), Conversation.id()) :: EditorState.t()
  def focus_source(%EditorState{workspace: %{windows: windows}} = state, id)
      when is_binary(id) do
    with {conversation, window} <- Windows.find_conversation(windows, id),
         {:ok, state, source} <- source_pane(state, conversation, window) do
      state |> Agent.scope_unfocus_input() |> WindowFocus.focus(source)
    else
      _missing -> state
    end
  end

  @spec source_pane(EditorState.t(), Window.id(), Window.t()) ::
          {:ok, EditorState.t(), Window.id()} | :error
  defp source_pane(state, conversation, window) do
    case return_window(state.workspace.windows, window.launched_from) do
      nil -> mount_source(state, conversation)
      source -> {:ok, state, source}
    end
  end

  @doc "Mounts an empty pane beside a conversation that fills the window, for a file opened from it."
  @spec mount_source(EditorState.t(), Window.id()) :: {:ok, EditorState.t(), Window.id()} | :error
  def mount_source(%EditorState{} = state, conversation) do
    case LayoutPreset.mount_source(state, conversation) do
      {:ok, state, source} -> {:ok, Layout.fit_windows(state), source}
      :error -> :error
    end
  end

  @doc "Chooses the recorded launcher if it is ordinary, or the first ordinary pane."
  @spec return_window(Windows.t(), Window.id() | nil) :: Window.id() | nil
  def return_window(windows, launching_id) do
    case Windows.fetch(windows, launching_id) do
      {:ok, window} ->
        if Windows.ordinary?(window), do: launching_id, else: Windows.first_ordinary(windows)

      :error ->
        Windows.first_ordinary(windows)
    end
  end

  @spec remove(EditorState.t(), Window.id()) :: EditorState.t()
  defp remove(state, window) do
    case Windows.remove_window(state.workspace.windows, window) do
      {:ok, windows} ->
        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
        |> Layout.fit_windows()
        |> ProjectMove.retire_confirm_prompt()

      :error ->
        state
    end
  end

  @spec unavailable(EditorState.t()) :: EditorState.t()
  def unavailable(%EditorState{} = state),
    do: NoticeWorkflow.publish(state, "That conversation is unavailable")
end
