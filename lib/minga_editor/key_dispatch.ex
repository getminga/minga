defmodule MingaEditor.KeyDispatch do
  @moduledoc """
  Core key dispatch logic for the editor.

  Routes key presses through the Mode FSM, records changes for dot repeat
  and macros, guards read-only buffers, adjusts mode transitions, fires
  hooks, and dispatches resulting commands.

  Extracted from `MingaEditor` to reduce GenServer module size.
  """

  import Bitwise, only: [band: 2]

  alias Minga.Buffer
  alias Minga.Command
  alias Minga.Config.Advice
  alias Minga.Editing, as: CoreEditing

  alias Minga.Editing.Model.CUA, as: CUAModel
  alias Minga.Editing.Model.Vim, as: VimModel
  alias MingaEditor.ChangeRecorder
  alias MingaEditor.ChangeTracking
  alias MingaEditor.Commands
  alias MingaEditor.Editing
  alias MingaEditor.Input.Ordered
  alias MingaEditor.MacroReplay
  alias MingaEditor.MacroRecorder
  alias MingaEditor.MinibufferData
  alias MingaEditor.ModeTransitions
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.ToolPrompts
  alias MingaEditor.Shell.Traditional.ToolPromptWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias Minga.Keymap
  alias Minga.Keymap.Bindings
  alias Minga.Mode

  @typep admission ::
           {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
           | {:parser_operator, Mode.command(), EditorState.t()}
  @typep key_transition ::
           {Mode.mode(), Mode.state(), Mode.mode(), Mode.state(), ChangeRecorder.key()}
  @typep recording :: {boolean(), boolean()}
  @typep key_source :: :physical | :synthetic

  defguardp parser_operator(command)
            when is_tuple(command) and
                   (elem(command, 0) in [:reindent_lines, :reindent_motion, :reindent_text_object] or
                      elem(command, 1) == :match_bracket or
                      (is_tuple(elem(command, 1)) and elem(elem(command, 1), 0) == :match_bracket) or
                      (tuple_size(command) == 3 and is_tuple(elem(command, 2)) and
                         elem(elem(command, 2), 0) == :structural))

  @doc "Whether a backend command must join the ordered input stream to run parser continuations."
  @spec ordered_backend_command?(Mode.command()) :: boolean()
  def ordered_backend_command?(command) when parser_operator(command), do: true

  def ordered_backend_command?(command)
      when command in [
             :match_bracket,
             :nav_parent,
             :nav_first_child,
             :nav_next_sibling,
             :nav_prev_sibling,
             :selection_expand,
             :selection_shrink,
             :document_symbols,
             :insert_newline,
             :insert_line_below,
             :insert_line_above,
             :reindent_visual_selection,
             :goto_definition,
             :peek_definition,
             :find_references,
             :goto_type_definition,
             :goto_implementation
           ],
      do: true

  def ordered_backend_command?({:execute_ex_command, {:normal, _, _}}), do: true

  def ordered_backend_command?({:execute_ex_command, {name, []}}),
    do: ordered_backend_command?(name)

  def ordered_backend_command?({:execute_ex_command, {:global, _, command}}),
    do: ordered_backend_command?({:execute_ex_command, Minga.Command.Parser.parse(command)})

  def ordered_backend_command?({:execute_ex_command, {:quickfix_do, command}}) do
    case Minga.Command.Parser.parse(command) do
      {:quickfix_do, _} -> false
      parsed -> ordered_backend_command?({:execute_ex_command, parsed})
    end
  end

  def ordered_backend_command?(command) when is_tuple(command) do
    elem(command, 0) in [
      :goto_next_textobject,
      :goto_prev_textobject,
      :dot_repeat,
      :replay_macro,
      :replay_last_macro
    ]
  end

  def ordered_backend_command?(_command), do: false

  @doc """
  Processes a key press through the Mode FSM and dispatches commands.

  This is the central key handling function called by `Input.ModeFSM`.
  It runs the key through `Mode.process/3`, records for dot repeat and
  macros, guards read-only transitions, adjusts mode state, and runs
  all resulting commands.
  """
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) :: EditorState.t()
  def handle_key(state, codepoint, modifiers) do
    case InFileReview.defer_key(state, codepoint, modifiers) do
      {:held, state} -> state
      :independent -> dispatch_vim_key(state, codepoint, modifiers)
    end
  end

  @doc "Cancels unfinished Vim input before another surface takes over."
  @spec cancel_pending(EditorState.t()) :: EditorState.t()
  def cancel_pending(
        %EditorState{
          shell_runtime: %Runtime{state: %ShellState{modal: modal}}
        } = state
      )
      when modal != :none do
    if ModalOverlay.tag(modal) in [:conflict, :picker] do
      state
    else
      do_cancel_pending(state)
    end
  end

  def cancel_pending(%EditorState{} = state), do: do_cancel_pending(state)

  @spec do_cancel_pending(EditorState.t()) :: EditorState.t()
  defp do_cancel_pending(%EditorState{workspace: %{editing: %{mode: :operator_pending}}} = state) do
    # Go through the mode so macro recording and dot-repeat see the operator cancel.
    state |> dispatch_vim_key(27, 0) |> Editing.reset_active_register()
  end

  defp do_cancel_pending(
         %EditorState{workspace: %{editing: %{mode: :normal} = vim} = workspace} = state
       ) do
    %{
      state
      | workspace:
          MingaEditor.Session.State.set_editing(
            workspace,
            MingaEditor.VimState.cancel_normal_input(vim)
          )
    }
  end

  defp do_cancel_pending(%EditorState{} = state),
    do: Editing.update_mode_state(state, &Mode.clear_pending/1)

  @doc "Executes one synthetic :normal key without recording it as physical input."
  @spec normal_command_key(EditorState.t(), Mode.key()) :: EditorState.t()
  def normal_command_key(state, {codepoint, modifiers}),
    do: dispatch_vim_key(state, codepoint, modifiers, :synthetic)

  @spec dispatch_vim_key(
          EditorState.t(),
          non_neg_integer(),
          non_neg_integer(),
          key_source()
        ) ::
          EditorState.t()
  defp dispatch_vim_key(state, codepoint, modifiers, source \\ :physical) do
    key = {codepoint, modifiers}
    old_mode = CoreEditing.mode(state)

    # Route through EditingModel.Vim, which delegates to Mode.process/3.
    # This proves the EditingModel abstraction under real load. When CUA
    # (#306) arrives, this call site dispatches through the active editing
    # model instead of hardcoding Vim.
    mode_state = populate_mode_tries(Editing.mode_state(state), old_mode, state)
    vim_state = VimModel.from_editor(old_mode, mode_state)
    {new_mode, commands, new_vim_state} = VimModel.process_key(vim_state, key)
    {_, new_mode_state} = VimModel.to_editor(new_vim_state)

    recording = recording(state, source)

    case admit_key_command(new_mode, commands, new_mode_state, state, key) do
      {:parser_operator, command, state} ->
        transition = {old_mode, mode_state, new_mode, new_mode_state, key}
        dispatch_parser_operator(state, command, transition, recording, source)

      {new_mode, commands, new_mode_state, state, executed?} ->
        transition = {old_mode, mode_state, new_mode, new_mode_state, key}
        finish_vim_key(state, transition, commands, executed?, recording, source)
    end
  end

  @spec recording(EditorState.t(), key_source()) :: recording()
  defp recording(_state, :synthetic), do: {false, false}

  defp recording(state, :physical) do
    {
      not ChangeRecorder.replaying?(Editing.change_recorder(state)),
      not MacroRecorder.replaying?(Editing.macro_recorder(state))
    }
  end

  @spec finish_vim_key(
          EditorState.t(),
          key_transition(),
          [Mode.command()],
          boolean(),
          recording(),
          key_source()
        ) ::
          EditorState.t()
  defp finish_vim_key(
         state,
         {old_mode, mode_state, new_mode, new_mode_state, _key} = transition,
         commands,
         executed?,
         recording,
         source
       ) do
    state = record_key(state, transition, commands, executed?, recording)

    # Guard: block mutating mode transitions on read-only buffers.
    # Covers insert, replace, and operator-pending for mutating operators
    # (delete, change, indent, dedent, reindent, comment). Yank is allowed
    # because it doesn't modify the buffer.
    {new_mode, commands, new_mode_state, state} =
      guard_read_only(new_mode, commands, new_mode_state, state)

    # When transitioning INTO visual or command mode, adjust mode_state.
    new_mode_state =
      ModeTransitions.adjust(new_mode_state, old_mode, new_mode, state)

    # Stamp the active buffer's filetype onto mode state so mode modules
    # can resolve filetype-scoped bindings without a side-channel lookup.
    new_mode_state = set_mode_filetype(new_mode_state, state)

    base_state = %{
      state
      | workspace:
          MingaEditor.Session.State.transition_mode(state.workspace, new_mode, new_mode_state)
    }

    # Fire mode change hook and break undo coalescing.
    if old_mode != new_mode do
      buffer = base_state.workspace.buffers.active

      if not executed? and is_pid(buffer) and
           not InFileReview.document_write_pending?(state, buffer),
         do: Buffer.break_undo_coalescing(buffer)

      Minga.Events.broadcast(
        :mode_changed,
        %Minga.Events.ModeEvent{old: old_mode, new: new_mode},
        base_state.extension_surfaces.events_registry
      )
    end

    base_state =
      base_state
      |> sync_command_completion_overlay(old_mode, new_mode)
      |> sync_insert_completion_overlay(old_mode, new_mode)
      |> WhichKeyWorkflow.sync_mode_prefix(mode_state, new_mode_state)

    leaving_mode_state = if old_mode != new_mode, do: mode_state, else: nil

    after_commands =
      execute_pending_commands(
        base_state,
        commands,
        old_mode,
        leaving_mode_state,
        executed?,
        source
      )

    # When a command changed mode (e.g. substitute confirm, search), ensure
    # completions tied to the prior mode are dismissed cleanly.
    result =
      after_commands
      |> sync_command_completion_overlay(old_mode, CoreEditing.mode(after_commands))
      |> sync_insert_completion_overlay(old_mode, CoreEditing.mode(after_commands))

    # When leaving :tool_confirm, check if more tools were queued during
    # the session and re-enter :tool_confirm to prompt for them.
    prompts = ToolPromptWorkflow.prompts(result)
    pending = ToolPrompts.queue(prompts)

    if old_mode == :tool_confirm and CoreEditing.mode(result) == :normal and pending != [] do
      ms = ToolPromptWorkflow.confirm_state(pending, ToolPrompts.declined(prompts))

      %{
        result
        | workspace:
            MingaEditor.Session.State.transition_mode(result.workspace, :tool_confirm, ms)
      }
    else
      result
    end
  end

  # Preserve the recording decision made in the replay frame, even when the
  # command commits after the replay stack has unwound.
  @spec record_key(EditorState.t(), key_transition(), [Mode.command()], boolean(), recording()) ::
          EditorState.t()
  defp record_key(state, _transition, _commands, _executed?, {false, _}), do: state

  defp record_key(
         state,
         {old, _, new, mode_state, key},
         commands,
         executed?,
         {true, record_macro?}
       ) do
    state = record_admitted_change(state, old, {new, mode_state}, commands, key, executed?)

    if record_macro?, do: MacroReplay.maybe_record_key(state, key, commands), else: state
  end

  @spec dispatch_parser_operator(
          EditorState.t(),
          Mode.command(),
          key_transition(),
          recording(),
          key_source()
        ) :: EditorState.t()
  defp dispatch_parser_operator(state, command, transition, recording, source) do
    pending = Editing.mode_state(state)
    ref = make_ref()

    settle = fn
      state, :resume ->
        finish_vim_key(state, transition, [command], true, recording, source)

      state, :abort ->
        # A focus handoff may already have installed another pane's mode.
        if CoreEditing.mode(state) == :operator_pending and Editing.mode_state(state) == pending,
          do: cancel_parser_operator(state, transition, recording, source),
          else: state
    end

    core = &admit_parser_core(&1, command, ref, settle)
    entry_key = Ordered.waiting_for(state)

    state =
      Advice.wrap_at_completion(
        state.interaction.advice_table,
        command_name(command),
        core,
        &settle_after_advice(&1, &2, entry_key)
      ).(state)

    if Ordered.command_waiting?(state, ref), do: state, else: settle.(state, :abort)
  end

  @spec admit_parser_core(EditorState.t(), Mode.command(), reference(), (EditorState.t(),
                                                                         Ordered.outcome() ->
                                                                           EditorState.t())) ::
          EditorState.t()
  defp admit_parser_core(state, command, ref, settle) do
    if MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command) do
      case Ordered.observe_command(state, &execute_admitted_command(&1, command)) do
        {:pending, state} -> state |> Ordered.claim_command(ref) |> Ordered.on_settle(settle)
        {:resume, state} -> settle.(state, :resume)
        {_rejected, state} -> settle.(state, :abort)
      end
    else
      settle.(state, :abort)
    end
  end

  @spec cancel_parser_operator(EditorState.t(), key_transition(), recording(), key_source()) ::
          EditorState.t()
  defp cancel_parser_operator(
         state,
         {old, old_state, _, _, key},
         {record_change?, record_macro?},
         source
       ) do
    cancelled = {old, old_state, :normal, Mode.initial_state(), key}

    state =
      if record_change? and record_macro?,
        do: MacroReplay.record_cancel_pending(state),
        else: state

    state
    |> Editing.reset_active_register()
    |> abort_operator_replay()
    |> finish_vim_key(cancelled, [], true, {record_change?, false}, source)
  end

  @spec run_commands(
          EditorState.t(),
          [Mode.command()],
          Mode.state() | nil,
          key_source(),
          (EditorState.t(), Ordered.outcome() -> EditorState.t())
        ) ::
          EditorState.t()
  defp run_commands(state, [], _leaving_mode_state, _source, finish), do: finish.(state, :resume)

  defp run_commands(state, [command | rest], leaving_mode_state, source, finish) do
    # :normal already owns its addressed buffer. Only fallback input needs a
    # frontend keyboard owner to admit editor commands.
    state =
      if source == :synthetic or
           MingaEditor.FocusOwner.admits_buffer_edit_command?(state, command),
         do: dispatch_command(state, command, leaving_mode_state),
         else: state

    case Ordered.waiting_for(state) do
      key when is_tuple(key) and elem(key, 0) in [:parser, :selection] ->
        Ordered.on_settle(state, fn
          state, :resume -> run_commands(state, rest, leaving_mode_state, source, finish)
          state, :abort -> finish.(state, :abort)
        end)

      _other ->
        run_commands(state, rest, leaving_mode_state, source, finish)
    end
  end

  @spec record_admitted_change(
          EditorState.t(),
          Mode.mode(),
          {Mode.mode(), Mode.state()},
          [Mode.command()],
          ChangeRecorder.key(),
          boolean()
        ) :: EditorState.t()
  defp record_admitted_change(state, :normal, _new_mode, _commands, _key, true), do: state

  # r records its resolved count and target on commit, not buffered prefixes.
  # A separate input owner (for instance Ctrl-G) may cancel the wait.
  defp record_admitted_change(
         state,
         :normal,
         {:normal, %Mode.State{pending: :replace}},
         [],
         _key,
         false
       ) do
    Editing.set_change_recorder(
      state,
      ChangeRecorder.clear_pending(Editing.change_recorder(state))
    )
  end

  defp record_admitted_change(
         %{workspace: %{editing: %{mode_state: %Mode.State{pending: :replace}}}} = state,
         :normal,
         {:normal, _mode_state},
         [],
         _key,
         false
       ) do
    state
    |> Editing.set_change_recorder(ChangeRecorder.clear_pending(Editing.change_recorder(state)))
    |> Editing.reset_active_register()
  end

  defp record_admitted_change(state, old_mode, {new_mode, _mode_state}, commands, key, _executed?) do
    ChangeTracking.maybe_record_change(state, old_mode, new_mode, commands, key)
  end

  @spec execute_pending_commands(
          EditorState.t(),
          [Mode.command()],
          Mode.mode(),
          Mode.state() | nil,
          boolean(),
          key_source()
        ) :: EditorState.t()
  defp execute_pending_commands(state, _commands, _old_mode, _leaving_mode_state, true, _source),
    do: state

  defp execute_pending_commands(state, commands, old_mode, leaving_mode_state, false, source) do
    motion_origin = replay_motion_origin(state, old_mode, commands)

    run_commands(state, commands, leaving_mode_state, source, fn state, _outcome ->
      abort_stationary_motion(state, motion_origin)
    end)
  end

  @doc """
  Dispatches a single command through the command registry and advice system.
  """
  @spec dispatch_command(EditorState.t(), Mode.command(), Mode.state() | nil) :: EditorState.t()
  def dispatch_command(state, cmd, leaving_mode_state \\ nil) do
    cmd_name = command_name(cmd)
    entry_key = Ordered.waiting_for(state)

    Advice.wrap_at_completion(
      state.interaction.advice_table,
      cmd_name,
      &execute_admitted_command(&1, cmd, leaving_mode_state),
      &settle_after_advice(&1, &2, entry_key)
    ).(state)
  end

  @spec settle_after_advice(
          EditorState.t(),
          (EditorState.t() -> EditorState.t()),
          Ordered.wait_key() | nil
        ) :: EditorState.t()
  defp settle_after_advice(state, after_advice, entry_key) do
    case Ordered.waiting_for(state) do
      key when is_tuple(key) and elem(key, 0) in [:parser, :selection] and key != entry_key ->
        Ordered.after_replay(state, fn
          state, :resume -> after_advice.(state)
          state, :abort -> state
        end)

      _not_suspended ->
        after_advice.(state)
    end
  end

  @doc "Executes a deferred semantic command whose input owner already admitted and advised it."
  @spec execute_admitted_command(EditorState.t(), Mode.command(), Mode.state() | nil) ::
          EditorState.t()
  def execute_admitted_command(state, cmd, leaving_mode_state \\ nil) do
    case Commands.execute(state, cmd, leaving_mode_state) do
      {next, {:dot_repeat, count}} -> ChangeTracking.replay_last_change(next, count)
      {next, {:replay_macro, register, count}} -> MacroReplay.replay(next, register, count)
      next -> next
    end
  end

  # Directional moves fail when they cannot move at all. Test the complete
  # counted command, not each repetition: 3j can succeed by moving only one row.
  # Absolute motions (0, $, gg, etc.) can succeed without changing position.
  @spec replay_motion_origin(EditorState.t(), Mode.mode(), [Mode.command()]) ::
          {pid(), Buffer.position()} | nil
  defp replay_motion_origin(
         %{workspace: %{buffers: %{active: buf}, editing: %{mode: :normal}}} = state,
         :normal,
         [command | _] = commands
       )
       when is_pid(buf) and
              command in [
                :move_left,
                :move_right,
                :move_up,
                :move_down,
                :move_logical_up,
                :move_logical_down
              ] do
    if MacroRecorder.replaying?(Editing.macro_recorder(state)) and
         Enum.all?(commands, &(&1 == command)) do
      {buf, Buffer.cursor(buf)}
    end
  end

  defp replay_motion_origin(_state, _old_mode, _commands), do: nil

  @spec abort_stationary_motion(EditorState.t(), {pid(), Buffer.position()} | nil) ::
          EditorState.t()
  defp abort_stationary_motion(state, {buf, origin}) do
    if state.workspace.buffers.active == buf and Buffer.cursor(buf) == origin,
      do: MacroReplay.abort(state),
      else: state
  end

  defp abort_stationary_motion(state, nil), do: state

  @spec admit_key_command(
          Mode.mode(),
          [Mode.command()],
          Mode.state(),
          EditorState.t(),
          ChangeRecorder.key()
        ) :: admission()
  defp admit_key_command(
         new_mode,
         [{name, _count} = command],
         mode_state,
         %{workspace: %{editing: %{mode: :normal}, buffers: %{active: buf}}} = state,
         key
       )
       when is_pid(buf) and name in [:delete_chars_at, :delete_chars_before] do
    admit_character_delete(new_mode, command, mode_state, state, key)
  end

  defp admit_key_command(
         :normal,
         [],
         mode_state,
         %{workspace: %{editing: %{mode: :operator_pending, mode_state: %{pending_find: dir}}}} =
           state,
         _key
       )
       when dir != nil do
    {:normal, [], mode_state, Editing.reset_active_register(state), false}
  end

  defp admit_key_command(
         new_mode,
         [command],
         mode_state,
         %{workspace: %{editing: %{mode: :operator_pending}, buffers: %{active: buf}}} = state,
         _key
       )
       when is_pid(buf) do
    case Commands.Helpers.prepare_operator_command(buf, state, command) do
      {:no_motion, state} ->
        state = Editing.reset_active_register(state)

        state =
          case command do
            {_, {:char_search_repeat, _, _}} -> abort_operator_replay(state)
            _ -> state
          end

        {:normal, [], Mode.initial_state(), state, false}

      {prepared, state} when parser_operator(prepared) ->
        {:parser_operator, prepared, state}

      {{_, {:char_search, _, _, _, _}} = prepared, state} ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, motion} = prepared, state}
      when name in [:delete_motion, :change_motion, :yank_motion] and
             motion in [:document_start, :document_end, :line_start, :first_non_blank] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, {:goto_line, _}} = prepared, state}
      when name in [:delete_motion, :change_motion, :yank_motion] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{:change_text_object, _, _} = prepared, state} ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {{name, :around, {:word, _count}} = prepared, state}
      when name in [:delete_text_object, :yank_text_object] ->
        admit_committed_operator(new_mode, prepared, mode_state, state)

      {prepared, state} ->
        admit_counted_line_end(new_mode, [prepared], mode_state, state)
    end
  end

  defp admit_key_command(new_mode, commands, mode_state, state, _key),
    do: admit_counted_line_end(new_mode, commands, mode_state, state)

  @spec admit_character_delete(
          Mode.mode(),
          Mode.command(),
          Mode.state(),
          EditorState.t(),
          ChangeRecorder.key()
        ) :: {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
  defp admit_character_delete(new_mode, command, mode_state, state, key) do
    # Keep the existing window-based Insert guard, but the subsequent buffer
    # receipt decides whether an advised deletion may actually change text.
    case guard_read_only(new_mode, [command], mode_state, state) do
      {:normal, [], mode_state, rejected} ->
        {:normal, [], mode_state, rejected, true}

      {mode, [^command], mode_state, state} ->
        execute_character_delete(mode, command, mode_state, state, key)
    end
  end

  @spec execute_character_delete(
          Mode.mode(),
          Mode.command(),
          Mode.state(),
          EditorState.t(),
          ChangeRecorder.key()
        ) :: {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
  defp execute_character_delete(new_mode, command, mode_state, state, key) do
    execute = &commit_character_delete(&1, command, new_mode, mode_state, key)

    state = Advice.wrap(state.interaction.advice_table, command_name(command), execute).(state)

    case CoreEditing.mode(state) do
      :normal ->
        normal_state = if new_mode == :normal, do: mode_state, else: Mode.initial_state()
        recorder = ChangeRecorder.clear_pending(Editing.change_recorder(state))
        {:normal, [command], normal_state, Editing.set_change_recorder(state, recorder), true}

      mode ->
        {mode, [command], Editing.mode_state(state), state, true}
    end
  end

  @spec commit_character_delete(
          EditorState.t(),
          Mode.command(),
          Mode.mode(),
          Mode.state(),
          ChangeRecorder.key()
        ) :: EditorState.t()
  defp commit_character_delete(
         %{workspace: %{buffers: %{active: nil}}} = state,
         _command,
         _new_mode,
         _mode_state,
         _key
       ),
       do: ChangeTracking.reject_character_delete(state)

  defp commit_character_delete(
         %{workspace: %{buffers: %{active: buf}}} = state,
         command,
         new_mode,
         mode_state,
         key
       ) do
    undo = if new_mode == :insert, do: :separate, else: :coalesce
    caret = if new_mode == :insert, do: :insertion, else: :block

    case Commands.Editing.apply_character_delete(state, buf, command, undo, caret) do
      {:ok, committed} ->
        committed
        |> ChangeTracking.maybe_record_change(:normal, new_mode, [command], key)
        |> install_mode(new_mode, mode_state)

      {:error, rejected} ->
        ChangeTracking.reject_character_delete(rejected)
    end
  end

  # These operators commit inside advised execution before we record the key
  # or announce Insert. The pending mode is retained on a rejected commit.
  @spec admit_committed_operator(Mode.mode(), Mode.command(), Mode.state(), EditorState.t()) ::
          {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t(), boolean()}
  defp admit_committed_operator(new_mode, command, mode_state, state) do
    name = elem(command, 0)
    pending_state = Editing.mode_state(state)

    execute = fn advised_state ->
      result =
        case advised_state.workspace.buffers.active do
          nil -> {:error, advised_state}
          buf -> apply_advised_operator(buf, advised_state, command)
        end

      case result do
        {:ok, committed} ->
          install_mode(committed, new_mode, mode_state)

        {:error, rejected} ->
          install_mode(rejected, :operator_pending, pending_state)
      end
    end

    state = Advice.wrap(state.interaction.advice_table, name, execute).(state)

    case CoreEditing.mode(state) do
      :operator_pending ->
        state = state |> Editing.reset_active_register() |> abort_operator_replay()
        {:normal, [], Mode.initial_state(), state, false}

      mode ->
        {mode, [command], Editing.mode_state(state), state, true}
    end
  end

  @spec apply_advised_operator(pid(), EditorState.t(), Mode.command()) ::
          {:ok, EditorState.t()} | {:error, EditorState.t()}
  defp apply_advised_operator(buf, state, {:delete_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :delete)

  defp apply_advised_operator(buf, state, {:change_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :change)

  defp apply_advised_operator(buf, state, {:yank_motion, motion}),
    do: Commands.Helpers.apply_committed_operator(buf, state, motion, :yank)

  defp apply_advised_operator(_buf, state, {name, _, _} = command)
       when name in [:change_text_object, :delete_text_object, :yank_text_object],
       do: Commands.Operators.apply_text_object(state, command)

  defp apply_advised_operator(buf, state, {name, search}),
    do: Commands.Editing.apply_char_line_operator(buf, state, search, name)

  @spec install_mode(EditorState.t(), Mode.mode(), Mode.state()) :: EditorState.t()
  defp install_mode(state, mode, mode_state) do
    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, mode, mode_state)
    }
  end

  @spec abort_operator_replay(EditorState.t()) :: EditorState.t()
  defp abort_operator_replay(state),
    do: state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

  defp admit_counted_line_end(new_mode, commands, mode_state, state) do
    if counted_line_end_command?(commands) and counted_line_end_on_last_line?(state) do
      {:normal, [], Mode.initial_state(), Editing.reset_active_register(state), false}
    else
      {new_mode, commands, mode_state, state, false}
    end
  end

  @spec counted_line_end_command?([Mode.command()]) :: boolean()
  defp counted_line_end_command?([
         {operator, :line_end, _count}
       ])
       when operator in [
              :change_motion_counted,
              :delete_motion_counted,
              :yank_motion_counted
            ],
       do: true

  defp counted_line_end_command?(_commands), do: false

  @spec counted_line_end_on_last_line?(EditorState.t()) :: boolean()
  defp counted_line_end_on_last_line?(%{workspace: %{buffers: %{active: nil}}}), do: false

  defp counted_line_end_on_last_line?(%{workspace: %{buffers: %{active: buf}}}) do
    {line, _col} = Buffer.cursor(buf)
    line == Buffer.line_count(buf) - 1
  end

  @spec command_name(Mode.command()) :: atom()
  defp command_name(cmd) when is_atom(cmd), do: cmd
  defp command_name(cmd) when is_tuple(cmd), do: elem(cmd, 0)
  defp command_name(cmd) when is_list(cmd), do: :multi
  defp command_name(_cmd), do: :unknown

  # Checks whether the buffer in the active window is read-only.
  # Prefers the active window's buffer over state.workspace.buffers.active, since popup
  # windows may display a different buffer than the one tracked in the
  # buffers struct.
  @spec active_buffer_read_only?(EditorState.t()) :: boolean()
  defp active_buffer_read_only?(state) do
    # When the agent input is focused, the target buffer is the prompt
    # buffer (which is writable), not the read-only chat buffer.
    if state.workspace.agent_ui.panel.input_focused do
      false
    else
      check_window_buffer_read_only(state)
    end
  end

  @spec check_window_buffer_read_only(EditorState.t()) :: boolean()
  defp check_window_buffer_read_only(
         %{workspace: %{windows: %{map: map, active: active_id}}} = state
       ) do
    buf =
      case Map.fetch(map, active_id) do
        {:ok, %{content: {:buffer, buffer}}} -> buffer
        {:ok, _semantic_window} -> nil
        :error -> state.workspace.buffers.active
      end

    buf != nil and Buffer.read_only?(buf)
  catch
    :exit, _ -> false
  end

  # ── Read-only guard for mode transitions ──────────────────────────────────

  @read_only_msg "Buffer is read-only"

  @spec guard_read_only(Mode.mode(), [Mode.command()], Mode.state(), EditorState.t()) ::
          {Mode.mode(), [Mode.command()], Mode.state(), EditorState.t()}
  defp guard_read_only(mode, commands, mode_state, state)
       when mode in [:insert, :replace] do
    if active_buffer_read_only?(state) do
      state =
        case commands do
          [{:delete_chars_at, _count}] -> ChangeTracking.reject_character_delete(state)
          _ -> state
        end

      {:normal, [], Mode.initial_state(),
       MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, @read_only_msg)}
    else
      {mode, commands, mode_state, state}
    end
  end

  defp guard_read_only(:operator_pending, commands, mode_state, state) do
    if mutating_operator?(mode_state) and active_buffer_read_only?(state) do
      {:normal, [], Mode.initial_state(),
       MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, @read_only_msg)}
    else
      {:operator_pending, commands, mode_state, state}
    end
  end

  defp guard_read_only(mode, commands, mode_state, state) do
    {mode, commands, mode_state, state}
  end

  @mutating_operators [:delete, :change, :indent, :dedent, :reindent, :comment]

  @spec mutating_operator?(Mode.state()) :: boolean()
  defp mutating_operator?(%Minga.Mode.OperatorPendingState{operator: op}),
    do: op in @mutating_operators

  defp mutating_operator?(_), do: false

  # ── Filetype stamping ──────────────────────────────────────────────────────

  @spec set_mode_filetype(Mode.state(), EditorState.t()) :: Mode.state()
  defp set_mode_filetype(%{filetype: _} = mode_state, state) do
    filetype = active_filetype(state)
    %{mode_state | filetype: filetype}
  end

  defp set_mode_filetype(mode_state, _state), do: mode_state

  @spec active_filetype(EditorState.t()) :: atom()
  defp active_filetype(%{workspace: %{buffers: %{active: nil}}}), do: :text

  defp active_filetype(
         %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: mode_state}}} = state
       ) do
    if InFileReview.rejecting_buffer?(state, buf),
      do: Map.get(mode_state, :filetype, :text),
      else: Buffer.filetype(buf)
  catch
    :exit, _ -> :text
  end

  # ── Command completion overlay lifecycle ──────────────────────────────────

  @doc false
  @spec refresh_command_completion(EditorState.t()) :: EditorState.t()
  def refresh_command_completion(state),
    do: sync_command_completion_overlay(state, :command, :command)

  @spec sync_command_completion_overlay(EditorState.t(), Mode.mode(), Mode.mode()) ::
          EditorState.t()
  defp sync_command_completion_overlay(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         _old_mode,
         :command
       ) do
    modal_tag = MingaEditor.State.ModalOverlay.tag(modal)

    if is_nil(state.session.pending_quit) and modal_tag in [:none, :command_completion] do
      ms = Editing.mode_state(state)
      {candidates, total} = MinibufferData.complete_ex_command(ms.input)
      selected = MinibufferData.clamp_index(ms.candidate_index, length(candidates))

      payload =
        MingaEditor.Shell.Traditional.ModalWorkflow.new_command_completion_payload(
          state,
          candidates: candidates,
          selected: selected,
          filter_text: ms.input,
          total: total
        )

      MingaEditor.Shell.Traditional.ModalWorkflow.open(state, {:command_completion, payload})
    else
      state
    end
  end

  defp sync_command_completion_overlay(
         %{shell_runtime: %{state: %{modal: {:command_completion, _}}}} = state,
         _old_mode,
         new_mode
       )
       when new_mode != :command,
       do: MingaEditor.Shell.Traditional.ModalWorkflow.close(state)

  defp sync_command_completion_overlay(state, _old_mode, _new_mode), do: state

  @spec sync_insert_completion_overlay(EditorState.t(), Mode.mode(), Mode.mode()) ::
          EditorState.t()
  defp sync_insert_completion_overlay(
         %{shell_runtime: %{state: %{modal: modal}}} = state,
         _old_mode,
         new_mode
       )
       when new_mode != :insert do
    if MingaEditor.State.ModalOverlay.match(modal, :completion) do
      MingaEditor.CompletionHandling.dismiss(state)
    else
      state
    end
  end

  defp sync_insert_completion_overlay(state, _old_mode, _new_mode), do: state

  # ── Mode trie population ──────────────────────────────────────────────────
  # Populates leader_trie, normal_bindings, normal_prefix_trie, and mode_trie on the mode state
  # so Mode FSM modules (Layer 0) never need to call the Keymap GenServer
  # (Layer 1) directly.

  @spec populate_mode_tries(Mode.state(), Mode.mode(), EditorState.t()) :: Mode.state()
  defp populate_mode_tries(%Minga.Mode.State{} = mode_state, mode, state) do
    normal_prefix_trie = fetch_normal_prefix_trie(state)

    %{
      mode_state
      | leader_trie: leader_trie(state),
        normal_bindings: fetch_normal_bindings(state),
        normal_prefix_trie: normal_prefix_trie,
        mode_trie: fetch_mode_trie(state, mode, active_filetype(state))
    }
    |> reset_stale_normal_prefix(mode_state.normal_prefix_trie, normal_prefix_trie)
  end

  defp populate_mode_tries(%Minga.Mode.VisualState{} = mode_state, :visual, state) do
    %{
      mode_state
      | mode_trie: fetch_mode_trie(state, :visual, active_filetype(state)),
        leader_trie: fetch_visual_leader_trie(state)
    }
  end

  defp populate_mode_tries(%{mode_trie: _} = mode_state, mode, state) do
    %{mode_state | mode_trie: fetch_mode_trie(state, mode, active_filetype(state))}
  end

  defp populate_mode_tries(mode_state, _mode, _state), do: mode_state

  @spec reset_stale_normal_prefix(
          Mode.state(),
          Bindings.node_t() | nil,
          Bindings.node_t()
        ) :: Mode.state()
  defp reset_stale_normal_prefix(
         %Minga.Mode.State{prefix_node: %Bindings.Node{}} = mode_state,
         previous,
         current
       )
       when previous != current do
    %{mode_state | prefix_node: nil, prefix_keys: []}
  end

  defp reset_stale_normal_prefix(mode_state, _previous, _current), do: mode_state

  @spec fetch_visual_leader_trie(EditorState.t()) :: Bindings.node_t()
  defp fetch_visual_leader_trie(%{workspace: %{buffers: %{active: buffer}}} = state)
       when is_pid(buffer) do
    visual_leader_trie(leader_trie(state), buffer, Buffer.sync_revision(buffer))
  catch
    :exit, _ -> Bindings.new()
  end

  defp fetch_visual_leader_trie(_state), do: Bindings.new()

  @spec visual_leader_trie(Bindings.node_t(), pid(), {non_neg_integer(), non_neg_integer()}) ::
          Bindings.node_t()
  defp visual_leader_trie(root, buffer, revision) do
    Enum.reduce(root.children, Bindings.new(), fn {group_key, group}, acc ->
      Enum.reduce(group.children, acc, fn
        {key, %{command: command, description: description}}, acc
        when group_key == {?a, 0} and command in [:keep_minga_change, :reject_minga_change] ->
          Bindings.bind(
            acc,
            [group_key, key],
            {:review_visual, buffer, revision, command},
            description
          )

        {key, %{command: :inspect_modeline, description: description}}, acc
        when group_key == {?h, 0} ->
          Bindings.bind(acc, [group_key, key], :inspect_modeline, description)

        {key, %{command: :agent_new_task, description: description}}, acc ->
          Bindings.bind(acc, [{?a, 0}, key], :agent_new_task, description)

        _binding, acc ->
          acc
      end)
    end)
  end

  @doc "Returns the dispatch leader trie, including GUI-only extension leader bindings."
  @spec leader_trie(EditorState.t()) :: Minga.Keymap.Bindings.node_t()
  def leader_trie(state) do
    state.interaction.keymap_server
    |> Keymap.leader_trie()
    |> add_gui_only_leader_bindings(state)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "leader_trie unavailable; falling back to defaults")
      Keymap.default_leader_trie() |> add_gui_only_leader_bindings(state)
  end

  @spec add_gui_only_leader_bindings(Bindings.node_t(), EditorState.t()) :: Bindings.node_t()
  defp add_gui_only_leader_bindings(trie, state) do
    if MingaEditor.Frontend.gui?(state.frontend.capabilities) and
         match?(
           {:ok, _},
           Command.Registry.lookup(state.interaction.command_registry, :git_diff_toggle_layout)
         ) do
      trie
      |> promote_default_diff_binding_for_gui()
      |> bind_gui_side_by_side_if_missing()
    else
      trie
    end
  end

  @spec promote_default_diff_binding_for_gui(Bindings.node_t()) :: Bindings.node_t()
  defp promote_default_diff_binding_for_gui(%Bindings.Node{} = trie) do
    case Bindings.lookup_sequence(trie, [{?g, 0}, {?d, 0}]) do
      {:command, :git_diff_file, _description} ->
        trie
        |> Bindings.unbind([{?g, 0}, {?d, 0}])
        |> Bindings.bind_prefix([{?g, 0}, {?d, 0}], "Diff")
        |> Bindings.bind([{?g, 0}, {?d, 0}, {?f, 0}], :git_diff_file, "View diff")

      _ ->
        trie
    end
  end

  @spec bind_gui_side_by_side_if_missing(Bindings.node_t()) :: Bindings.node_t()
  defp bind_gui_side_by_side_if_missing(%Bindings.Node{} = trie) do
    case Bindings.lookup_sequence(trie, [{?g, 0}, {?d, 0}, {?s, 0}]) do
      :not_found ->
        Bindings.bind(
          trie,
          [{?g, 0}, {?d, 0}, {?s, 0}],
          :git_diff_toggle_layout,
          "Toggle side-by-side diff"
        )

      _ ->
        trie
    end
  end

  @doc "Resolves registered-command chords using the current mode and scope without running input handlers."
  @spec command_bindings(EditorState.t(), atom()) ::
          {:ok, %{atom() => [String.t()]}} | :unavailable
  def command_bindings(state, filetype) do
    scope = state.workspace.keymap_scope
    mode = CoreEditing.mode(state)

    if scope in [:editor, :agent] and mode in [:normal, :visual, :insert] and
         not CoreEditing.owns_next_key?(state) and
         not home_keys?(state) and
         not Enum.any?(MingaEditor.Input.surface_handler_entries(state), fn {_, source} ->
           source != :builtin
         end) do
      inspect_routes(state, mode, filetype)
    else
      :unavailable
    end
  end

  @spec home_keys?(EditorState.t()) :: boolean()
  defp home_keys?(state),
    do:
      not is_nil(state.workspace.launchpad) and MingaEditor.Input.EmptyState.showing_home?(state)

  @spec inspect_routes(EditorState.t(), Mode.mode(), atom()) :: {:ok, %{atom() => [String.t()]}}
  defp inspect_routes(state, mode, filetype) do
    {model, mode_state, candidates} = help_mode_routes(state, mode, filetype)
    scope_candidates = MingaEditor.Input.Scoped.command_chords(state)
    global = [[{?s, 2}], [{?s, 8}], [{?q, 2}]]

    bindings =
      (candidates ++ scope_candidates ++ global)
      |> Enum.uniq()
      |> Enum.reduce(%{}, fn sequence, grouped ->
        case inspect_route(state, model, mode_state, sequence) do
          nil ->
            grouped

          command ->
            key = format_help_sequence(model, sequence)

            Map.update(
              grouped,
              command,
              [key],
              &[key | &1]
            )
        end
      end)
      |> Map.new(fn {command, keys} -> {command, keys |> Enum.uniq() |> Enum.sort()} end)

    {:ok, bindings}
  end

  @spec format_help_sequence(module(), [Bindings.key()]) :: String.t()
  defp format_help_sequence(CUAModel, [{codepoint, mods}])
       when codepoint in ?a..?z and band(mods, 1) != 0,
       do: "S-" <> Bindings.format_key({codepoint, mods - 1})

  defp format_help_sequence(_model, keys), do: Bindings.format_sequence(keys)

  @spec help_mode_routes(EditorState.t(), Mode.mode(), atom()) ::
          {module(), Mode.state() | Bindings.node_t(), [[Bindings.key()]]}
  defp help_mode_routes(state, mode, filetype) do
    case CoreEditing.active_model(state) do
      VimModel -> help_vim_routes(state, mode, filetype)
      model -> help_cua_routes(state, model, filetype)
    end
  end

  @spec help_vim_routes(EditorState.t(), Mode.mode(), atom()) ::
          {module(), Mode.state(), [[Bindings.key()]]}
  defp help_vim_routes(state, mode, filetype) do
    current = Editing.mode_state(state)
    server = state.interaction.keymap_server
    root = leader_trie(state)
    trie = fetch_mode_trie(state, mode, filetype)

    {prepared, leader, normal} =
      case {mode, current} do
        {:normal, %Mode.State{} = normal} ->
          leader = Commands.leader_with_mode_leader(state, root, filetype)
          bindings = Keymap.normal_bindings(server)

          {%{
             normal
             | leader_trie: leader,
               normal_bindings: bindings,
               normal_prefix_trie: Keymap.normal_prefix_trie(server),
               filetype: filetype
           }, leader, Map.keys(bindings)}

        {:visual, %Mode.VisualState{} = visual} ->
          leader =
            if is_pid(state.workspace.buffers.active),
              do: visual_leader_trie(root, state.workspace.buffers.active, {0, 0}),
              else: Bindings.new()

          {%{visual | leader_trie: leader, mode_trie: trie}, leader, []}

        {:insert, %{mode_trie: _trie} = insert} ->
          {%{insert | mode_trie: trie}, Bindings.new(), []}
      end

    leader_paths = Enum.map(binding_paths(leader), &[{32, 0} | &1])

    prefix_paths =
      case prepared do
        %Mode.State{normal_prefix_trie: %Bindings.Node{} = prefix_trie} ->
          binding_paths(prefix_trie)

        _other ->
          []
      end

    {VimModel, prepared,
     Enum.map(normal, &[&1]) ++ prefix_paths ++ leader_paths ++ binding_paths(trie)}
  end

  @spec help_cua_routes(EditorState.t(), module(), atom()) ::
          {module(), Bindings.node_t(), [[Bindings.key()]]}
  defp help_cua_routes(state, model, filetype) do
    native? = MingaEditor.Frontend.gui?(state.frontend.capabilities)

    leader =
      if (native? and MingaEditor.Input.CUA.SpaceLeader.active?(state)) or
           MingaEditor.Input.CUA.TUISpaceLeader.active?(state) do
        root = Keymap.leader_trie(state.interaction.keymap_server)
        Commands.leader_with_mode_leader(state, root, filetype)
      else
        Bindings.new()
      end

    direct = Enum.map(CUAModel.document_keys(), &[&1])
    {model, leader, direct ++ Enum.map(binding_paths(leader), &[{32, 0} | &1])}
  end

  @spec binding_paths(Bindings.node_t() | nil) :: [[Bindings.key()]]
  defp binding_paths(nil), do: []
  defp binding_paths(node), do: Enum.map(Bindings.commands(node), &elem(&1, 0))

  @spec inspect_route(EditorState.t(), module(), Mode.state() | Bindings.node_t(), [
          Bindings.key()
        ]) :: atom() | nil
  defp inspect_route(state, model, mode_state, [first | rest] = sequence) do
    import MingaEditor.Input.Interrupt, only: [is_interrupt_key: 2]

    unless Enum.any?(sequence, fn {cp, mods} -> is_interrupt_key(cp, mods) end) do
      case MingaEditor.Input.Scoped.command_route(state, first) do
        {:command, command} when rest == [] -> command
        {:prefix, node} -> trie_command(node, rest)
        :not_found -> inspect_fallback(state, model, mode_state, sequence)
        _other -> nil
      end
    end
  end

  @spec inspect_fallback(EditorState.t(), module(), Mode.state() | Bindings.node_t(), [
          Bindings.key()
        ]) :: atom() | nil
  defp inspect_fallback(state, model, mode_state, [first | rest] = sequence) do
    case MingaEditor.Input.GlobalBindings.command_for_chord(state, first) do
      nil -> inspect_model_route(state, model, mode_state, sequence)
      command when rest == [] -> command
      _shadowed -> nil
    end
  end

  @spec inspect_model_route(EditorState.t(), module(), Mode.state() | Bindings.node_t(), [
          Bindings.key()
        ]) :: atom() | nil
  defp inspect_model_route(state, VimModel, prepared, [first | rest] = keys) do
    unless MingaEditor.Input.AgentNav.consumes_key?(state, first) or
             Enum.any?(rest, &MingaEditor.Input.GlobalBindings.command_for_chord(state, &1)) do
      CoreEditing.mode(state)
      |> VimModel.from_editor(prepared)
      |> walk_vim_route(keys)
    end
  end

  defp inspect_model_route(_state, _model, leader, [{32, 0} | [_ | _] = keys]),
    do: trie_command(leader, keys)

  defp inspect_model_route(state, CUAModel, _leader, [key]) do
    unless MingaEditor.Input.AgentNav.consumes_key?(state, key),
      do: MingaEditor.Input.CUA.Dispatch.command_for_key(state, key)
  end

  defp inspect_model_route(_state, _model, _leader, _keys), do: nil

  @spec trie_command(Bindings.node_t(), [Bindings.key()]) :: atom() | nil
  defp trie_command(node, keys) do
    case Bindings.lookup_sequence(node, keys) do
      {:command, command, _description} when is_atom(command) -> command
      _ -> nil
    end
  end

  @spec walk_vim_route(VimModel.t(), [Bindings.key()]) :: atom() | nil
  defp walk_vim_route(vim, [key | rest]) do
    case VimModel.process_key(vim, key) do
      {_mode, commands, _next} when rest == [] ->
        Enum.find_value(commands, &routed_command/1)

      {_mode, [], next} ->
        walk_vim_route(next, rest)

      {_mode, [{operation, _node}], next} when operation in [:leader_start, :leader_progress] ->
        walk_vim_route(next, rest)

      _intercepted ->
        nil
    end
  end

  @spec routed_command(Mode.command()) :: atom() | nil
  defp routed_command(:leader_cancel), do: nil
  defp routed_command(command) when is_atom(command), do: command
  defp routed_command({command, count}) when is_atom(command) and is_integer(count), do: command
  defp routed_command({:review_visual, _buffer, _revision, command}), do: command
  defp routed_command(_other), do: nil

  @spec fetch_normal_bindings(EditorState.t()) :: %{
          Minga.Keymap.Bindings.key() => {atom(), String.t()}
        }
  defp fetch_normal_bindings(state) do
    Keymap.normal_bindings(state.interaction.keymap_server)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "normal_bindings unavailable; falling back to defaults")
      Keymap.default_normal_bindings()
  end

  @spec fetch_normal_prefix_trie(EditorState.t()) :: Bindings.node_t()
  defp fetch_normal_prefix_trie(state) do
    Keymap.normal_prefix_trie(state.interaction.keymap_server)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "normal_prefix_trie unavailable; falling back to defaults")
      Keymap.default_normal_prefix_trie()
  end

  @spec fetch_mode_trie(EditorState.t(), Mode.mode(), atom()) ::
          Minga.Keymap.Bindings.node_t() | nil
  defp fetch_mode_trie(state, mode, filetype) when mode in [:insert, :visual] do
    keymap_server = state.interaction.keymap_server
    global = Keymap.mode_trie(keymap_server, mode)
    ft = Minga.Keymap.Active.filetype_mode_trie(keymap_server, filetype, mode)
    merge_tries(global, ft)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "mode_trie unavailable for #{inspect(mode)}; using nil")
      nil
  end

  defp fetch_mode_trie(state, mode, _filetype) when mode in [:operator_pending, :command] do
    Keymap.mode_trie(state.interaction.keymap_server, mode)
  catch
    :exit, _ ->
      Minga.Log.warning(:config, "mode_trie unavailable for #{inspect(mode)}; using nil")
      nil
  end

  defp fetch_mode_trie(_state, _mode, _filetype), do: nil

  # Merges filetype-specific bindings (including nested prefix tries) on top of global mode bindings.
  @spec merge_tries(Minga.Keymap.Bindings.node_t(), Minga.Keymap.Bindings.node_t()) ::
          Minga.Keymap.Bindings.node_t()
  defp merge_tries(base, ft), do: Minga.Keymap.Bindings.merge(base, ft)
end
