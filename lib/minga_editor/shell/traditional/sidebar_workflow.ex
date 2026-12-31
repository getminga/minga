defmodule MingaEditor.Shell.Traditional.SidebarWorkflow do
  @moduledoc """
  Effect boundary for Traditional sidebar selection and built-in surfaces.

  Registry synchronization, logging, and timer cancellation stay here. The
  immutable sidebar and Observatory transitions remain in their value owners.
  """

  alias MingaEditor.Commands.{Agent, FileTree}
  alias MingaEditor.CompletionHandling
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.Layout
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Observatory
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState

  @type state :: EditorState.t()

  @doc "Returns the selected Traditional sidebar id."
  @spec active_id(state()) :: String.t() | nil
  def active_id(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}}),
    do: TraditionalState.sidebar_active_id(shell_state)

  def active_id(%EditorState{}), do: nil

  @doc "Selects one rail and aligns File Tree focus and the keymap scope."
  @spec select(state(), String.t() | nil) :: state()
  def select(state, id) do
    state = if id, do: NativeFocus.select_legacy_rail(state), else: state
    state |> apply_selection(id) |> MingaEditor.Extension.Sidebar.View.capture()
  end

  @doc "Applies the rail selection and focus while the current sidebar frame is being assembled."
  @spec apply_selection(state(), String.t() | nil) :: state()
  def apply_selection(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{}}} = state,
        id
      )
      when is_binary(id) or is_nil(id) do
    state =
      if id == "observatory" and active_id(state) != "observatory" and observatory_visible?(state) do
        refresh_observatory_offer(state)
      else
        state
      end

    state
    |> transfer_keyboard_focus(id)
    |> update(&TraditionalState.select_sidebar(&1, id))
    |> Layout.invalidate()
  end

  def apply_selection(%EditorState{} = state, _id), do: state

  @spec transfer_keyboard_focus(state(), String.t() | nil) :: state()
  defp transfer_keyboard_focus(state, "file_tree"), do: state

  defp transfer_keyboard_focus(%{workspace: %{keymap_scope: :editor} = workspace} = state, nil) do
    if active_id(state) do
      EditorState.focus_keymap_scope(state, SessionState.scope_for_active_window(workspace))
    else
      state
    end
  end

  defp transfer_keyboard_focus(state, nil), do: FileTree.leave_focus(state)

  defp transfer_keyboard_focus(state, _id) do
    state
    |> FileTree.leave_focus()
    |> leave_agent_composer()
    |> EditorState.focus_keymap_scope(:editor)
  end

  @spec leave_agent_composer(state()) :: state()
  defp leave_agent_composer(%{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state) do
    state = CompletionHandling.dismiss(state)

    if Minga.Editing.prompt_mode?(state),
      do: Agent.blur_input(state),
      else: Agent.scope_unfocus_input(state)
  end

  defp leave_agent_composer(state), do: state

  @doc "Issues a fresh offer identity for an already-visible Observatory sidebar."
  @spec refresh_observatory_offer(state()) :: state()
  def refresh_observatory_offer(%EditorState{} = state),
    do: update(state, &TraditionalState.refresh_observatory_offer/1)

  @doc "Returns whether the Traditional Observatory is visible."
  @spec observatory_visible?(state()) :: boolean()
  def observatory_visible?(%EditorState{
        shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}
      }),
      do: TraditionalState.observatory_visible?(shell_state)

  def observatory_visible?(%EditorState{}), do: false

  @doc "Returns the Observatory owner when Traditional is active."
  @spec observatory(state()) :: Observatory.t() | nil
  def observatory(%EditorState{
        shell_runtime: %Runtime{state: %TraditionalState{} = shell_state}
      }),
      do: TraditionalState.observatory(shell_state)

  def observatory(%EditorState{}), do: nil

  @doc "Opens or replaces Observatory after the caller creates its first timer."
  @spec open_observatory(state(), Observatory.timer() | nil) :: state()
  def open_observatory(%EditorState{} = state, timer) do
    case observatory(state) do
      %Observatory{} = observatory -> cancel_timer(Observatory.timer(observatory))
      nil -> :ok
    end

    state
    |> transfer_keyboard_focus("observatory")
    |> update(&TraditionalState.open_observatory(&1, timer))
  end

  @doc "Closes Observatory, cancelling its timer, unsubscribing from SystemObserver, and invalidating in-flight work."
  @spec close_observatory(state()) :: state()
  def close_observatory(%EditorState{} = state) do
    case observatory(state) do
      %Observatory{} = observatory -> cancel_timer(Observatory.timer(observatory))
      nil -> :ok
    end

    unsubscribe_observatory()

    state =
      if active_id(state) == "observatory", do: transfer_keyboard_focus(state, nil), else: state

    update(state, &TraditionalState.close_observatory/1)
  end

  @doc "Replaces Observatory data without changing refresh correlation."
  @spec replace_observatory_data(state(), MingaEditor.Observatory.Data.t() | nil) :: state()
  def replace_observatory_data(%EditorState{} = state, data),
    do: update(state, &TraditionalState.replace_observatory_data(&1, data))

  @doc "Shows or dismisses an Observatory inspection float."
  @spec inspect_observatory(state(), MingaEditor.Observatory.Inspection.t() | nil) :: state()
  def inspect_observatory(%EditorState{} = state, inspection),
    do: update(state, &TraditionalState.inspect_observatory(&1, inspection))

  @doc "Toggles expansion for an Observatory supervisor node."
  @spec toggle_observatory_node(state(), pid()) :: state()
  def toggle_observatory_node(%EditorState{} = state, pid) when is_pid(pid),
    do: update(state, &TraditionalState.toggle_observatory_node(&1, pid))

  @doc "Selects an Observatory process node without changing its offer."
  @spec select_observatory_node(state(), pid()) :: state()
  def select_observatory_node(%EditorState{} = state, pid) when is_pid(pid),
    do: update(state, &TraditionalState.select_observatory_node(&1, pid))

  @doc "Expires a matching refresh token and returns whether collection should start."
  @spec expire_observatory_refresh(state(), reference()) :: {:collect | :stale, state()}
  def expire_observatory_refresh(%EditorState{} = state, token) do
    transition_with_result(state, &TraditionalState.expire_observatory_refresh(&1, token))
  end

  @doc "Returns whether an Observatory collection token is still current."
  @spec observatory_collection_current?(state(), reference()) :: boolean()
  def observatory_collection_current?(%EditorState{} = state, token) do
    case observatory(state) do
      %Observatory{} = observatory -> Observatory.collecting?(observatory, token)
      nil -> false
    end
  end

  @doc "Completes a matching collection and installs the caller-created next timer."
  @spec complete_observatory_refresh(
          state(),
          reference(),
          MingaEditor.Observatory.Data.t(),
          Observatory.timer()
        ) :: {:accepted | :stale, state()}
  def complete_observatory_refresh(%EditorState{} = state, token, data, next_timer) do
    case transition_with_result(
           state,
           &TraditionalState.complete_observatory_refresh(&1, token, data, next_timer)
         ) do
      {:accepted, new_state} ->
        {:accepted, new_state}

      {:stale, new_state} ->
        {timer, _next_token} = next_timer
        cancel_timer(timer)
        {:stale, new_state}
    end
  end

  @spec update(state(), (TraditionalState.t() -> TraditionalState.t())) :: state()
  defp update(%EditorState{} = state, transition) do
    shell_state = state.shell_runtime |> Runtime.state() |> transition.()

    %{
      state
      | shell_runtime:
          MingaEditor.Shell.Runtime.install_traditional_state(state.shell_runtime, shell_state)
    }
  end

  @spec transition_with_result(
          state(),
          (TraditionalState.t() -> {term(), TraditionalState.t()})
        ) :: {term(), state()}
  defp transition_with_result(%EditorState{} = state, transition) do
    case Runtime.state(state.shell_runtime) do
      %TraditionalState{} = shell_state ->
        {result, shell_state} = transition.(shell_state)

        {result,
         %{
           state
           | shell_runtime:
               MingaEditor.Shell.Runtime.install_traditional_state(
                 state.shell_runtime,
                 shell_state
               )
         }}

      _extension_state ->
        {:stale, state}
    end
  end

  @spec unsubscribe_observatory() :: :ok
  defp unsubscribe_observatory do
    Minga.SystemObserver.unsubscribe()
  catch
    :exit, _ -> :ok
  end

  @spec cancel_timer(reference() | nil) :: :ok
  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) when is_reference(timer) do
    Process.cancel_timer(timer)
    :ok
  end
end
