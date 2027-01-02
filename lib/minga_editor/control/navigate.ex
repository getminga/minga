defmodule MingaEditor.Control.Navigate do
  @moduledoc """
  Frontend-agnostic exact semantic navigation for live editor state.

  Validates opaque target tokens, buffer identities, buffer revisions, and
  picker generations before mutating editor focus, cursor position, or active
  picker choices.
  """

  alias Minga.Buffer
  alias Minga.Buffer.TextSnapshot
  alias MingaEditor.Control
  alias MingaEditor.Control.Command
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.TabWorkflow
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.Window
  alias MingaEditor.WindowFocus

  @type apply_failure ::
          :tab_not_found
          | :pane_not_found
          | :target_replaced
          | :buffer_unavailable
          | :buffer_replaced
          | :stale_revision
          | :line_out_of_range
          | :column_out_of_range
          | :column_not_boundary
          | :picker_not_open
          | :picker_replaced
          | :choice_not_found

  @type apply_result :: :editor_visible_focused | :beam_applied | MatchEffect.t()

  @doc "Builds a validated `:goto_location` command for `buffer_pid` in the active tab."
  @spec build_goto_command(
          EditorState.t(),
          String.t(),
          pid(),
          pos_integer(),
          non_neg_integer()
        ) :: {:ok, Command.t()} | {:error, atom()}
  def build_goto_command(%EditorState{} = state, scope_id, buffer_pid, line, column)
      when is_binary(scope_id) and is_pid(buffer_pid) do
    tab_id = Control.active_tab_id(Control.tab_bar(state))

    if is_integer(tab_id) do
      case fetch_pane_for_buffer(state, buffer_pid) do
        {:ok, pane_id, window} ->
          {buffer_revision, buffer_sequence} = Buffer.sync_revision(buffer_pid)

          {:ok,
           %Command{
             kind: :goto_location,
             target_token: Control.pane_token(scope_id, tab_id, window),
             tab_id: tab_id,
             pane_id: pane_id,
             buffer_id: Control.buffer_id(scope_id, buffer_pid),
             buffer_revision: buffer_revision,
             buffer_sequence: buffer_sequence,
             line: line,
             column: column
           }}

        {:error, _reason} = error ->
          error
      end
    else
      {:error, :tab_not_found}
    end
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec fetch_pane_for_buffer(EditorState.t(), pid()) ::
          {:ok, pos_integer(), Window.t()} | {:error, atom()}
  defp fetch_pane_for_buffer(state, buffer_pid) do
    case Windows.find_by_buffer(state.workspace.windows, buffer_pid) do
      {pane_id, %Window{} = window} ->
        {:ok, pane_id, window}

      nil ->
        case Windows.fetch(state.workspace.windows, state.workspace.windows.active) do
          {:ok, %Window{} = window} -> {:ok, window.id, window}
          :error -> {:error, :pane_not_found}
        end
    end
  end

  @doc "Validates and applies one frontend-agnostic semantic navigation command inside the serialized Editor owner."
  @spec apply(EditorState.t(), String.t(), Command.t()) ::
          {:ok, EditorState.t(), apply_result()} | {:error, apply_failure()}
  def apply(%EditorState{} = state, scope_id, %Command{kind: :select_tab} = command)
      when is_binary(scope_id) do
    with {:ok, _tab} <- exact_tab(state, scope_id, command) do
      {:ok, TabWorkflow.switch(state, command.tab_id), :editor_visible_focused}
    end
  end

  def apply(%EditorState{} = state, scope_id, %Command{kind: :focus_pane} = command)
      when is_binary(scope_id) do
    with {:ok, _window} <- exact_pane(state, scope_id, command),
         switched = TabWorkflow.switch(state, command.tab_id),
         {:ok, focused} <- focus_exact(switched, command.pane_id) do
      {:ok, focused, :editor_visible_focused}
    end
  end

  def apply(%EditorState{} = state, scope_id, %Command{kind: :goto_location} = command)
      when is_binary(scope_id) do
    with {:ok, buffer, snapshot, staged_tab, staged_focus} <-
           prepare_goto(state, scope_id, command),
         {:ok, _position} <-
           Buffer.move_to_utf16_if_snapshot(
             buffer,
             snapshot,
             command.line,
             command.column
           ) do
      committed =
        TabWorkflow.commit_staged_switch(
          staged_tab,
          WindowFocus.prepared_buffer_focus_state(staged_focus)
        )

      committed = WindowFocus.commit_prepared_buffer_focus(staged_focus, committed)

      {:ok, committed, :editor_visible_focused}
    else
      {:error, reason} -> normalize_goto_failure(reason)
    end
  end

  def apply(
        %EditorState{} = state,
        scope_id,
        %Command{kind: :activate_picker_choice} = command
      )
      when is_binary(scope_id) do
    with {:ok, picker_state} <- Control.current_picker(state),
         :ok <- check_picker_source(picker_state),
         surface = Control.picker_surface(state),
         :ok <- exact_picker(scope_id, command, picker_state, surface) do
      case activate_choice(state, command, picker_state, surface) do
        {:ok, next} -> {:ok, next, :beam_applied}
        {:pending, next, %MatchEffect{} = effect} -> {:ok, next, effect}
        {:error, :choice_not_found} = error -> error
      end
    end
  end

  @spec prepare_goto(EditorState.t(), String.t(), Command.t()) ::
          {:ok, pid(), TextSnapshot.identity(), term(), term()}
          | {:error, apply_failure() | :stale | :target_mismatch}
  defp prepare_goto(state, scope_id, command) do
    with {:ok, %Window{content: {:buffer, buffer}}} <- exact_pane(state, scope_id, command),
         {:ok, snapshot} <- exact_buffer(scope_id, command, buffer),
         {:ok, _position} <-
           Buffer.resolve_utf16_position_if_snapshot(
             buffer,
             snapshot,
             command.line,
             command.column
           ),
         staged_tab = TabWorkflow.stage_switch(state, command.tab_id),
         {:ok, staged_focus} <-
           staged_tab
           |> TabWorkflow.staged_state()
           |> WindowFocus.prepare_buffer_focus_result(command.pane_id, buffer) do
      {:ok, buffer, snapshot, staged_tab, staged_focus}
    end
  catch
    :exit, _reason -> {:error, :buffer_unavailable}
  end

  @spec normalize_goto_failure(atom()) :: {:error, apply_failure()}
  defp normalize_goto_failure(:stale), do: {:error, :stale_revision}
  defp normalize_goto_failure(:target_mismatch), do: {:error, :target_replaced}
  defp normalize_goto_failure(:window_not_found), do: {:error, :pane_not_found}
  defp normalize_goto_failure(:cursor_source_mismatch), do: {:error, :target_replaced}
  defp normalize_goto_failure(reason), do: {:error, reason}

  @spec exact_tab(EditorState.t(), String.t(), Command.t()) ::
          {:ok, Tab.t()} | {:error, :tab_not_found | :target_replaced}
  defp exact_tab(state, scope_id, command) do
    with {:ok, tab} <- find_tab(Control.tab_bar(state), command.tab_id) do
      if command.target_token == Control.tab_token(scope_id, tab.id),
        do: {:ok, tab},
        else: {:error, :target_replaced}
    end
  end

  @spec exact_pane(EditorState.t(), String.t(), Command.t()) ::
          {:ok, Window.t()} | {:error, :tab_not_found | :pane_not_found | :target_replaced}
  defp exact_pane(state, scope_id, command) do
    tab_bar = Control.tab_bar(state)

    with {:ok, tab} <- find_tab(tab_bar, command.tab_id),
         {:ok, %Windows{} = windows} <-
           fetch_windows(state, tab, Control.active_tab_id(tab_bar)),
         {:ok, %Window{} = window} <- fetch_window(windows, command.pane_id),
         :ok <- verify_pane_token(scope_id, tab.id, window, command.target_token) do
      {:ok, window}
    end
  end

  @spec fetch_windows(EditorState.t(), Tab.t(), Tab.id() | nil) ::
          {:ok, Windows.t()} | {:error, :pane_not_found}
  defp fetch_windows(state, tab, active_id) do
    case Control.windows_for_tab(state, tab, active_id) do
      %Windows{} = windows -> {:ok, windows}
      nil -> {:error, :pane_not_found}
    end
  end

  @spec fetch_window(Windows.t(), pos_integer()) :: {:ok, Window.t()} | {:error, :pane_not_found}
  defp fetch_window(windows, pane_id) do
    case Windows.fetch(windows, pane_id) do
      {:ok, %Window{} = window} -> {:ok, window}
      :error -> {:error, :pane_not_found}
    end
  end

  @spec verify_pane_token(String.t(), Tab.id(), Window.t(), non_neg_integer()) ::
          :ok | {:error, :target_replaced}
  defp verify_pane_token(scope_id, tab_id, window, target_token) do
    if target_token == Control.pane_token(scope_id, tab_id, window),
      do: :ok,
      else: {:error, :target_replaced}
  end

  @spec find_tab(TabBar.t() | nil, Tab.id()) :: {:ok, Tab.t()} | {:error, :tab_not_found}
  defp find_tab(nil, _tab_id), do: {:error, :tab_not_found}

  defp find_tab(%TabBar{} = tab_bar, tab_id) do
    case TabBar.get(tab_bar, tab_id) do
      %Tab{} = tab -> {:ok, tab}
      nil -> {:error, :tab_not_found}
    end
  end

  @spec exact_buffer(String.t(), Command.t(), pid()) ::
          {:ok, TextSnapshot.identity()} | {:error, :buffer_replaced | :stale_revision}
  defp exact_buffer(scope_id, command, buffer) do
    case Control.decode_buffer_target(scope_id, command.buffer_id, buffer) do
      {:ok, target} -> exact_buffer_revision(command, buffer, target)
      {:error, :buffer_replaced} -> {:error, :buffer_replaced}
    end
  catch
    :exit, _reason -> {:error, :buffer_replaced}
  end

  @spec exact_buffer_revision(Command.t(), pid(), Control.buffer_target()) ::
          {:ok, TextSnapshot.identity()} | {:error, :stale_revision}
  defp exact_buffer_revision(command, buffer, target) do
    with {:ok, expected_sequence} <- resolve_expected_sequence(command.buffer_sequence, target),
         {path, version, ^expected_sequence} when version == command.buffer_revision <-
           Buffer.file_sync_revision(buffer) do
      {:ok, {path, version, expected_sequence}}
    else
      _other -> {:error, :stale_revision}
    end
  end

  # Never fill a missing wire sequence from current buffer state: require either an
  # explicit `buffer_sequence` or a versioned opaque buffer target from inspection.
  @spec resolve_expected_sequence(non_neg_integer() | nil, Control.buffer_target()) ::
          {:ok, non_neg_integer()} | :error
  defp resolve_expected_sequence(seq, {:exact, seq}) when is_integer(seq), do: {:ok, seq}
  defp resolve_expected_sequence(nil, {:exact, seq}), do: {:ok, seq}
  defp resolve_expected_sequence(seq, :unsequenced) when is_integer(seq), do: {:ok, seq}
  defp resolve_expected_sequence(_command_seq, _target), do: :error

  @spec focus_exact(EditorState.t(), pos_integer()) ::
          {:ok, EditorState.t()} | {:error, apply_failure()}
  defp focus_exact(state, pane_id) do
    case WindowFocus.focus_result(state, pane_id) do
      {:ok, focused} -> {:ok, focused}
      {:error, :window_not_found} -> {:error, :pane_not_found}
      {:error, _reason} -> {:error, :target_replaced}
    end
  end

  defp check_picker_source(%Picker{source: MingaEditor.UI.Picker.ReviewCheckSource}),
    do: {:error, :choice_not_found}

  defp check_picker_source(%Picker{}), do: :ok

  @spec exact_picker(String.t(), Command.t(), Picker.t(), Control.picker_surface()) ::
          :ok | {:error, :picker_replaced}
  defp exact_picker(scope_id, command, %Picker{activation_offer: offer}, surface) do
    if command.target_token == Control.picker_token(scope_id, offer.generation, surface) and
         command.picker_generation == offer.generation,
       do: :ok,
       else: {:error, :picker_replaced}
  end

  @spec activate_choice(EditorState.t(), Command.t(), Picker.t(), Control.picker_surface()) ::
          PickerUI.action_result()
  defp activate_choice(
         state,
         %Command{choice_kind: :item} = command,
         picker_state,
         :items
       ) do
    case Picker.resolve_item_activation(
           picker_state,
           command.picker_generation,
           command.activation_id
         ) do
      {:ok, _index, %Item{} = item} ->
        if Item.native_only?(item) do
          {:error, :choice_not_found}
        else
          {:ok,
           GuiActionHandler.dispatch(
             state,
             {:picker_item_activate, command.picker_generation, command.activation_id}
           )}
        end

      :error ->
        {:error, :choice_not_found}
    end
  end

  defp activate_choice(
         state,
         %Command{choice_kind: :action, activation_id: id},
         _picker,
         {:menu, menu, %{id: offer}, item}
       ) do
    with false <- Item.native_only?(item),
         {:picker, _source_action} = action <- ActMenu.action(menu, offer, id) do
      ActMenuWorkflow.choose_picker(state, menu, action)
    else
      _unoffered -> {:error, :choice_not_found}
    end
  end

  defp activate_choice(_state, _command, _picker, _surface), do: {:error, :choice_not_found}
end
