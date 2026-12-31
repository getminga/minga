defmodule MingaEditor.Editing do
  @moduledoc """
  Vim-specific EditorState mutation helpers.

  This module provides read/write access to vim-specific state on
  EditorState (registers, mode_state, recorders, marks). These are
  Editor-domain internals; external callers should use the
  `Minga.Editing` facade for model-agnostic queries like `inserting?`,
  `mode`, `cursor_shape`.

  Model-agnostic queries (inserting?, selecting?, cursor_shape, etc.)
  live on the `Minga.Editing` facade, not here.
  """

  alias Minga.Editing, as: CoreEditing
  alias MingaEditor.JumpList
  alias MingaEditor.MacroRecorder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Registers
  alias MingaEditor.State.Windows
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias Minga.Mode

  # ── Vim-specific reads ─────────────────────────────────────────────────────

  @doc "Returns the current mode-specific state struct."
  @spec mode_state(EditorState.t() | map()) :: Mode.state()
  def mode_state(%EditorState{workspace: %{editing: vim}}), do: vim.mode_state
  def mode_state(%{workspace: %{editing: vim}}), do: vim.mode_state

  @doc "Returns the visual anchor position from mode_state, or nil."
  @spec visual_anchor(EditorState.t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def visual_anchor(%EditorState{workspace: %{editing: %{mode_state: ms}}})
      when is_map_key(ms, :visual_anchor),
      do: ms.visual_anchor

  def visual_anchor(_state), do: nil

  @doc "Whether Escape has editing state to cancel before a focused extension can return focus."
  @spec owns_escape?(EditorState.t()) :: boolean()
  def owns_escape?(state) do
    case CoreEditing.binding_state(state) do
      :normal ->
        CoreEditing.owns_next_key?(state) or mode_state(state).count != nil or
          active_register(state) != ""

      :cua ->
        CoreEditing.owns_next_key?(state) or CoreEditing.selecting?(state)

      _editing_mode ->
        true
    end
  end

  @doc "Returns the macro recorder struct."
  @spec macro_recorder(EditorState.t()) :: MacroRecorder.t()
  def macro_recorder(%EditorState{workspace: %{editing: vim}}), do: vim.macro_recorder

  @doc "Returns the change recorder struct."
  @spec change_recorder(EditorState.t()) :: MingaEditor.ChangeRecorder.t()
  def change_recorder(%EditorState{workspace: %{editing: vim}}), do: vim.change_recorder

  @doc "Returns `{true, register_name}` when recording, `false` otherwise."
  @spec macro_recording?(EditorState.t()) :: {true, String.t()} | false
  def macro_recording?(state), do: MacroRecorder.recording?(macro_recorder(state))

  @doc "Returns the active register name (empty string for unnamed)."
  @spec active_register(EditorState.t()) :: String.t()
  def active_register(%EditorState{workspace: %{editing: %{reg: reg}}}), do: reg.active

  @doc "Returns the full registers struct."
  @spec registers(EditorState.t()) :: Registers.t()
  def registers(%EditorState{workspace: %{editing: %{reg: reg}}}), do: reg

  @doc "Returns the focused buffer pane's jump list."
  @spec jump_list(EditorState.t()) :: JumpList.t()
  def jump_list(%EditorState{workspace: workspace}) do
    case SessionState.active_window_struct(workspace) do
      %Window{content: {:buffer, _}, jump_list: list} -> list
      _ -> JumpList.new()
    end
  end

  @doc "Returns the focused buffer pane's previous-context mark."
  @spec last_jump_pos(EditorState.t()) :: Minga.Buffer.position() | nil
  def last_jump_pos(%EditorState{workspace: workspace}) do
    case SessionState.active_window_struct(workspace) do
      %Window{content: {:buffer, _}, last_jump_pos: pos} -> pos
      _ -> nil
    end
  end

  # ── Mutation functions ─────────────────────────────────────────────────────

  @spec install_editing(EditorState.t(), VimState.t()) :: EditorState.t()
  defp install_editing(%EditorState{} = state, vim),
    do: %{state | workspace: MingaEditor.Session.State.set_editing(state.workspace, vim)}

  @doc "Remembers the last explicit character search for subsequent repeats."
  @spec remember_find_char(EditorState.t(), Minga.Mode.State.find_direction(), String.t()) ::
          EditorState.t()
  def remember_find_char(%EditorState{} = state, direction, char) do
    install_editing(
      state,
      VimState.set_last_find_char(state.workspace.editing, {direction, char})
    )
  end

  @doc "Sets the active register to `name`."
  @spec set_active_register(EditorState.t(), String.t()) :: EditorState.t()
  def set_active_register(%EditorState{} = state, name) do
    install_editing(
      state,
      MingaEditor.VimState.set_registers(
        state.workspace.editing,
        Registers.set_active(state.workspace.editing.reg, name)
      )
    )
  end

  @doc "Stores `text` in register `name` with the given type."
  @spec put_register(EditorState.t(), String.t(), String.t(), Registers.reg_type()) ::
          EditorState.t()
  def put_register(%EditorState{} = state, name, text, reg_type \\ :charwise) do
    install_editing(
      state,
      MingaEditor.VimState.set_registers(
        state.workspace.editing,
        Registers.put(state.workspace.editing.reg, name, text, reg_type)
      )
    )
  end

  @doc "Appends and mirrors a named register entry, returning the updated state and entry."
  @spec append_named_register(EditorState.t(), String.t(), Registers.entry()) ::
          {EditorState.t(), Registers.entry()}
  def append_named_register(%EditorState{} = state, name, entry) do
    {reg, appended} = Registers.append_named(registers(state), name, entry)
    vim = VimState.set_registers(state.workspace.editing, reg)
    {install_editing(state, vim), appended}
  end

  @doc "Resets the active register back to unnamed."
  @spec reset_active_register(EditorState.t()) :: EditorState.t()
  def reset_active_register(%EditorState{} = state) do
    install_editing(
      state,
      MingaEditor.VimState.set_registers(
        state.workspace.editing,
        Registers.reset_active(state.workspace.editing.reg)
      )
    )
  end

  @doc "Sets the leader_node on mode_state."
  @spec set_leader_node(EditorState.t(), term()) :: EditorState.t()
  def set_leader_node(%EditorState{} = state, node) do
    install_editing(
      state,
      MingaEditor.VimState.set_mode_state(
        state.workspace.editing,
        (&%{&1 | leader_node: node}).(state.workspace.editing.mode_state)
      )
    )
  end

  @doc """
  Updates mode_state by applying a function or merging a map.

  When given a function, calls it with the current mode_state and
  replaces mode_state with the result. When given a map, merges it
  into the current mode_state struct.
  """
  @spec update_mode_state(EditorState.t(), (Mode.state() -> Mode.state()) | map()) ::
          EditorState.t()
  def update_mode_state(%EditorState{} = state, fun) when is_function(fun, 1) do
    install_editing(
      state,
      MingaEditor.VimState.set_mode_state(
        state.workspace.editing,
        fun.(state.workspace.editing.mode_state)
      )
    )
  end

  def update_mode_state(%EditorState{} = state, updates) when is_map(updates) do
    install_editing(
      state,
      MingaEditor.VimState.set_mode_state(
        state.workspace.editing,
        (&Map.merge(&1, updates)).(state.workspace.editing.mode_state)
      )
    )
  end

  @doc "Replaces the macro recorder."
  @spec set_macro_recorder(EditorState.t(), MacroRecorder.t()) :: EditorState.t()
  def set_macro_recorder(%EditorState{} = state, rec) do
    install_editing(
      state,
      MingaEditor.VimState.set_macro_recorder(state.workspace.editing, rec)
    )
  end

  @doc "Replaces the change recorder."
  @spec set_change_recorder(EditorState.t(), MingaEditor.ChangeRecorder.t()) :: EditorState.t()
  def set_change_recorder(%EditorState{} = state, rec) do
    install_editing(
      state,
      MingaEditor.VimState.set_change_recorder(state.workspace.editing, rec)
    )
  end

  @doc """
  Records a jump that started at `pos` in the active buffer.

  Sets the pane's `''` position and adds the place to its jump list.
  """
  @spec save_jump_pos(EditorState.t(), {non_neg_integer(), non_neg_integer()}) ::
          EditorState.t()
  def save_jump_pos(%EditorState{workspace: %{buffers: %{active: buf}}} = state, pos)
      when is_pid(buf) do
    record_jump(state, buf, pos)
  end

  def save_jump_pos(%EditorState{} = state, _pos), do: state

  @doc "Sets the focused buffer pane's previous-context mark."
  @spec set_last_jump_pos(EditorState.t(), Minga.Buffer.position()) :: EditorState.t()
  def set_last_jump_pos(%EditorState{} = state, pos) do
    update_navigation(state, &Window.set_last_jump_pos(&1, pos))
  end

  @doc """
  Records a jump from the active buffer's cursor, before a location jump moves it.

  A picker preview only shows a location, so nothing is recorded while one runs; the confirmed pick records the jump.
  """
  @spec record_jump_here(EditorState.t()) :: EditorState.t()
  def record_jump_here(%EditorState{buffer_lifecycle: %{buffer_add_context: :preview}} = state),
    do: state

  def record_jump_here(%EditorState{workspace: %{buffers: %{active: buf}}} = state)
      when is_pid(buf),
      do: record_jump(state, buf, Minga.Buffer.cursor(buf))

  def record_jump_here(%EditorState{} = state), do: state

  @doc "Records a jump that started at `pos` in `buffer`, which may not be the active buffer."
  @spec record_jump(EditorState.t(), pid(), {non_neg_integer(), non_neg_integer()}) ::
          EditorState.t()
  def record_jump(%EditorState{} = state, buffer, pos) when is_pid(buffer) do
    update_navigation(state, &Window.record_jump(&1, buffer, pos))
  end

  @doc """
  Records leaving `old_buffer` as a jump when the active buffer changed to another buffer.

  Vim counts editing another file as a jump, so `⌃O` returns to the place you left. Nothing is recorded when the active buffer did not change or `old_buffer` is no longer open.
  """
  @spec record_buffer_leave(EditorState.t(), Window.t() | nil, pid() | nil) :: EditorState.t()
  def record_buffer_leave(
        %EditorState{workspace: %{buffers: %{active: active, list: list}}} = state,
        old_window,
        old_buffer
      )
      when is_pid(old_buffer) and old_buffer != active do
    cursor = if old_buffer in list, do: buffer_leave_cursor(state, old_window, old_buffer)
    if cursor, do: record_jump(state, old_buffer, cursor), else: state
  catch
    # The buffer can exit before its :DOWN reaches the editor; a missed jump entry is harmless.
    :exit, _ -> state
  end

  def record_buffer_leave(%EditorState{} = state, _old_window, _old_buffer), do: state

  @spec buffer_leave_cursor(EditorState.t(), Window.t() | nil, Minga.Buffer.t()) ::
          Minga.Buffer.position() | nil
  defp buffer_leave_cursor(state, old_window, buffer) do
    if InFileReview.rejecting_buffer?(state, buffer) do
      case old_window do
        %Window{content: {:buffer, ^buffer}, cursor: cursor} -> cursor
        _ -> nil
      end
    else
      Minga.Buffer.cursor(buffer)
    end
  end

  @doc "Installs the jump list after a walk through it."
  @spec walk_jump_list(EditorState.t(), MingaEditor.JumpList.t()) :: EditorState.t()
  def walk_jump_list(%EditorState{} = state, jump_list) do
    update_navigation(state, &Window.walk_jump_list(&1, jump_list))
  end

  @spec update_navigation(EditorState.t(), (Window.t() -> Window.t())) :: EditorState.t()
  defp update_navigation(%EditorState{workspace: %{windows: windows} = workspace} = state, fun) do
    case Windows.active_struct(windows) do
      %Window{content: {:buffer, _}} = window ->
        windows = Windows.replace_window(windows, window.id, fun.(window))
        %{state | workspace: SessionState.set_windows(workspace, windows)}

      _ ->
        state
    end
  end
end
