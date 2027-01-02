defmodule MingaEditor.TabWorkflow do
  @moduledoc """
  External and presentation workflow around pure root tab transitions.

  Ordinary tab navigation restores source and window focus. A named conversation keeps its UI outside the tab.
  """

  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.HighlightSync
  alias MingaEditor.NativeIPC.NavigationFinalizer
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker.AgentChecklistSource
  alias MingaEditor.UI.Picker.AgentDraftAttachmentSource
  alias MingaEditor.UI.Picker.AgentHistorySource
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource

  @opaque staged_switch ::
            {:unchanged, EditorState.t()}
            | {:switched, EditorState.t(), pid() | nil, Launchpad.t() | nil}

  @doc "Switches tabs and performs the external work requested by the pure transition result."
  @spec switch(EditorState.t(), Tab.id()) :: EditorState.t()
  def switch(%EditorState{} = state, target_id) do
    state = ShellWorkflow.ensure_available(state)

    case switch_target(state, target_id) do
      :unchanged ->
        case Runtime.active_tab(state.shell_runtime) do
          %Tab{id: ^target_id} -> ConversationWorkflow.rejoin_focused(state)
          _tab -> state
        end

      :accepted ->
        old_buffer = state.workspace.buffers.active
        old_launchpad = state.workspace.launchpad

        {transitioned, {:switched, %Tab{}}} =
          EditorState.switch_tab(TaskReviewWorkflow.clear_open(state), target_id)

        Launchpad.maybe_release_git_watches(
          old_launchpad,
          transitioned.workspace.launchpad,
          transitioned.extension_surfaces.events_registry
        )

        transitioned =
          transitioned
          |> finish_switch()
          |> HighlightSync.ensure_active_buffer_presentation(old_buffer)

        transitioned
        |> InFileReview.resume_ready()
        |> TaskReviewWorkflow.resume()
    end
  end

  @doc "Shows project Home without transferring the conversation's presentation into a tab."
  @spec leave_to_home(EditorState.t()) :: EditorState.t()
  def leave_to_home(%EditorState{} = state) do
    state
    |> ShellWorkflow.ensure_available()
    |> TaskReviewWorkflow.clear_open()
    |> EditorState.show_home()
    |> collect_buffer_cursors_async()
    |> MingaEditor.Agent.ConnectionSetup.retire_prompt()
    |> ProjectMove.retire_confirm_prompt()
  end

  @spec collect_buffer_cursors_async(EditorState.t()) :: EditorState.t()
  defp collect_buffer_cursors_async(
         %EditorState{workspace: %{launchpad: %Launchpad{snapshot_ref: home_ref}}} = state
       )
       when is_reference(home_ref) do
    if Process.whereis(Minga.Eval.TaskSupervisor) do
      editor = self()
      identities = state.buffer_lifecycle.file_identities

      for {pid, _source} <- identities.by_pid,
          is_pid(pid),
          paths = MingaEditor.State.BufferLifecycle.FileIdentities.local_paths(identities, pid),
          paths != [] do
        spawn_cursor_snapshot_task(editor, home_ref, pid, paths)
      end
    end

    state
  end

  defp collect_buffer_cursors_async(state), do: state

  @spec spawn_cursor_snapshot_task(pid(), reference(), pid(), [String.t()]) :: :ok
  defp spawn_cursor_snapshot_task(editor, home_ref, pid, paths) do
    Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn ->
      if line = safe_buffer_cursor_line(pid) do
        send(editor, {:home_cursor_snapshot, home_ref, paths, line})
      end
    end)

    :ok
  end

  @spec safe_buffer_cursor_line(pid()) :: non_neg_integer() | nil
  defp safe_buffer_cursor_line(pid) when is_pid(pid) do
    {line, _col} = Minga.Buffer.cursor(pid)
    line
  catch
    :exit, _ -> nil
  end

  @doc "Stages the pure root transition for an already validated tab target."
  @spec stage_switch(EditorState.t(), Tab.id()) :: staged_switch()
  def stage_switch(%EditorState{} = state, target_id) do
    case switch_target(state, target_id) do
      :unchanged ->
        {:unchanged, state}

      :accepted ->
        old_buffer = state.workspace.buffers.active
        old_launchpad = state.workspace.launchpad

        {transitioned, {:switched, %Tab{}}} =
          EditorState.switch_tab(TaskReviewWorkflow.clear_open(state), target_id)

        {:switched, transitioned, old_buffer, old_launchpad}
    end
  end

  @doc "Returns the effect-free state produced by a staged tab switch."
  @spec staged_state(staged_switch()) :: EditorState.t()
  def staged_state({:unchanged, state}), do: state
  def staged_state({:switched, state, _old_buffer, _old_launchpad}), do: state

  @doc "Runs the presentation effects for an accepted staged switch."
  @spec commit_staged_switch(staged_switch(), EditorState.t()) :: EditorState.t()
  def commit_staged_switch({:unchanged, _staged_state}, %EditorState{} = accepted_state),
    do: accepted_state

  def commit_staged_switch(
        {:switched, _staged_state, old_buffer, old_launchpad},
        %EditorState{} = accepted_state
      ) do
    Launchpad.maybe_release_git_watches(
      old_launchpad,
      accepted_state.workspace.launchpad,
      accepted_state.extension_surfaces.events_registry
    )

    accepted_state
    |> NavigationFinalizer.run(:tab_presentation, &finish_switch/1)
    |> NavigationFinalizer.run(
      :tab_highlight,
      &HighlightSync.ensure_active_buffer_presentation(&1, old_buffer)
    )
  end

  @spec finish_switch(EditorState.t()) :: EditorState.t()
  defp finish_switch(state) do
    state
    |> ConversationWorkflow.rejoin_focused()
    |> ModalWorkflow.dismiss_if_stale()
    |> ProjectMove.retire_confirm_prompt()
    |> ProjectMove.resume_pending_confirm(notify_if_blocked?: true)
    |> NoticeWorkflow.reconcile_source()
    |> TraditionalWorkflow.install_agent_spinner_stop()
    |> MingaEditor.Agent.SubagentPeekWorkflow.resume_in_workspace()
    |> AgentHistorySource.dismiss_if_stale()
    |> AgentChecklistSource.dismiss_if_stale()
    |> MingaEditor.UI.Picker.AgentBranchTurnSource.dismiss_if_stale()
    |> AgentDraftAttachmentSource.dismiss_if_stale()
    |> AgentRetainedOutputSource.dismiss_if_stale()
    |> MingaEditor.UI.Picker.DirectorySource.dismiss_if_stale()
    |> maybe_restart_incoming_spinner()
  end

  @spec switch_target(EditorState.t(), Tab.id()) :: :accepted | :unchanged
  defp switch_target(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}},
         target_id
       ) do
    case TraditionalState.tab_bar(shell_state) do
      %TabBar{active_id: ^target_id} ->
        :unchanged

      %TabBar{} = tab_bar ->
        case TabBar.get(tab_bar, target_id) do
          %Tab{} -> :accepted
          nil -> :unchanged
        end

      nil ->
        :unchanged
    end
  end

  defp switch_target(%EditorState{}, _target_id), do: :unchanged

  @spec maybe_restart_incoming_spinner(EditorState.t()) :: EditorState.t()
  defp maybe_restart_incoming_spinner(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}} = state
       ) do
    agent = TraditionalState.agent(shell_state)

    if AgentState.busy?(agent) and agent.spinner_timer == nil do
      TraditionalWorkflow.install_agent_spinner_start(state)
    else
      state
    end
  end

  defp maybe_restart_incoming_spinner(%EditorState{} = state), do: state
end
