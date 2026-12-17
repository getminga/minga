defmodule MingaEditor.BufferActivation do
  @moduledoc "Focused workflow for activating a buffer and synchronizing shell presentation."

  alias MingaEditor.HighlightSync
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Workflow, as: ShellWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Windows
  alias MingaEditor.Window

  @type state :: EditorState.t()
  @type option ::
          {:notify_shell?, boolean()}
          | {:replace_window_content?, boolean()}
          | {:record_jump?, boolean()}

  @doc """
  Activates a session buffer selection and optionally synchronizes shell presentation.

  Leaving one buffer for another records the place you left in the jump list, as Vim does when you edit another file. Walking the jump list and restoring a picker's origin pass `record_jump?: false`, and a picker preview never records.
  """
  @spec activate(state(), SessionState.buffer_activation()) :: state()
  @spec activate(state(), SessionState.buffer_activation(), [option()]) :: state()
  def activate(%EditorState{} = state, activation, opts \\ []) when is_list(opts) do
    old_buffer = state.workspace.buffers.active
    # A picker preview only shows a place; the confirmed pick is the jump.
    record_jump? =
      Keyword.get(opts, :record_jump?, true) and
        state.buffer_lifecycle.buffer_add_context != :preview

    old_window = if record_jump?, do: Windows.active_struct(state.workspace.windows)

    state =
      %{
        state
        | workspace:
            SessionState.activate_buffer(state.workspace, activation,
              replace_window_content?: Keyword.get(opts, :replace_window_content?, false)
            )
      }
      |> MingaEditor.WindowSync.sync_active_window()

    state = ModalWorkflow.reconcile_completion_buffer(state)

    state =
      if Keyword.get(opts, :notify_shell?, true) do
        synchronize_shell(state)
      else
        reconcile_completion_after_switch(state)
      end

    state = HighlightSync.ensure_active_buffer_presentation(state, old_buffer)

    if record_jump?, do: remember_jump(state, old_window, old_buffer), else: state
  end

  @spec remember_jump(state(), Window.t() | nil, pid() | nil) :: state()
  defp remember_jump(state, window, buffer) do
    if InFileReview.rejecting_buffer?(state, buffer) do
      case window do
        %Window{content: {:buffer, ^buffer}, cursor: cursor}
        when state.workspace.buffers.active != buffer ->
          MingaEditor.Editing.record_jump(state, buffer, cursor)

        _already_there ->
          state
      end
    else
      MingaEditor.Editing.record_buffer_leave(state, buffer)
    end
  end

  @doc "Refreshes shell presentation after the active buffer changes identity in place."
  @spec refresh_presentation(state()) :: state()
  def refresh_presentation(%EditorState{} = state), do: synchronize_shell(state)

  @spec synchronize_shell(state()) :: state()
  defp synchronize_shell(%EditorState{} = state) do
    state = ShellWorkflow.ensure_available(state)

    case state.buffer_lifecycle.buffer_add_context do
      :preview ->
        %{state | buffer_lifecycle: BufferLifecycle.expect_buffer(state.buffer_lifecycle, :open)}

      :open ->
        {runtime, workspace} = Runtime.route_buffer_switched(state.shell_runtime, state.workspace)

        %{state | shell_runtime: runtime, workspace: workspace}
        |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss_if_stale()
    end
  end

  @spec reconcile_completion_after_switch(state()) :: state()
  defp reconcile_completion_after_switch(
         %{buffer_lifecycle: %{buffer_add_context: :preview}} = state
       ),
       do: state

  defp reconcile_completion_after_switch(state),
    do: MingaEditor.Shell.Traditional.ModalWorkflow.dismiss_if_stale(state)
end
