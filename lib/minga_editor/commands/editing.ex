defmodule MingaEditor.Commands.Editing do
  @moduledoc """
  Single-key and multi-key editing commands: insert/delete, join, replace,
  case toggle, indent/dedent, undo/redo, and paste.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias Minga.Buffer.Document
  alias Minga.Buffer.Operation
  alias Minga.Buffer.Position
  alias Minga.Language
  alias Minga.Editing.Motion.Char
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.ParserQuery

  alias MingaEditor.ChangeTracking
  alias MingaEditor.Commands.Helpers
  alias MingaEditor.Indent
  alias MingaEditor.MacroReplay
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.ResultListWorkflow
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.UI.Highlight
  alias MingaEditor.State.Registers

  alias Minga.Mode
  alias Minga.Mode.ReplaceState
  alias Minga.Mode.VisualState

  @type state :: EditorState.t()

  @typep line_range :: {non_neg_integer(), non_neg_integer()}
  @typep line_target :: {state(), pid(), line_range()}
  @typep char_line_action :: :indent_motion | :dedent_motion | :comment_motion
  @typep line_operation :: :indent_motion | :dedent_motion | :comment_motion | :reindent_motion
  @typep char_search ::
           {:char_search, Char.direction(), String.t(), pos_integer(), Char.search_kind()}

  @command_specs [
    {:delete_before, "Delete character before cursor (backspace)", true},
    {:delete_at, "Delete character at cursor (delete)", true},
    {:insert_newline, "Insert a newline at cursor", true},
    {:insert_tab, "Insert indentation at cursor", true},
    {:insert_line_below, "Insert line below", true},
    {:insert_line_above, "Insert line above", true},
    {:join_lines, "Join lines", true},
    {:toggle_case, "Toggle character case", true},
    {:replace_restore, "Restore replaced character", true},
    {:undo, "Undo the last change", true},
    {:redo, "Redo the last undone change", true},
    {:undo_agent_session, "Reject all changes from the latest Minga task in this buffer", true},
    {:keep_blocking_change, "Keep the Minga change blocking your undo", true},
    {:reject_blocking_change, "Reject the Minga change blocking your undo", true},
    {:keep_minga_change, "Keep the Minga change at the cursor or in the selection", true},
    {:reject_minga_change, "Reject the Minga change at the cursor or in the selection", true},
    {:act_menu, "Act on the current target", false},
    {:result_list_visit, "Visit result list row", true},
    {:result_list_close, "Close result list", true},
    {:paste_before, "Paste before cursor", true},
    {:paste_after, "Paste after cursor", true},
    {:indent_line, "Indent line", true},
    {:dedent_line, "Dedent line", true},
    {:comment_line, "Toggle comment on line", true},
    {:comment_visual_selection, "Toggle comment on selection", true},
    {:indent_visual_selection, "Indent visual selection", true},
    {:dedent_visual_selection, "Dedent visual selection", true},
    {:reindent_visual_selection, "Re-indent visual selection", true},
    {:cmd_copy, "Copy to system clipboard (Cmd+C)", true},
    {:cmd_cut, "Cut to system clipboard (Cmd+X)", true}
  ]

  @line_object_operations %{
    indent_text_object: :indent_motion,
    dedent_text_object: :dedent_motion,
    comment_text_object: :comment_motion,
    reindent_text_object: :reindent_motion
  }

  @spec execute(state(), Mode.command()) :: state()

  def execute(state, :act_menu), do: ActMenuWorkflow.open(state)
  def execute(state, :result_list_visit), do: ResultListWorkflow.visit_cursor(state)
  def execute(state, :result_list_close), do: ResultListWorkflow.close(state)

  # ── Deletion ──────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :delete_before) do
    if Buffer.get_option(buf, :autopair) do
      execute_autopair_delete(state, buf)
    else
      Buffer.delete_before(buf)
      state
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :delete_at) do
    Buffer.delete_at(buf)
    state
  end

  # Normal x/X (and the deletion in s) registers only bytes the buffer committed.
  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {name, count} = command)
      when name in [:delete_chars_at, :delete_chars_before] and is_integer(count) and count > 0 do
    case apply_character_delete(state, buf, command, :coalesce, :block) do
      {:ok, state} -> state
      {:error, state} -> ChangeTracking.reject_character_delete(state)
    end
  end

  # ── Insertion ─────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_newline),
    do: open_indented_line(state, buf, :split)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:insert_char, char})
      when is_binary(char) do
    if Buffer.get_option(buf, :autopair) do
      execute_autopair_insert(state, buf, char)
    else
      Buffer.insert_char(buf, char)
    end

    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_tab) do
    Buffer.insert_text(buf, tab_text_at_cursor(buf))
    state
  end

  # ── Open lines ────────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_line_below),
    do: open_indented_line(state, buf, :below)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :insert_line_above),
    do: open_indented_line(state, buf, :above)

  # ── Single-key editing ────────────────────────────────────────────────────

  def execute(state, :join_lines), do: execute(state, {:join_lines, 2})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:join_lines, count}) do
    context = Buffer.cursor_context(buf)
    snapshot = Minga.Buffer.CursorContext.identity(context)
    requested = max(count, 2)

    case join_next_rows(buf, snapshot, context.line, requested - 1) do
      :error ->
        state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

      {:ok, 1} when requested == 2 ->
        state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

      {:ok, remaining} ->
        ChangeTracking.record_join(state, requested - remaining)
    end
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:replace_char, char, count}) do
    state = MingaEditor.Editing.reset_active_register(state)

    case Buffer.replace_row_chars(buf, char, count) do
      :ok ->
        ChangeTracking.record_replace(state, char, count)

      {:error, :insufficient_chars} ->
        ChangeTracking.reject_replace(state, :insufficient_chars)

      {:error, :read_only} ->
        state
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("Buffer is read-only")
        |> ChangeTracking.reject_replace(:read_only)
    end
  end

  def execute(state, :toggle_case), do: execute(state, {:toggle_case, 1})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:toggle_case, count}) do
    case Buffer.toggle_row_case(buf, count) do
      :ok ->
        ChangeTracking.record_toggle_case(state, count)

      :empty ->
        state |> ChangeTracking.abort_replay() |> MacroReplay.abort()

      {:error, :read_only} ->
        state
        |> MingaEditor.Shell.Traditional.NoticeWorkflow.publish("Buffer is read-only")
        |> ChangeTracking.abort_replay()
        |> MacroReplay.abort()
    end
  end

  # ── Replace mode ──────────────────────────────────────────────────────────

  def execute(
        %{workspace: %{editing: %{mode_state: %ReplaceState{} = ms}, buffers: %{active: buf}}} =
          state,
        {:replace_overwrite, char}
      ) do
    new_ms =
      case Buffer.overwrite_at_cursor(buf, char) do
        {:ok, before, committed, receipt} ->
          receipts = ReplaceState.receipts_at(ms, {buf, before})
          ReplaceState.save_history(ms, {buf, committed}, [receipt | receipts])

        {:error, :read_only} ->
          ReplaceState.clear_history(ms)
      end

    MingaEditor.Editing.update_mode_state(state, fn _ -> new_ms end)
  end

  def execute(state, {:replace_overwrite, _char}), do: state

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode_state: %ReplaceState{history: {{buf, marker}, [receipt | rest]}} = ms}
          }
        } = state,
        :replace_restore
      ) do
    new_ms =
      case Buffer.restore_overwrite(buf, marker, receipt) do
        {:ok, committed} ->
          ReplaceState.save_history(ms, {buf, committed}, rest)

        {:error, _reason} ->
          ReplaceState.clear_history(ms)
      end

    MingaEditor.Editing.update_mode_state(state, fn _ -> new_ms end)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %ReplaceState{history: {_, _}}}}} = state,
        :replace_restore
      ),
      do: MingaEditor.Editing.update_mode_state(state, &ReplaceState.clear_history/1)

  def execute(state, :replace_restore), do: state

  # ── Undo / redo ───────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, operation)
      when operation in [:undo, :redo],
      do: BlockedReviewWorkflow.move_history(state, buf, operation)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :keep_blocking_change),
    do: BlockedReviewWorkflow.decide(state, buf, :keep)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :reject_blocking_change),
    do: BlockedReviewWorkflow.decide(state, buf, :reject)

  def execute(state, command) when command in [:keep_minga_change, :reject_minga_change],
    do: execute(state, {command, nil})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {command, count})
      when command in [:keep_minga_change, :reject_minga_change] do
    decision = if command == :keep_minga_change, do: :keep, else: :reject

    cond do
      count == nil and BlockedReviewWorkflow.offered_for?(state, buf) ->
        BlockedReviewWorkflow.decide(state, buf, decision)

      count == nil and
          match?(%{mode: :visual, mode_state: %VisualState{}}, state.workspace.editing) ->
        execute(state, {:review_visual, buf, Buffer.sync_revision(buf), command})

      decision == :reject ->
        RejectWorkflow.reject_change(state, buf, {{:cursor, count || 1}, {:normal, count}})

      true ->
        InFileReview.decide(state, buf, {:cursor, count || 1}, decision, {:normal, count})
    end
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buffer},
            editing: %{mode_state: %VisualState{} = visual}
          }
        } =
          state,
        {:review_visual, buffer, {_version, _sequence} = revision, command}
      ) do
    decision = if command == :keep_minga_change, do: :keep, else: :reject
    cursor = Buffer.cursor(buffer)
    selection = {:visual, visual.visual_type, visual.visual_anchor, cursor, revision}

    if decision == :reject,
      do: RejectWorkflow.reject_change(state, buffer, {selection, {:visual, visual, cursor}}),
      else: InFileReview.decide(state, buffer, selection, decision, {:visual, visual, cursor})
  end

  def execute(state, {:review_visual, _buffer, _version, _command}), do: state

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :undo_agent_session),
    do: RejectWorkflow.reject_task(state, buf)

  # ── Paste ─────────────────────────────────────────────────────────────────

  def execute(state, :paste_before), do: execute(state, {:paste_before, 1})

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:paste_before, count}
      )
      when is_integer(count) and count > 0 do
    paste_from_register(state, buf, :before, count)
  end

  def execute(state, :paste_after), do: execute(state, {:paste_after, 1})

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:paste_after, count}
      )
      when is_integer(count) and count > 0 do
    paste_from_register(state, buf, :after, count)
  end

  # ── Indent / dedent (single line) ────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :indent_line) do
    {indent, indent_bytes} = indent_string(buf)
    {line, col} = Buffer.cursor(buf)
    Buffer.move_to(buf, {line, 0})
    Buffer.insert_text(buf, indent)
    Buffer.move_to(buf, {line, col + indent_bytes})
    state
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :dedent_line) do
    {line, col} = Buffer.cursor(buf)

    case Buffer.lines(buf, line, 1) do
      [text] -> dedent_single_line(buf, line, col, text)
      _ -> :ok
    end

    state
  end

  # ── Indent / dedent (multiple lines via count or motion) ─────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:indent_lines, n}) do
    state |> counted_line_target(buf, n) |> indent_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:dedent_lines, n}) do
    state |> counted_line_target(buf, n) |> dedent_range()
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {name, {:char_search, _, _, _, _} = search}
      )
      when name in [:indent_motion, :dedent_motion, :comment_motion] do
    case apply_char_line_operator(buf, state, search, name) do
      {:ok, state} -> state
      {:error, state} -> state
    end
  end

  def execute(state, {name, :match_bracket})
      when name in [:indent_motion, :dedent_motion, :reindent_motion, :comment_motion],
      do: execute(state, {name, {:match_bracket, 1}})

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {name, {:match_bracket, count}})
      when name in [:indent_motion, :dedent_motion, :reindent_motion, :comment_motion] do
    origin = ParserQuery.origin(state, buf)

    Helpers.query_match_range(state, origin, fn state, {first, last} ->
      apply_parser_line_operator(state, origin, ordered_line_range(first, last), name, count)
    end)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:indent_motion, motion}) do
    state |> motion_line_target(buf, motion) |> indent_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:dedent_motion, motion}) do
    state |> motion_line_target(buf, motion) |> dedent_range()
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}}} = state,
        command
      )
      when command in [:indent_visual_selection, :dedent_visual_selection] do
    execute(state, command, ms)
  end

  # ── Reindent (= operator) ──────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:reindent_lines, n}) do
    origin = ParserQuery.origin(state, buf)
    Indent.reindent(state, origin, Buffer.counted_line_range(buf, n))
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:reindent_motion, {:char_search, _, _, _, _} = search}
      ),
      do: reindent_character_target(state, buf, search)

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {:reindent_motion, {:counted_motion, motion, count}}
      ) do
    %{marker: {_, _, cursor}} = origin = ParserQuery.origin(state, buf)
    doc = Buffer.snapshot(buf)

    target =
      Enum.reduce_while(1..count, cursor, fn _, point ->
        case Helpers.resolve_motion(doc, point, motion) do
          ^point -> {:halt, point}
          next -> {:cont, next}
        end
      end)

    Indent.reindent(state, origin, ordered_line_range(cursor, target))
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:reindent_motion, motion}) do
    origin = ParserQuery.origin(state, buf)
    {_, _, range} = motion_line_target(state, buf, motion)
    Indent.reindent(state, origin, range)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}}} = state,
        :reindent_visual_selection
      ) do
    execute(state, :reindent_visual_selection, ms)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {name, modifier, {:structural, type}}
      )
      when is_pid(buf) and is_map_key(@line_object_operations, name) do
    origin = ParserQuery.origin(state, buf)
    operation = Map.fetch!(@line_object_operations, name)

    Helpers.query_text_object(state, origin, modifier, type, fn
      state, {{first, _} = start, {last, _} = stop} when start <= stop ->
        apply_parser_line_operator(state, origin, {first, last}, operation)

      state, _miss ->
        {:abort, state}
    end)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        {name, modifier, spec}
      )
      when is_pid(buf) and is_map_key(@line_object_operations, name) do
    %{marker: {_, _, cursor}} = origin = ParserQuery.origin(state, buf)
    doc = Buffer.snapshot(buf)

    case Helpers.compute_text_object_range(doc, cursor, modifier, spec, buf) do
      {{first, _} = start, {last, _} = stop} when start <= stop ->
        {_, state} =
          apply_parser_line_operator(
            state,
            origin,
            {first, last},
            Map.fetch!(@line_object_operations, name)
          )

        state

      _miss ->
        state
    end
  end

  # ── Comment toggling ────────────────────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :comment_line) when is_pid(buf) do
    execute(state, {:comment_line, 1})
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:comment_line, count})
      when is_pid(buf) do
    state |> counted_line_target(buf, count) |> toggle_comment_range()
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, {:comment_motion, motion})
      when is_pid(buf) do
    state |> motion_line_target(buf, motion) |> toggle_comment_range()
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %VisualState{} = ms}}} = state,
        :comment_visual_selection
      ) do
    execute(state, :comment_visual_selection, ms)
  end

  # ── Menu bar copy/cut (Cmd+C / Cmd+X) ─────────────────────────────────────

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode: :visual, mode_state: %VisualState{} = ms}
          }
        } = state,
        :cmd_copy
      ) do
    cursor = Buffer.cursor(buf)
    {yanked, reg_type} = cmd_visual_yank_text(state, buf, ms, cursor)
    state = Helpers.put_register_and_sync(state, yanked, :yank, reg_type)
    %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cmd_copy) when is_pid(buf) do
    {line, _col} = Buffer.cursor(buf)
    yanked = Buffer.linewise_register_text(buf, line, line)
    Helpers.put_register_and_sync(state, yanked, :yank, :linewise)
  end

  def execute(
        %{workspace: %{editing: %{mode: :visual, mode_state: %VisualState{}}}} = state,
        :cmd_cut
      ) do
    MingaEditor.Commands.Visual.execute(state, :cmd_cut)
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :cmd_cut) when is_pid(buf) do
    case Buffer.cut_selection(buf, :linewise, :cursor, :delete) do
      {:ok, text} ->
        Helpers.put_register_and_sync(state, text, :delete, :linewise)

      {:error, :read_only} ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")
    end
  end

  def execute(state, :cmd_copy), do: state
  def execute(state, :cmd_cut), do: state

  @doc "Executes a visual line editing command using an explicit leaving `VisualState`."
  @spec execute(state(), Mode.command(), VisualState.t()) :: state()
  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :indent_visual_selection, ms)
      when is_pid(buf),
      do: state |> visual_line_target(buf, ms) |> indent_range(:visual)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :dedent_visual_selection, ms)
      when is_pid(buf),
      do: state |> visual_line_target(buf, ms) |> dedent_range(:visual)

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :reindent_visual_selection, ms)
      when is_pid(buf) do
    %{marker: {_, _, cursor}} = origin = ParserQuery.origin(state, buf)
    Indent.reindent(state, origin, ordered_line_range(ms.visual_anchor, cursor))
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :comment_visual_selection, ms)
      when is_pid(buf),
      do: state |> visual_line_target(buf, ms) |> toggle_comment_range()

  # ── Private comment helpers ──────────────────────────────────────────────

  @spec toggle_comment_range(line_target()) :: state()
  defp toggle_comment_range({state, buf, {start_line, end_line}}) do
    prefix = comment_prefix_for_line(buf, start_line)

    case Buffer.toggle_comment_lines(buf, start_line, end_line, prefix) do
      :ok -> state
      {:error, reason} -> edit_failed_notice(state, "Comment toggle", reason)
    end
  end

  @spec comment_prefix_for_line(pid(), non_neg_integer()) :: String.t()
  defp comment_prefix_for_line(buf, line) do
    # The buffer answers from its injected regions, carried through edits since its last parse.
    Minga.Editing.Comment.comment_prefix_in(
      language_comment_token(Buffer.filetype(buf)),
      Buffer.language_at_line(buf, line),
      &language_comment_token/1
    )
  end

  @spec edit_failed_notice(state(), String.t(), term()) :: state()
  defp edit_failed_notice(state, action, reason) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
      state,
      "#{action} failed: #{inspect(reason)}"
    )
  end

  @spec language_comment_token(atom()) :: String.t() | nil
  defp language_comment_token(filetype) do
    case Minga.Language.get(filetype) do
      %{comment_token: token} when is_binary(token) -> token
      _ -> nil
    end
  end

  # ── Private block-pair helpers ────────────────────────────────────────────

  @typep block_closing :: {indent :: String.t(), closing :: String.t()}

  @spec block_closing_for_enter(state(), pid(), non_neg_integer(), non_neg_integer()) ::
          block_closing() | nil
  defp block_closing_for_enter(state, buf, line, col) do
    if Buffer.get_option(buf, :autopair_block) == true do
      with [line_text] <- Buffer.lines(buf, line, 1),
           closing when is_binary(closing) <- block_closing_keyword(buf, line_text, col),
           :code <- scope_at_position(state, buf, {line, block_scope_col(col)}) do
        {Indent.extract_leading_ws(line_text), closing}
      else
        _ -> nil
      end
    end
  end

  @spec block_scope_col(non_neg_integer()) :: non_neg_integer()
  defp block_scope_col(0), do: 0
  defp block_scope_col(col), do: col - 1

  @spec line_prefix(String.t(), non_neg_integer()) :: String.t()
  defp line_prefix(line_text, col) do
    binary_part(line_text, 0, min(col, byte_size(line_text)))
  end

  @spec block_suffix_allowed?(String.t(), non_neg_integer()) :: boolean()
  defp block_suffix_allowed?(line_text, col) do
    suffix_start = min(col, byte_size(line_text))
    suffix = binary_part(line_text, suffix_start, byte_size(line_text) - suffix_start)
    String.trim(suffix) == ""
  end

  @spec block_closing_keyword(pid(), String.t(), non_neg_integer()) :: String.t() | nil
  defp block_closing_keyword(buf, line_text, col) do
    if block_suffix_allowed?(line_text, col) do
      buf
      |> Buffer.filetype()
      |> Language.block_pairs()
      |> Minga.Editing.block_closing_for(line_prefix(line_text, col))
    end
  end

  @spec block_inner_indent(pid(), String.t(), block_closing()) :: String.t()

  defp block_inner_indent(buf, indent, {closing_indent, _closing}) do
    if byte_size(indent) > byte_size(closing_indent) do
      indent
    else
      closing_indent <> indent_unit(buf)
    end
  end

  @spec indent_unit(pid()) :: String.t()
  defp indent_unit(buf) do
    {unit, _width} = indent_string(buf)
    unit
  end

  @spec open_indented_line(state(), pid(), :split | :above | :below) :: state()
  defp open_indented_line(state, buf, placement) do
    %{marker: {_, _, {row, col}}} = origin = ParserQuery.origin(state, buf)
    separator = Buffer.line_separator_for_insert(buf, row)
    closing = if placement == :split, do: block_closing_for_enter(state, buf, row, col)
    above = if placement == :above, do: Indent.line_indent(buf, max(row - 1, 0))

    case Buffer.open_line_at_marker(buf, origin.marker, placement, separator) do
      {:ok, {_, _, {row, _}} = marker} ->
        origin = %{origin | marker: marker}
        fallback = above || Indent.copy_previous(buf, row)

        Indent.request_line(state, origin, row, fallback, fn state, indent ->
          finish_open_line(state, origin, indent, closing, separator)
        end)

      {:error, _reason} ->
        state
    end
  end

  @spec finish_open_line(
          state(),
          ParserQuery.origin(),
          String.t(),
          block_closing() | nil,
          String.t()
        ) ::
          {Ordered.outcome(), state()}
  defp finish_open_line(state, %{buffer: buf, marker: marker}, "", nil, _separator) do
    if Buffer.edit_marker(buf) == marker, do: {:resume, state}, else: {:abort, state}
  end

  defp finish_open_line(state, %{buffer: buf, marker: marker}, indent, nil, _separator) do
    line_edit_outcome(state, Buffer.insert_text_at_marker(buf, marker, indent, nil), "Indent")
  end

  defp finish_open_line(
         state,
         %{buffer: buf, marker: {_, _, {row, _}} = marker},
         indent,
         {closing_indent, closer} = closing,
         separator
       ) do
    inner = block_inner_indent(buf, indent, closing)
    text = inner <> separator <> closing_indent <> closer
    result = Buffer.insert_text_at_marker(buf, marker, text, {row, byte_size(inner)})
    line_edit_outcome(state, result, "Indent")
  end

  @spec scope_at_position(state(), pid(), Document.position()) :: Highlight.scope()
  defp scope_at_position(state, buf, position) do
    case highlight_for_buffer(state, buf) do
      %Highlight{} = highlight -> scope_at_highlight(highlight, buf, position)
      nil -> :code
    end
  end

  # A comment capture reads the lines its span covers, from one snapshot of the buffer.
  @spec scope_at_highlight(Highlight.t(), pid(), Document.position()) :: Highlight.scope()
  defp scope_at_highlight(highlight, buf, {line, col} = position) do
    snapshot = Buffer.snapshot(buf)
    line_text = &Minga.Buffer.Lines.fetch(snapshot, &1)
    scope = Highlight.scope_at(highlight, position, line_text)
    scope_at_highlight(scope, highlight, buf, line_text, line, col)
  end

  @spec scope_at_highlight(
          Highlight.scope(),
          Highlight.t(),
          pid(),
          Highlight.line_text(),
          non_neg_integer(),
          non_neg_integer()
        ) :: Highlight.scope()
  defp scope_at_highlight(:code, highlight, buf, line_text, line, col) do
    if line_comment_scope_at_eol?(highlight, buf, line_text, line, col),
      do: :comment,
      else: :code
  end

  defp scope_at_highlight(scope, _highlight, _buf, _line_text, _line, _col), do: scope

  @line_comment_block_prefixes ["/*", "<!--", "<%!--", "{-", "(*"]

  @spec line_comment_scope_at_eol?(
          Highlight.t(),
          pid(),
          Highlight.line_text(),
          non_neg_integer(),
          non_neg_integer()
        ) :: boolean()
  defp line_comment_scope_at_eol?(highlight, buf, line_text, line, col) do
    with text when is_binary(text) and col == byte_size(text) <- line_text.(line),
         token when is_binary(token) <- language_comment_token(Buffer.filetype(buf)) do
      line_comment_token?(token) and
        line_comment_scope_before_cursor?(highlight, line_text, line, text)
    else
      _ -> false
    end
  end

  @spec line_comment_token?(String.t()) :: boolean()
  defp line_comment_token?(token) do
    not Enum.any?(@line_comment_block_prefixes, &String.starts_with?(token, &1))
  end

  @spec line_comment_scope_before_cursor?(
          Highlight.t(),
          Highlight.line_text(),
          non_neg_integer(),
          String.t()
        ) :: boolean()
  defp line_comment_scope_before_cursor?(_highlight, _line_text, _line, ""), do: false

  defp line_comment_scope_before_cursor?(highlight, line_text, line, text) do
    trimmed_col = text |> String.trim_trailing() |> byte_size()

    if trimmed_col == 0 do
      false
    else
      Highlight.scope_at(highlight, {line, trimmed_col - 1}, line_text) == :comment
    end
  end

  @spec highlight_for_buffer(state(), pid()) :: Highlight.t() | nil
  defp highlight_for_buffer(%{parser: %{highlighting: %{highlights: highlights}}}, buf)
       when is_map(highlights) do
    Map.get(highlights, buf)
  end

  defp highlight_for_buffer(_state, _buf), do: nil

  # ── Private autopair helpers ──────────────────────────────────────────────

  @spec execute_autopair_delete(state(), pid()) :: state()
  defp execute_autopair_delete(state, buf) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    case Minga.Editing.backspace_with_pairs(gb, cursor) do
      :delete_pair ->
        Buffer.delete_before(buf)
        Buffer.delete_at(buf)

      :passthrough ->
        Buffer.delete_before(buf)
    end

    state
  end

  @spec execute_autopair_insert(state(), pid(), String.t()) :: :ok
  defp execute_autopair_insert(state, buf, char) do
    doc = Buffer.snapshot(buf)
    cursor = Document.cursor(doc)

    case Minga.Editing.insert_with_pairs(doc, cursor, char) do
      {:pair, open, close} ->
        if scope_at_position(state, buf, cursor) == :code do
          Buffer.insert_char(buf, open)
          Buffer.insert_char(buf, close)
          Buffer.move(buf, :left)
        else
          Buffer.insert_char(buf, char)
        end

      {:skip, _char} ->
        Buffer.move(buf, :right)

      {:passthrough, char} ->
        Buffer.insert_char(buf, char)
    end

    :ok
  end

  # ── Private line target helpers ──────────────────────────────────────────

  @spec counted_line_target(state(), pid(), pos_integer()) :: line_target()
  defp counted_line_target(state, buf, count) do
    {state, buf, Buffer.counted_line_range(buf, count)}
  end

  @spec motion_line_target(state(), pid(), atom()) :: line_target()

  defp motion_line_target(state, buf, motion) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    {state, buf, ordered_line_range(cursor, Helpers.resolve_motion(gb, cursor, motion))}
  end

  @spec visual_line_target(state(), pid(), VisualState.t()) :: line_target()
  defp visual_line_target(state, buf, %VisualState{visual_anchor: anchor}) do
    {state, buf, ordered_line_range(anchor, Buffer.cursor(buf))}
  end

  @spec ordered_line_range(Document.position(), Document.position()) :: line_range()
  defp ordered_line_range({line_a, _}, {line_b, _}) do
    {min(line_a, line_b), max(line_a, line_b)}
  end

  @doc "Captures a character-search line after advice and commits one checked edit."
  @spec apply_char_line_operator(pid(), state(), char_search(), char_line_action()) ::
          {:ok, state()} | {:error, state()}
  def apply_char_line_operator(buf, state, {:char_search, dir, char, count, kind}, action) do
    with {:ok, target, cursor, text} <-
           Buffer.capture_char_line_target(buf, dir, char, count, kind),
         :ok <-
           Buffer.commit_char_line_edit(
             buf,
             target,
             char_line_edit(buf, state, cursor, text, action)
           ) do
      {:ok, state}
    else
      :no_motion -> {:error, state}
      {:error, reason} -> {:error, edit_failed_notice(state, "Character line operator", reason)}
    end
  end

  @spec char_line_edit(pid(), state(), Buffer.position(), String.t(), char_line_action()) ::
          Minga.Buffer.Process.char_line_edit()
  defp char_line_edit(buf, _state, {_line, col}, _text, :indent_motion) do
    {indent, bytes} = indent_string(buf)
    encode_line_edit(0, 0, indent, 0, col + bytes)
  end

  defp char_line_edit(buf, _state, {_line, col}, text, :dedent_motion) do
    removed = dedent_amount(buf, text)
    encode_line_edit(0, removed, "", 0, max(0, col - removed))
  end

  defp char_line_edit(buf, _state, {line, col}, text, :comment_motion) do
    prefix = comment_prefix_for_line(buf, line)

    case Minga.Editing.Comment.compute_toggle_edits([text], prefix, line) do
      [] ->
        encode_line_edit(0, 0, "", col, col)

      [{:insert, ^line, start, text}] ->
        encode_line_edit(start, 0, text, start, start + byte_size(text))

      [{:delete, ^line, start, length}] ->
        encode_line_edit(start, length, "", col, start)
    end
  end

  @spec reindent_character_target(state(), pid(), char_search()) :: state()
  defp reindent_character_target(state, buf, {:char_search, dir, char, count, kind}) do
    origin = ParserQuery.origin(state, buf)

    case Buffer.capture_char_line_target(buf, dir, char, count, kind) do
      {:ok, {^buf, _, marker} = target, {line, col}, text} when marker == origin.marker ->
        current = Indent.extract_leading_ws(text)
        fallback = Indent.copy_previous(buf, line)

        Indent.request_line(state, origin, line, fallback, fn state, desired ->
          edit = reindent_char_line_edit(current, desired, col)

          line_edit_outcome(
            state,
            Buffer.commit_char_line_edit(buf, target, edit),
            "Character line operator"
          )
        end)

      _miss ->
        state
    end
  end

  @spec reindent_char_line_edit(String.t(), String.t(), non_neg_integer()) ::
          Buffer.Process.char_line_edit()
  defp reindent_char_line_edit(indent, indent, col),
    do: encode_line_edit(0, 0, "", col, byte_size(indent))

  defp reindent_char_line_edit(current, desired, col) do
    undo_col = if current == "", do: 0, else: col
    encode_line_edit(0, byte_size(current), desired, undo_col, byte_size(desired))
  end

  @spec encode_line_edit(
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          Minga.Buffer.Process.char_line_edit()
  defp encode_line_edit(start_col, remove_bytes, replacement, undo_col, cursor_col) do
    %{
      start_col: start_col,
      remove_bytes: remove_bytes,
      replacement: replacement,
      undo_col: undo_col,
      cursor_col: cursor_col
    }
  end

  # ── Private reindent helpers ──────────────────────────────────────────────

  @spec apply_parser_line_operator(
          state(),
          ParserQuery.origin(),
          line_range(),
          line_operation(),
          pos_integer()
        ) :: {Ordered.outcome(), state()}
  defp apply_parser_line_operator(state, origin, range, operation, count \\ 1)

  defp apply_parser_line_operator(state, origin, range, :reindent_motion, _count),
    do: Indent.reindent_plan(state, origin, range)

  defp apply_parser_line_operator(
         state,
         %{buffer: buf, marker: marker},
         {first, _last} = range,
         :comment_motion,
         _count
       ) do
    prefix = comment_prefix_for_line(buf, first)

    line_edit_outcome(
      state,
      Buffer.toggle_comment_lines_at_marker(buf, marker, range, prefix),
      "Comment toggle"
    )
  end

  defp apply_parser_line_operator(
         state,
         %{buffer: buf, marker: {_, _, {row, col}} = marker},
         {first, last} = range,
         :indent_motion,
         count
       ) do
    {unit, width} = indent_string(buf)
    indent = if count == 1, do: unit, else: String.duplicate(unit, count)
    col = if row in first..last, do: col + width * count, else: col

    line_edit_outcome(
      state,
      Buffer.shift_lines_at_marker(buf, marker, range, {:indent, indent}, {row, col}),
      "Indent"
    )
  end

  defp apply_parser_line_operator(
         state,
         %{buffer: buf, marker: {_, _, {row, col}} = marker},
         {first, last} = range,
         :dedent_motion,
         count
       ) do
    removed = cursor_line_chars_to_remove(buf, row, first, last, count)

    line_edit_outcome(
      state,
      Buffer.shift_lines_at_marker(
        buf,
        marker,
        range,
        {:dedent, tab_width(buf), count},
        {row, max(0, col - removed)}
      ),
      "Dedent"
    )
  end

  @spec line_edit_outcome(state(), :ok | {:error, term()}, String.t()) ::
          {Ordered.outcome(), state()}
  defp line_edit_outcome(state, :ok, _action), do: {:resume, state}
  defp line_edit_outcome(state, {:error, :stale}, _action), do: {:abort, state}

  defp line_edit_outcome(state, {:error, reason}, action),
    do: {:abort, edit_failed_notice(state, action, reason)}

  # ── Private indent helpers ────────────────────────────────────────────────

  # The cursor moves to the first shifted line before the edit so that undo
  # restores it there, as it does for every line-shift.
  @spec indent_range(line_target(), :normal | :visual) :: state()
  defp indent_range({state, buf, {start_line, end_line}}, repeat \\ :normal) do
    {indent, indent_bytes} = indent_string(buf)
    {cursor_line, cursor_col} = Buffer.cursor(buf)

    Buffer.move_to(buf, {start_line, 0})
    result = Buffer.shift_lines(buf, start_line, end_line, {:indent, indent})

    new_col =
      if cursor_line >= start_line and cursor_line <= end_line,
        do: cursor_col + indent_bytes,
        else: cursor_col

    Buffer.move_to(buf, {cursor_line, new_col})
    record_shift_repeat(state, result, repeat, :indent, end_line - start_line + 1)
  end

  @spec dedent_range(line_target(), :normal | :visual) :: state()
  defp dedent_range({state, buf, {start_line, end_line}}, repeat \\ :normal) do
    {cursor_line, cursor_col} = Buffer.cursor(buf)
    cursor_removed = cursor_line_chars_to_remove(buf, cursor_line, start_line, end_line)

    Buffer.move_to(buf, {start_line, 0})
    result = Buffer.shift_lines(buf, start_line, end_line, {:dedent, tab_width(buf), 1})

    new_col = max(0, cursor_col - cursor_removed)
    Buffer.move_to(buf, {cursor_line, new_col})
    record_shift_repeat(state, result, repeat, :dedent, end_line - start_line + 1)
  end

  @spec record_shift_repeat(
          state(),
          :ok | {:error, :read_only},
          :normal | :visual,
          :indent | :dedent,
          pos_integer()
        ) :: state()
  defp record_shift_repeat(state, :ok, :visual, direction, line_count),
    do: ChangeTracking.record_visual_shift(state, direction, line_count)

  defp record_shift_repeat(state, _result, _repeat, _direction, _line_count), do: state

  @spec cursor_line_chars_to_remove(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          pos_integer()
        ) :: non_neg_integer()
  defp cursor_line_chars_to_remove(buf, cursor_line, start_line, end_line, count \\ 1) do
    if cursor_line >= start_line and cursor_line <= end_line do
      case Buffer.lines(buf, cursor_line, 1) do
        [text] -> Operation.dedent_bytes(text, tab_width(buf), count)
        _ -> 0
      end
    else
      0
    end
  end

  @spec dedent_single_line(pid(), non_neg_integer(), non_neg_integer(), String.t()) :: :ok
  defp dedent_single_line(buf, line, col, text) do
    to_remove = dedent_amount(buf, text)
    remove_leading_indent(buf, line, to_remove)
    if to_remove > 0, do: Buffer.move_to(buf, {line, max(0, col - to_remove)})
    :ok
  end

  # Leading indentation is ASCII, so the bytes one dedent level removes are
  # also the columns it removes.
  @spec dedent_amount(pid(), String.t()) :: non_neg_integer()
  defp dedent_amount(buf, text), do: Operation.dedent_bytes(text, tab_width(buf))

  @spec remove_leading_indent(pid(), non_neg_integer(), non_neg_integer()) :: :ok
  defp remove_leading_indent(_buf, _line, 0), do: :ok

  defp remove_leading_indent(buf, line, n) when n > 0 do
    Buffer.move_to(buf, {line, 0})
    for _ <- 1..n, do: Buffer.delete_at(buf)
    :ok
  end

  @spec tab_text_at_cursor(pid()) :: String.t()
  defp tab_text_at_cursor(buf) do
    if uses_tabs?(buf) do
      "\t"
    else
      {_line, col} = Buffer.cursor(buf)
      width = tab_width(buf)
      spaces = width - rem(col, width)
      String.duplicate(" ", spaces)
    end
  end

  # Returns {indent_string, byte_size} for one indent level.
  @spec indent_string(pid()) :: {String.t(), pos_integer()}
  defp indent_string(buf) do
    if uses_tabs?(buf) do
      {"\t", 1}
    else
      tw = tab_width(buf)
      {String.duplicate(" ", tw), tw}
    end
  end

  @spec uses_tabs?(pid()) :: boolean()
  defp uses_tabs?(buf) do
    Buffer.get_option(buf, :indent_with) == :tabs
  catch
    :exit, _ -> false
  end

  @spec tab_width(pid()) :: pos_integer()
  defp tab_width(buf) when is_pid(buf) do
    Buffer.get_option(buf, :tab_width)
  catch
    :exit, _ -> 2
  end

  @spec paste_from_register(state(), pid(), :before | :after, pos_integer()) :: state()
  defp paste_from_register(state, buf, direction, count) do
    {text, reg_type, state} = Helpers.get_register(state)
    {text, count, state} = MingaEditor.Agent.ImageAttach.composer_put(state, buf, text, count)

    case text do
      nil ->
        state

      text when reg_type == :linewise ->
        paste_linewise(buf, text, direction, count)
        state

      "" ->
        state

      text ->
        repeated_text = if count == 1, do: text, else: String.duplicate(text, count)
        paste_charwise(buf, repeated_text, direction, Minga.Editing.binding_state(state))
        state
    end
  end

  @spec join_next_rows(
          pid(),
          Minga.Buffer.TextSnapshot.identity(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {:ok, non_neg_integer()} | :error
  defp join_next_rows(_buf, _snapshot, _line, 0), do: {:ok, 0}

  defp join_next_rows(buf, snapshot, line, remaining) do
    next_terminated? = line + 2 < Buffer.line_count(buf)

    case Buffer.lines(buf, line, 2) do
      # A trailing terminator creates an empty cursor row, not another file line.
      [first, second] when second != "" or next_terminated? ->
        left = String.replace_suffix(first, "\r", "")
        right = if next_terminated?, do: String.replace_suffix(second, "\r", ""), else: second

        case join_rows(buf, snapshot, line, left, byte_size(first) - byte_size(left) + 1, right) do
          {:ok, joined_snapshot} -> join_next_rows(buf, joined_snapshot, line, remaining - 1)
          {:error, _reason} -> :error
        end

      _no_next_line ->
        # Vim rejects a two-line join without a neighbor, but clamps a larger count.
        {:ok, remaining}
    end
  end

  @spec join_rows(
          pid(),
          Minga.Buffer.TextSnapshot.identity(),
          non_neg_integer(),
          binary(),
          1 | 2,
          binary()
        ) :: {:ok, Minga.Buffer.TextSnapshot.identity()} | {:error, term()}
  defp join_rows(buf, snapshot, line, left, terminator_size, right) do
    remainder = trim_join_indent(right)
    col = byte_size(left)
    removed = terminator_size + byte_size(right) - byte_size(remainder)
    separator = join_separator(left, remainder)

    with {:ok, joined_snapshot} <-
           Buffer.replace_byte_range_if_snapshot(buf, snapshot, {line, col}, removed, separator),
         cursor_col = if(remainder == "", do: Document.last_grapheme_byte_offset(left), else: col),
         {:ok, _position} <-
           move_to_join_if_snapshot(
             buf,
             joined_snapshot,
             {line, cursor_col},
             left,
             separator,
             remainder
           ) do
      {:ok, joined_snapshot}
    end
  end

  @spec move_to_join_if_snapshot(
          pid(),
          Minga.Buffer.TextSnapshot.identity(),
          Document.position(),
          binary(),
          binary(),
          binary()
        ) :: {:ok, Document.position()} | {:error, :stale | :position_out_of_range}
  defp move_to_join_if_snapshot(buf, snapshot, {line, col} = position, left, separator, remainder) do
    case Buffer.move_to_if_snapshot(buf, snapshot, position) do
      {:error, :position_out_of_range} ->
        # Joining can merge graphemes across the former newline. Normalize the seam against
        # the committed text only then, and retain the same snapshot guard for the placement.
        column = Cursor.caret_column(left <> separator <> remainder, col)
        Buffer.move_to_if_snapshot(buf, snapshot, {line, column})

      result ->
        result
    end
  end

  @spec trim_join_indent(binary()) :: binary()
  defp trim_join_indent(<<char, rest::binary>>) when char in [?\s, ?\t],
    do: trim_join_indent(rest)

  defp trim_join_indent(text), do: text

  @spec join_separator(binary(), binary()) :: binary()
  defp join_separator("", _), do: ""
  defp join_separator(_, ""), do: ""
  defp join_separator(_, <<?), _::binary>>), do: ""
  defp join_separator(left, _right), do: if(:binary.last(left) in [?\s, ?\t], do: "", else: " ")

  # ── Paste helpers ──────────────────────────────────────────────────────────

  @spec paste_charwise(pid(), String.t(), :before | :after, atom()) :: :ok
  defp paste_charwise(_buf, "", _direction, :normal), do: :ok

  defp paste_charwise(buf, text, direction, :normal) do
    if direction == :after do
      {line, col} = Buffer.cursor(buf)
      [line_text] = Buffer.lines(buf, line, 1)

      # Place on the same line even when its raw text includes a CRLF terminator.
      Buffer.move_to(buf, {line, Position.after_character_at(line_text, col)})
    end

    put_charwise(buf, text)
  end

  defp paste_charwise(buf, text, direction, _mode) do
    if direction == :after, do: Buffer.move(buf, :right)
    Buffer.insert_text(buf, text)

    :ok
  end

  # Normal-mode puts select the final character of a single-line insertion,
  # but the first inserted character of a multiline insertion.
  @spec put_charwise(pid(), String.t()) :: :ok
  defp put_charwise(buf, text) do
    case :binary.match(text, ["\r\n", "\n"]) do
      :nomatch ->
        if Buffer.insert_text(buf, text) == :ok, do: Buffer.move(buf, :left)

      {newline, _length} ->
        {line, col} = Buffer.cursor(buf)

        # A leading newline leaves no inserted character on this line.
        # Moving to the preceding byte resolves to its last grapheme.
        column = if newline == 0, do: max(col - 1, 0), else: col

        if Buffer.insert_text(buf, text) == :ok, do: Buffer.move_to(buf, {line, column})
    end

    :ok
  end

  @spec paste_linewise(pid(), String.t(), :before | :after, pos_integer()) :: :ok
  defp paste_linewise(buf, text, direction, count) do
    # Remove only the separator added after the final yanked line. Additional
    # trailing newlines represent meaningful empty rows in the register.
    content =
      if String.ends_with?(text, "\n") do
        binary_part(text, 0, byte_size(text) - 1)
      else
        text
      end

    {line, _col} = Buffer.cursor(buf)
    separator = Buffer.line_separator_for_insert(buf, line)

    content =
      if separator == "\n",
        do: content,
        else: :binary.replace(content, "\n", separator, [:global])

    case direction do
      :after ->
        Buffer.insert_lines_below(buf, String.duplicate(separator <> content, count))
        move_to_first_nonblank(buf)

      :before ->
        Buffer.insert_lines_above(buf, String.duplicate(content <> separator, count))
        move_to_first_nonblank(buf)
    end

    :ok
  end

  # Moves cursor to the first non-whitespace character on the current line.
  @spec move_to_first_nonblank(pid()) :: :ok
  defp move_to_first_nonblank(buf) do
    {line, _col} = Buffer.cursor(buf)
    line_text = Buffer.lines(buf, line, 1) |> List.first() |> then(&(&1 || ""))
    indent = byte_size(line_text) - byte_size(String.trim_leading(line_text))
    Buffer.move_to(buf, {line, indent})
    :ok
  end

  @doc "Commits a same-row character deletion and registers exactly the deleted bytes."
  @spec apply_character_delete(
          state(),
          pid(),
          {:delete_chars_at | :delete_chars_before, pos_integer()},
          :coalesce | :separate,
          Minga.Buffer.Cursor.caret_style()
        ) :: {:ok, state()} | {:error, state()}
  def apply_character_delete(state, buf, {command, count}, undo, caret)
      when command in [:delete_chars_at, :delete_chars_before] do
    direction = if command == :delete_chars_at, do: :at, else: :before

    case Buffer.delete_row_chars(buf, direction, count, undo, caret) do
      {:ok, ""} ->
        {:ok, MingaEditor.Editing.reset_active_register(state)}

      {:ok, deleted} ->
        {:ok, Helpers.put_register(state, deleted, :delete)}

      {:error, :read_only} ->
        {:error,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")}
    end
  end

  # ── Private cmd_copy helper ───────────────────────────────────────────────

  @spec cmd_visual_yank_text(
          state(),
          pid(),
          VisualState.t(),
          {non_neg_integer(), non_neg_integer()}
        ) ::
          {String.t(), Registers.reg_type()}
  defp cmd_visual_yank_text(state, buf, ms, cursor) do
    case ms.visual_type do
      :char ->
        {from, to} =
          MingaEditor.Commands.Visual.resolve_charwise_selection(
            state,
            buf,
            ms.visual_anchor,
            cursor
          )

        {Buffer.text_between_inclusive(buf, from, to), :charwise}

      :line ->
        {anchor_line, _} = ms.visual_anchor
        {cursor_line, _} = cursor
        start_line = min(anchor_line, cursor_line)
        end_line = max(anchor_line, cursor_line)
        {Buffer.linewise_register_text(buf, start_line, end_line), :linewise}
    end
  end

  commands(@command_specs)

  command(:toggle_comment_line, "Toggle comment on line",
    requires_buffer: true,
    execute: fn state -> execute(state, :comment_line) end
  )

  command(:toggle_comment_selection, "Toggle comment on selection",
    requires_buffer: true,
    execute: fn state -> execute(state, :comment_visual_selection) end
  )

  command(:delete_chars_at, "Delete character(s) at cursor and yank (x)",
    requires_buffer: true,
    execute: fn state -> execute(state, {:delete_chars_at, 1}) end
  )

  command(:delete_chars_before, "Delete character(s) before cursor and yank (X)",
    requires_buffer: true,
    execute: fn state -> execute(state, {:delete_chars_before, 1}) end
  )
end
