defmodule MingaEditor.Input.Interrupt do
  @moduledoc """
  Ctrl-G interrupt handler. First handler in the input stack.

  Cancels transient input, blurs focused owners without hiding durable
  surfaces, resets mode state, and derives the surviving keymap scope from
  the active window.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.QueueWorkflow
  alias MingaEditor.ChangeRecorder
  alias MingaEditor.CommandFindingsWorkflow
  alias MingaEditor.Editing
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Input.CUA.TUISpaceLeader
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.PickerUI
  alias MingaEditor.PromptUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.WhichKey
  alias MingaEditor.VimState
  alias Minga.Mode

  @ctrl MingaEditor.Input.mod_ctrl()

  @doc "Matches the physical Control-G chord and legacy BEL input, with no extra modifiers."
  defguard is_interrupt_key(codepoint, modifiers)
           when (codepoint == ?g and modifiers == @ctrl) or
                  (codepoint == 7 and modifiers == 0)

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:conflict, %{buffer: buf}}}}} = state,
        codepoint,
        modifiers
      )
      when is_interrupt_key(codepoint, modifiers) do
    if live_conflict_buffer?(buf),
      do: {:handled, state},
      else: {:handled, interrupt(state)}
  end

  def handle_key(
        %{session: %{pending_quit: %MingaEditor.State.QuitPrompt{}}} = state,
        codepoint,
        modifiers
      )
      when is_interrupt_key(codepoint, modifiers) do
    {:passthrough, state}
  end

  def handle_key(state, codepoint, modifiers) when is_interrupt_key(codepoint, modifiers) do
    {:handled, interrupt(state)}
  end

  def handle_key(state, _codepoint, _modifiers), do: {:passthrough, state}

  @doc "Resets transient editor state to a known-good baseline."
  @spec interrupt(EditorState.t()) :: EditorState.t()
  def interrupt(%{shell_runtime: %{state: %{modal: {:conflict, %{buffer: buf}}}}} = state) do
    if live_conflict_buffer?(buf) do
      state
    else
      state
      |> ModalWorkflow.resolve_conflict(buf, resume_pending_confirm?: false)
      |> NoticeWorkflow.dismiss()
      |> run_interrupt()
      |> FileEventHandler.recheck_deferred_conflicts()
    end
  end

  def interrupt(%{shell_runtime: %{state: %{modal: {:picker, _}}}} = state),
    do: state |> ExtensionShortcuts.clear_prefix() |> PickerUI.cancel()

  def interrupt(%{shell_runtime: %{state: %{modal: {:onboarding, _}}}} = state) do
    {ExtensionShortcuts.clear_prefix(state), []}
    |> maybe_clear_status()
    |> maybe_dismiss_modal()
    |> maybe_clear_whichkey()
    |> maybe_reset_focus_owners()
    |> maybe_reset_mode()
    |> maybe_derive_scope()
    |> maybe_clear_agent_prefix()
    |> log_resets()
  end

  def interrupt(state), do: run_interrupt(state)

  @spec live_conflict_buffer?(term()) :: boolean()
  defp live_conflict_buffer?(buf) when is_pid(buf), do: Process.alive?(buf)
  defp live_conflict_buffer?(_buf), do: false

  @spec run_interrupt(EditorState.t()) :: EditorState.t()
  defp run_interrupt(state) do
    {ExtensionShortcuts.clear_prefix(state), []}
    |> maybe_dismiss_modal()
    |> maybe_clear_whichkey()
    |> maybe_reset_focus_owners()
    |> maybe_reset_mode()
    |> maybe_derive_scope()
    |> maybe_clear_agent_prefix()
    |> maybe_clear_status()
    |> log_resets()
    |> CommandFindingsWorkflow.interrupt()
  end

  defp maybe_derive_scope({%{workspace: %{keymap_scope: current_scope}} = state, resets} = reset) do
    scope = SessionState.scope_for_active_window(state.workspace)

    if current_scope == scope do
      reset
    else
      {%{state | workspace: SessionState.set_keymap_scope(state.workspace, scope)},
       ["scope #{current_scope} → #{scope}" | resets]}
    end
  end

  defp maybe_reset_focus_owners({state, resets} = reset) do
    new_state =
      state
      |> maybe_cancel_space_leader()
      |> maybe_blur_drawer()
      |> maybe_blur_sessions_sidebar()
      |> QueueWorkflow.blur()
      |> maybe_blur_agent_prompt()
      |> maybe_unfocus_file_tree()
      |> maybe_clear_sidebar_focus()

    if new_state == state, do: reset, else: {new_state, ["focus owners reset" | resets]}
  end

  defp maybe_cancel_space_leader(
         %{shell_runtime: %{state: %TraditionalState{} = shell_state}} = state
       ) do
    if TraditionalState.space_leader_pending?(shell_state) or
         TraditionalState.space_leader_timer(shell_state) != nil,
       do: TUISpaceLeader.cancel(state),
       else: state
  end

  defp maybe_cancel_space_leader(state), do: state

  defp maybe_blur_drawer(%{shell_runtime: %{state: %TraditionalState{} = shell_state}} = state) do
    if TraditionalState.drawers(shell_state).focused?,
      do: %{state | shell_runtime: Runtime.blur_drawer(state.shell_runtime)},
      else: state
  end

  defp maybe_blur_drawer(state), do: state

  defp maybe_blur_sessions_sidebar(%EditorState{} = state) do
    SessionsSidebarWorkflow.release(state)
  end

  defp maybe_blur_agent_prompt(
         %{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state
       ) do
    Workflow.install_agent_ui(
      state,
      PromptBuffer.set_input_focused(state.workspace.agent_ui, false)
    )
  end

  defp maybe_blur_agent_prompt(state), do: state

  defp maybe_unfocus_file_tree(%{workspace: %{file_tree: %FileTreeState{} = file_tree}} = state) do
    new_file_tree =
      file_tree
      |> FileTreeState.hide_help()
      |> FileTreeState.cancel_editing()
      |> FileTreeState.accept_filter()
      |> FileTreeState.unfocus()

    if new_file_tree == file_tree,
      do: state,
      else: %{state | workspace: SessionState.set_file_tree(state.workspace, new_file_tree)}
  end

  defp maybe_clear_sidebar_focus(%EditorState{} = state) do
    if SidebarWorkflow.active_id(state) != nil or
         match?(%{focused?: true}, Sidebar.active_in_editor(state)),
       do: SidebarWorkflow.select(state, nil),
       else: state
  end

  defp maybe_reset_mode({%{workspace: %{editing: %{mode: mode}}} = state, resets})
       when mode != :normal do
    state =
      if mode == :search, do: MingaEditor.dispatch_command(state, :cancel_search), else: state

    workspace =
      case state.workspace.editing.mode do
        :normal -> state.workspace
        _other -> SessionState.transition_mode(state.workspace, :normal)
      end

    vim = workspace.editing
    cancelled_recorder = ChangeRecorder.cancel_recording(vim.change_recorder)

    state =
      %{
        state
        | workspace:
            SessionState.set_editing(
              workspace,
              VimState.set_change_recorder(vim, cancelled_recorder)
            )
      }
      |> Editing.reset_active_register()

    {state, ["mode #{mode} → :normal" | resets]}
  end

  defp maybe_reset_mode({%{workspace: %{editing: vim}} = state, resets} = reset) do
    fresh_state = Mode.initial_state()

    if mode_state_dirty?(vim.mode_state, fresh_state) do
      new_vim = vim |> VimState.cancel_normal_input() |> VimState.set_mode_state(fresh_state)

      {%{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, new_vim)},
       ["mode state reset (pending sequence cleared)" | resets]}
    else
      reset
    end
  end

  defp mode_state_dirty?(%Minga.Mode.State{} = current, %Minga.Mode.State{} = fresh) do
    current.leader_node != fresh.leader_node or
      current.leader_keys != fresh.leader_keys or
      current.prefix_node != fresh.prefix_node or
      current.prefix_keys != fresh.prefix_keys or
      current.pending != fresh.pending or
      current.describe_key != fresh.describe_key or
      current.count != fresh.count or
      current.insert_changed != fresh.insert_changed
  end

  defp mode_state_dirty?(_current, _fresh), do: true

  defp maybe_dismiss_modal(
         {%{shell_runtime: %{state: %{modal: {:onboarding, _}}}} = state, resets}
       ) do
    {MingaEditor.Commands.Onboarding.cancel(state), ["onboarding cancelled" | resets]}
  end

  defp maybe_dismiss_modal({%{shell_runtime: %{state: %{modal: {:prompt, _}}}} = state, resets}) do
    {PromptUI.cancel(state), ["modal dismissed" | resets]}
  end

  defp maybe_dismiss_modal({%{shell_runtime: %{state: %{modal: modal}}} = state, resets} = reset) do
    if ModalOverlay.active?(modal) and not protected_modal?(modal) do
      {ModalWorkflow.dismiss(state), ["modal dismissed" | resets]}
    else
      reset
    end
  end

  defp maybe_dismiss_modal(reset), do: reset

  @spec protected_modal?(ModalOverlay.t()) :: boolean()
  defp protected_modal?({:conflict, %{buffer: buf}}), do: live_conflict_buffer?(buf)
  defp protected_modal?(_modal), do: false

  defp maybe_clear_whichkey(
         {%{shell_runtime: %{state: %{whichkey: %WhichKey{node: nil, show: false}}}}, _resets} =
           reset
       ),
       do: reset

  defp maybe_clear_whichkey({%{shell_runtime: %{state: %TraditionalState{}}} = state, resets}) do
    {WhichKeyWorkflow.dismiss(state), ["which-key dismissed" | resets]}
  end

  defp maybe_clear_whichkey(reset), do: reset

  defp maybe_clear_agent_prefix({state, resets} = reset) do
    case Workflow.clear_agent_prefix(state) do
      ^state -> reset
      next -> {next, ["agent prefix cleared" | resets]}
    end
  end

  defp maybe_clear_status(
         {%{
            shell_runtime: %{
              state: %{notice: %MingaEditor.Shell.Traditional.Notice{message: nil}}
            }
          }, _resets} = reset
       ),
       do: reset

  defp maybe_clear_status({%{shell_runtime: %{state: %TraditionalState{}}} = state, resets}) do
    {NoticeWorkflow.dismiss(state), ["notice dismissed" | resets]}
  end

  defp maybe_clear_status(reset), do: reset

  # ── Logging ──────────────────────────────────────────────────────────────

  defp log_resets({state, []}) do
    Minga.Log.info(:editor, "C-g: already in clean state")
    state
  end

  defp log_resets({state, resets}) do
    detail = resets |> Enum.reverse() |> Enum.join(", ")
    Minga.Log.info(:editor, "C-g: #{detail}")
    state
  end
end
