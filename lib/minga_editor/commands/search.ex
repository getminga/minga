defmodule MingaEditor.Commands.Search do
  @moduledoc """
  Search commands: incremental search, confirm/cancel, next/prev match, and
  word-under-cursor search.

  Successful search jumps mark the window's authoritative-scroll marker (#2652)
  in their success branch, so a hit landing on the same committed top still
  discards a frontend-held local scroll offset. Failed searches (no pattern, no
  match, no word under cursor) deliberately do not mark: a no-op must never
  discard the user's local scroll. See
  `MingaEditor.Commands.@authoritative_scroll_commands` for the dispatch-marked
  set.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Buffer.TextSnapshot
  alias Minga.Core.Plural
  alias Minga.Core.Unicode
  alias Minga.Editing.Search.Match
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.TodoSearchWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.Window
  alias Minga.Mode
  alias Minga.Mode.CommandState
  alias Minga.Mode.SearchPromptState
  alias Minga.Mode.SearchState
  alias Minga.Mode.SubstituteConfirmState

  @type state :: EditorState.t()

  @typedoc "An addressed line range with the revision it was resolved against, if known."
  @type line_target ::
          {:lines, :whole | :last | {non_neg_integer(), non_neg_integer()},
           :current | {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()}}

  @typep substitution_source ::
           {String.t(), TextSnapshot.identity(), non_neg_integer(), [String.t()], [String.t()],
            [String.t()]}

  @command_specs [
    {:incremental_search, "Start incremental search", false},
    {:confirm_search, "Confirm search", false},
    {:cancel_search, "Cancel search", false},
    {:search_next, "Next search match", false},
    {:search_prev, "Previous search match", false},
    {:search_word_under_cursor_forward, "Search word under cursor (forward)", true},
    {:search_word_under_cursor_backward, "Search word under cursor (backward)", true},
    {:confirm_project_search, "Confirm project search", true},
    {:substitute_confirm_advance, "Advance substitute confirmation", true},
    {:apply_substitute_confirm, "Apply substitute and confirm", true},
    {:use_selection_for_find, "Use selection for Find (Cmd+E)", true}
  ]

  @spec execute(state(), Mode.command()) :: state()

  def execute(
        %{
          workspace: %{
            keymap_scope: :agent,
            agent_ui: %{panel: %{input_focused: false}},
            editing: %{mode_state: %SearchState{} = ms}
          }
        } = state,
        :incremental_search
      ) do
    {state, found?} = AgentSubStates.incremental_transcript_search(state, ms.input)
    record_incremental_match(state, found?)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}, editing: %{mode_state: %SearchState{} = ms}}} =
          state,
        :incremental_search
      )
      when is_pid(buf) do
    if ms.input == "" do
      Buffer.move_to(buf, ms.original_cursor)
      # An empty query matches nothing and misses nothing.
      record_incremental_match(state, true)
    else
      content = Buffer.content(buf)

      case Minga.Editing.search_next(content, ms.input, ms.original_cursor, ms.direction) do
        nil ->
          record_incremental_match(state, false)

        {line, col} ->
          Buffer.move_to(buf, {line, col})

          %{
            state
            | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
          }
          |> record_incremental_match(true)
      end
    end
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %SearchState{}}}} = state,
        :incremental_search
      ),
      do: state

  def execute(
        %{workspace: %{editing: %{mode_state: %SearchState{} = ms}}} = state,
        command
      )
      when command in [:confirm_search, :cancel_search] do
    execute(state, command, ms)
  end

  def execute(
        %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} =
          state,
        :search_next
      ) do
    AgentSubStates.step_transcript_search(state, :next)
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            search: %{last_pattern: pattern, last_direction: dir, last_options: opts}
          }
        } = state,
        :search_next
      )
      when is_binary(pattern) and is_pid(buf) do
    content = Buffer.content(buf)
    cursor = Buffer.cursor(buf)

    case Minga.Editing.search_next(content, pattern, cursor, dir, opts) do
      nil ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Pattern not found: #{pattern}"
        )

      {line, col} ->
        Buffer.move_to(buf, {line, col})

        state = %{
          state
          | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
        }

        auto_unfold_at(state, line)
    end
  end

  def execute(state, :search_next) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No previous search pattern")
  end

  def execute(
        %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} =
          state,
        :search_prev
      ) do
    AgentSubStates.step_transcript_search(state, :prev)
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            search: %{last_pattern: pattern, last_direction: dir, last_options: opts}
          }
        } = state,
        :search_prev
      )
      when is_binary(pattern) and is_pid(buf) do
    reverse = if dir == :forward, do: :backward, else: :forward
    content = Buffer.content(buf)
    cursor = Buffer.cursor(buf)

    case Minga.Editing.search_next(content, pattern, cursor, reverse, opts) do
      nil ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Pattern not found: #{pattern}"
        )

      {line, col} ->
        Buffer.move_to(buf, {line, col})

        state = %{
          state
          | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
        }

        auto_unfold_at(state, line)
    end
  end

  def execute(state, :search_prev) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No previous search pattern")
  end

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, direction)
      when direction in [:search_word_under_cursor_forward, :search_word_under_cursor_backward] do
    {content, cursor} = Buffer.content_and_cursor(buf)
    direction = if direction == :search_word_under_cursor_forward, do: :forward, else: :backward

    case Minga.Editing.search_word_next(content, cursor, direction) do
      nil ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "No word under cursor")

      {word, position} ->
        apply_search_result(position, state, buf, word, direction, cursor_word: true)
    end
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %SearchPromptState{} = ms}}} = state,
        :confirm_project_search
      ) do
    execute(state, :confirm_project_search, ms)
  end

  def execute(
        %{workspace: %{editing: %{mode_state: %{input: query}}}} = state,
        :confirm_project_search
      )
      when is_binary(query) and query != "" do
    # The `rg`/`grep` scan runs off the editor input path inside ProjectSearchSource.async_fetch/1,
    # so confirming a search never blocks the editor on a large repository.
    MingaEditor.UI.Picker.ProjectSearchSource.search(state, query)
  end

  def execute(state, :confirm_project_search) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Empty search query")
  end

  # Advance cursor to current match during substitute confirm
  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode_state: %SubstituteConfirmState{} = ms}
          }
        } =
          state,
        :substitute_confirm_advance
      ) do
    if buf == ms.buffer do
      case move_to_offer(ms) do
        :ok -> state
        {:error, reason} -> reject_substitute_confirm(state, reason)
      end
    else
      reject_substitute_confirm(state, :inactive)
    end
  end

  def execute(state, :substitute_confirm_advance), do: state

  # Apply accepted substitutions from an explicit finishing mode state or current mode state.
  def execute(state, {:apply_substitute_confirm, %SubstituteConfirmState{} = ms}) do
    if state.workspace.buffers.active == ms.buffer do
      apply_confirmed_matches(state, ms)
    else
      reject_substitute_confirm(state, :inactive)
    end
  end

  def execute(
        %{
          workspace: %{
            buffers: %{active: buf},
            editing: %{mode_state: %SubstituteConfirmState{} = ms}
          }
        } =
          state,
        :apply_substitute_confirm
      ) do
    if buf == ms.buffer do
      apply_confirmed_matches(state, ms)
    else
      reject_substitute_confirm(state, :inactive)
    end
  end

  def execute(state, :apply_substitute_confirm), do: state

  # ── Use selection for Find (Cmd+E) ────────────────────────────────────────

  def execute(%{workspace: %{buffers: %{active: buf}}} = state, :use_selection_for_find)
      when is_pid(buf) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)
    text = word_at_cursor(gb, cursor)

    if text != "" do
      state = record_search(state, text, :forward)

      if state.frontend.backend in [:gui, :native_gui] and state.frontend.port_manager do
        MingaEditor.Frontend.clipboard_write(state.frontend.port_manager, text, :find)
      end

      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Using \"#{text}\" for Find")
    else
      state
    end
  end

  @doc "Executes a leaving search or search-prompt command with its originating mode state."
  @spec execute(state(), Mode.command(), SearchState.t() | SearchPromptState.t()) :: state()
  def execute(
        %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} =
          state,
        :confirm_search,
        %SearchState{} = ms
      ) do
    AgentSubStates.confirm_transcript_search(state, ms.input)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        :confirm_search,
        %SearchState{} = ms
      )
      when is_pid(buf) do
    position =
      Minga.Editing.search_next(Buffer.content(buf), ms.input, ms.original_cursor, ms.direction)

    # Incremental input may have moved to a prefix match. A failed final
    # search must not leave subsequent editing commands at that preview.
    if is_nil(position), do: Buffer.move_to(buf, ms.original_cursor)

    apply_search_result(position, state, buf, ms.input, ms.direction)
  end

  def execute(state, :confirm_search, %SearchState{}), do: state

  def execute(
        %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} =
          state,
        :cancel_search,
        %SearchState{}
      ) do
    AgentSubStates.cancel_transcript_search(state)
  end

  def execute(
        %{workspace: %{buffers: %{active: buf}}} = state,
        :cancel_search,
        %SearchState{} = ms
      )
      when is_pid(buf) do
    Buffer.move_to(buf, ms.original_cursor)
    state
  end

  def execute(state, :cancel_search, %SearchState{}), do: state

  def execute(state, :confirm_project_search, %SearchPromptState{input: query})
      when is_binary(query) and query != "" do
    MingaEditor.UI.Picker.ProjectSearchSource.search(state, query)
  end

  def execute(state, :confirm_project_search, %SearchPromptState{}) do
    MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Empty search query")
  end

  @doc "Starts substitute confirm mode by finding all matches and transitioning."
  @spec start_substitute_confirm(state(), pid(), line_target(), String.t(), String.t(), boolean()) ::
          state()
  def start_substitute_confirm(state, buf, target, pattern, replacement, global?) do
    case substitution_source(buf, target) do
      {:ok, {content, snapshot, first, _before, lines, _after}} ->
        matches = Minga.Editing.substitution_matches(lines, first, pattern, global?)
        offer_substitutions(state, buf, content, snapshot, pattern, replacement, matches)

      {:error, reason} ->
        reject_substitute_confirm(state, reason)
    end
  end

  @spec offer_substitutions(
          state(),
          pid(),
          String.t(),
          TextSnapshot.identity(),
          String.t(),
          String.t(),
          [Match.t()]
        ) :: state()
  defp offer_substitutions(
         state,
         buf,
         content,
         {_, version, _} = snapshot,
         pattern,
         replacement,
         matches
       ) do
    case matches do
      [] ->
        MingaEditor.Shell.Traditional.NoticeWorkflow.publish(
          state,
          "Pattern not found: #{pattern}"
        )

      [_ | _] ->
        ms =
          SubstituteConfirmState.new(matches, pattern, replacement, content, buf, version)
          |> SubstituteConfirmState.with_snapshot(snapshot)

        case move_to_offer(ms) do
          :ok ->
            state = record_substitution(state, pattern)

            %{
              state
              | workspace:
                  MingaEditor.Session.State.transition_mode(
                    state.workspace,
                    :substitute_confirm,
                    ms
                  )
            }

          {:error, reason} ->
            reject_substitute_confirm(state, reason)
        end
    end
  end

  @typep confirmation_error :: :stale | :read_only | :not_alive | :inactive | :invalid_range

  @spec substitution_source(pid(), line_target()) ::
          {:ok, substitution_source()} | {:error, confirmation_error()}
  defp substitution_source(buf, {:lines, range, expected}) do
    %TextSnapshot{content: content, version: version, sequence: sequence} =
      snapshot = Buffer.text_snapshot(buf)

    identity = TextSnapshot.identity(snapshot)

    if expected == :current or expected == {version, sequence} do
      lines = :binary.split(content, "\n", [:global])
      terminal_newline? = byte_size(content) > 0 and :binary.last(content) == ?\n
      range = normalize_cursor_range(range, expected, lines, terminal_newline?)

      case partition_lines(lines, range, terminal_newline?) do
        {:ok, {first, before, selected, after_lines}} ->
          {:ok, {content, identity, first, before, selected, after_lines}}

        :error ->
          {:error, :invalid_range}
      end
    else
      {:error, :stale}
    end
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  # A range captured from the caret or Visual selection can include the empty
  # caret position after the last text line. Numeric Ex addresses cannot.
  @spec normalize_cursor_range(
          :whole | :last | {non_neg_integer(), non_neg_integer()},
          :current | {non_neg_integer(), Minga.Buffer.ChangeLog.sequence()},
          [String.t()],
          boolean()
        ) :: :whole | :last | {non_neg_integer(), non_neg_integer()}
  defp normalize_cursor_range({first, last}, {_v, _s}, lines, true) do
    last_text_line = length(lines) - 2
    {min(first, last_text_line), min(last, last_text_line)}
  end

  defp normalize_cursor_range(range, _expected, _lines, _terminal_newline?), do: range

  @spec partition_lines(
          [String.t()],
          :whole | :last | {non_neg_integer(), non_neg_integer()},
          boolean()
        ) :: {:ok, {non_neg_integer(), [String.t()], [String.t()], [String.t()]}} | :error
  defp partition_lines(lines, :whole, _terminal_newline?), do: {:ok, {0, [], lines, []}}

  defp partition_lines(lines, :last, terminal_newline?) do
    # A trailing newline terminates the last text line rather than adding another one.
    first = length(lines) - if(terminal_newline?, do: 2, else: 1)
    partition_lines(lines, {first, first}, terminal_newline?)
  end

  defp partition_lines(lines, {first, last}, terminal_newline?) when first <= last do
    {before, rest} = Enum.split(lines, first)
    count = last - first + 1
    {selected, after_lines} = Enum.split(rest, count)

    # Do not treat the empty position after a terminal newline as an Ex-addressable line.
    ends_at_sentinel? = after_lines == [] and terminal_newline?

    if length(selected) == count and not ends_at_sentinel?,
      do: {:ok, {first, before, selected, after_lines}},
      else: :error
  end

  defp partition_lines(_lines, _range, _terminal_newline?), do: :error

  @spec resolve_confirm_snapshot(SubstituteConfirmState.t()) ::
          {:ok, TextSnapshot.identity()} | {:error, :stale}
  defp resolve_confirm_snapshot(%SubstituteConfirmState{snapshot: {_, _, _} = snapshot}),
    do: {:ok, snapshot}

  defp resolve_confirm_snapshot(%SubstituteConfirmState{buffer: buffer, version: version}) do
    case Buffer.file_sync_revision(buffer) do
      {_, ^version, _} = snapshot -> {:ok, snapshot}
      _stale -> {:error, :stale}
    end
  end

  @spec move_to_offer(SubstituteConfirmState.t()) :: :ok | {:error, confirmation_error()}
  defp move_to_offer(ms) do
    %Match{line: line, col: col} = SubstituteConfirmState.current_match(ms)

    with {:ok, snapshot} <- resolve_confirm_snapshot(ms) do
      case Buffer.move_to_if_snapshot(ms.buffer, snapshot, {line, col}) do
        {:ok, _position} ->
          :ok

        {:error, :position_out_of_range} ->
          retry_clamped_offer_move(ms, snapshot, line, col)

        {:error, :stale} ->
          {:error, :stale}
      end
    end
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  @spec retry_clamped_offer_move(
          SubstituteConfirmState.t(),
          TextSnapshot.identity(),
          non_neg_integer(),
          non_neg_integer()
        ) :: :ok | {:error, :stale}
  defp retry_clamped_offer_move(ms, snapshot, line, col) do
    # Literal byte matches can start within a grapheme. Keep the original
    # caret-clamping behavior without moving against a newer revision.
    text = :binary.split(ms.original_content, "\n", [:global]) |> Enum.at(line)
    clamped = Minga.Buffer.Cursor.caret_column(text, col)

    case Buffer.move_to_if_snapshot(ms.buffer, snapshot, {line, clamped}) do
      {:ok, _position} -> :ok
      {:error, _reason} -> {:error, :stale}
    end
  end

  @spec apply_confirmed_matches(state(), SubstituteConfirmState.t()) :: state()
  defp apply_confirmed_matches(state, ms) do
    accepted = SubstituteConfirmState.accepted_matches(ms)

    case commit_substitute_confirm(ms, accepted) do
      :unchanged ->
        NoticeWorkflow.publish(state, "No substitutions made")

      {:ok, next_snapshot} ->
        restore_substitution_cursor(ms, next_snapshot)
        {_ordinal, total} = SubstituteConfirmState.progress(ms)

        msg =
          case length(accepted) do
            1 -> "1 substitution"
            count -> "#{count} of #{Plural.count(total, "substitution", "substitutions")}"
          end

        state
        |> record_substitution(ms.pattern)
        |> NoticeWorkflow.publish(msg)

      {:error, reason} ->
        reject_substitute_confirm(state, reason)
    end
  end

  @spec commit_substitute_confirm(SubstituteConfirmState.t(), [Match.t()]) ::
          :unchanged | {:ok, TextSnapshot.identity()} | {:error, confirmation_error()}
  defp commit_substitute_confirm(ms, []) do
    with {:ok, snapshot} <- resolve_confirm_snapshot(ms) do
      if Buffer.file_sync_revision(ms.buffer) == snapshot, do: :unchanged, else: {:error, :stale}
    end
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  defp commit_substitute_confirm(ms, accepted) do
    with {:ok, snapshot} <- resolve_confirm_snapshot(ms) do
      new_content =
        Minga.Editing.apply_substitutions(ms.original_content, accepted, ms.replacement)

      Buffer.replace_content_if_snapshot(ms.buffer, snapshot, new_content, :user)
    end
  catch
    :exit, _reason -> {:error, :not_alive}
  end

  @spec restore_substitution_cursor(SubstituteConfirmState.t(), TextSnapshot.identity()) :: :ok
  defp restore_substitution_cursor(ms, snapshot) do
    Buffer.move_to_if_snapshot(
      ms.buffer,
      snapshot,
      {SubstituteConfirmState.first_offered_line(ms), 0}
    )

    :ok
  catch
    # The replacement was committed; a subsequent close does not undo it.
    :exit, _reason -> :ok
  end

  @spec reject_substitute_confirm(state(), confirmation_error()) :: state()
  defp reject_substitute_confirm(state, reason) do
    message =
      case reason do
        :stale -> "Buffer changed, substitution skipped"
        :read_only -> "Buffer is read-only, substitution skipped"
        :not_alive -> "Buffer closed, substitution skipped"
        :inactive -> "Active buffer changed, substitution skipped"
        :invalid_range -> "Invalid substitution range"
      end

    state = %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
    }

    NoticeWorkflow.publish(state, message)
  end

  @doc "Executes a `:substitute` ex-command against the buffer."
  @spec execute_substitute(state(), pid(), line_target(), String.t(), String.t(), boolean()) ::
          state()
  def execute_substitute(state, buf, target, pattern, replacement, global?) do
    case substitution_source(buf, target) do
      {:ok, source} ->
        apply_substitution(state, buf, source, pattern, replacement, global?)

      {:error, reason} ->
        reject_substitute_confirm(state, reason)
    end
  end

  @spec apply_substitution(
          state(),
          pid(),
          substitution_source(),
          String.t(),
          String.t(),
          boolean()
        ) :: state()
  defp apply_substitution(
         state,
         buf,
         {_content, snapshot, _first, before, lines, after_lines},
         pattern,
         replacement,
         global?
       ) do
    case Minga.Editing.substitute_lines(lines, pattern, replacement, global?) do
      {_lines, 0} ->
        NoticeWorkflow.publish(state, "Pattern not found: #{pattern}")

      {replaced, count} ->
        new_content = Enum.join(before ++ replaced ++ after_lines, "\n")
        cursor = Buffer.cursor(buf)

        case Buffer.replace_content_if_snapshot(buf, snapshot, new_content, :user) do
          {:ok, next_snapshot} ->
            restore_cursor(buf, next_snapshot, cursor)
            msg = Plural.count(count, "substitution", "substitutions")
            state |> record_substitution(pattern) |> NoticeWorkflow.publish(msg)

          {:error, reason} ->
            reject_substitute_confirm(state, reason)
        end
    end
  end

  @spec restore_cursor(pid(), TextSnapshot.identity(), Buffer.position()) :: :ok
  defp restore_cursor(buf, snapshot, {line, col}) do
    total = Buffer.line_count(buf)
    safe_line = min(line, max(0, total - 1))

    safe_col =
      case Buffer.lines(buf, safe_line, 1) do
        [text] when byte_size(text) > 0 ->
          min(col, Unicode.last_grapheme_byte_offset(text))

        _ ->
          0
      end

    Buffer.move_to_if_snapshot(buf, snapshot, {safe_line, safe_col})
    :ok
  end

  @spec apply_search_result(
          Buffer.position() | nil,
          state(),
          pid(),
          String.t(),
          Minga.Editing.Search.direction(),
          Minga.Editing.Search.search_opts()
        ) :: state()
  defp apply_search_result(position, state, buf, pattern, direction, opts \\ [])

  # Nothing matched in this buffer: say so, and offer the project search with the same query (`SPC s p` carries it).
  defp apply_search_result(nil, state, _buf, pattern, direction, opts) do
    state
    |> record_search(pattern, direction, opts)
    |> offer_project_search(pattern)
    |> NoticeWorkflow.publish(
      "No matches for “#{pattern}” in this buffer",
      EmptyStateBuilder.next_steps([{:search_project, "search the project"}])
    )
  end

  defp apply_search_result({line, col}, state, buf, pattern, direction, opts) do
    Buffer.move_to(buf, {line, col})

    state = %{
      state
      | workspace: MingaEditor.Session.State.mark_authoritative_scroll(state.workspace)
    }

    state
    |> auto_unfold_at(line)
    |> record_search(pattern, direction, opts)
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec record_search(
          state(),
          String.t(),
          Minga.Editing.Search.direction(),
          Minga.Editing.Search.search_opts()
        ) ::
          state()
  defp record_search(%{workspace: workspace} = state, pattern, direction, opts \\ []) do
    search = SearchData.record(workspace.search, pattern, direction, opts)
    %{state | workspace: MingaEditor.Session.State.set_search(workspace, search)}
  end

  @spec record_substitution(state(), String.t()) :: state()
  defp record_substitution(%{workspace: workspace} = state, pattern) do
    search = SearchData.record_pattern(workspace.search, pattern)
    %{state | workspace: MingaEditor.Session.State.set_search(workspace, search)}
  end

  @spec record_incremental_match(state(), boolean()) :: state()
  defp record_incremental_match(state, found?),
    do: MingaEditor.Editing.update_mode_state(state, &SearchState.record_match(&1, found?))

  @spec offer_project_search(state(), String.t()) :: state()
  defp offer_project_search(%{workspace: workspace} = state, pattern) do
    search =
      SearchData.offer_project_query(
        workspace.search,
        pattern,
        System.monotonic_time(:millisecond)
      )

    %{state | workspace: MingaEditor.Session.State.set_search(workspace, search)}
  end

  @spec project_root() :: term()
  def project_root, do: Minga.Project.resolve_root()

  # Auto-unfold any fold containing the given line in the active window.
  # Handles both per-window folds and decoration folds.
  @spec auto_unfold_at(state(), non_neg_integer()) :: state()
  defp auto_unfold_at(state, line) do
    # Unfold per-window folds
    state =
      case active_foldable_window(state) do
        nil ->
          state

        win ->
          %{
            state
            | workspace:
                MingaEditor.Session.State.set_windows(
                  state.workspace,
                  MingaEditor.State.Windows.unfold_containing(state.workspace.windows, win.id, [
                    line
                  ])
                )
          }
      end

    # Unfold decoration folds
    auto_unfold_decoration_fold(state, line)
  end

  @spec auto_unfold_decoration_fold(state(), non_neg_integer()) :: state()
  defp auto_unfold_decoration_fold(%{workspace: %{buffers: %{active: buffer}}} = state, line)
       when is_pid(buffer) do
    Buffer.open_decoration_folds_at(buffer, line)
    state
  catch
    :exit, _ -> state
  end

  defp auto_unfold_decoration_fold(state, _line), do: state

  @spec active_foldable_window(state()) :: Window.t() | nil
  @spec word_at_cursor(Buffer.document(), {non_neg_integer(), non_neg_integer()}) ::
          String.t()
  defp word_at_cursor(gb, cursor) do
    {start_pos, end_pos} = Minga.Editing.select_inner_word(gb, cursor)
    Document.content_between_inclusive(gb, start_pos, end_pos)
  end

  defp active_foldable_window(state) do
    case MingaEditor.Session.State.active_window_struct(state.workspace) do
      %Window{} = win -> if Window.has_folds?(win), do: win
      nil -> nil
    end
  end

  @doc "Opens project search with an explicitly admitted recovery query, without consulting another offer."
  @spec open_project_search(state(), String.t() | nil) :: state()
  def open_project_search(state, query),
    do: MingaEditor.UI.Picker.ProjectSearchSource.search(state, query || "")

  commands(@command_specs)

  # A query a notice offered (a buffer search that found nothing) seeds the picker.
  command(:search_project, "Search across project files",
    requires_buffer: false,
    execute: fn state ->
      {offer, search} =
        SearchData.take_project_offer(state.workspace.search, System.monotonic_time(:millisecond))

      state
      |> then(&%{&1 | workspace: MingaEditor.Session.State.set_search(&1.workspace, search)})
      |> open_project_search(offer)
    end
  )

  command(:search_todos, "Search TODO markers",
    requires_buffer: false,
    execute: &TodoSearchWorkflow.open/1
  )

  command(:search_buffer, "Search in buffer",
    requires_buffer: false,
    execute: fn
      %{workspace: %{keymap_scope: :agent, agent_ui: %{panel: %{input_focused: false}}}} = state ->
        state
        |> AgentSubStates.start_search()
        |> then(fn started ->
          %{
            started
            | workspace:
                MingaEditor.Session.State.transition_mode(
                  started.workspace,
                  :search,
                  %SearchState{
                    direction: :forward,
                    original_cursor: {0, 0}
                  }
                )
          }
        end)

      %{workspace: %{buffers: %{active: buf}}} = state when is_pid(buf) ->
        %{
          state
          | workspace:
              MingaEditor.Session.State.transition_mode(state.workspace, :search, %SearchState{
                direction: :forward,
                original_cursor: Buffer.cursor(buf)
              })
        }

      state ->
        NoticeWorkflow.publish(state, "No file open")
    end
  )

  command(:search_and_replace, "Search and replace",
    requires_buffer: true,
    execute: fn state ->
      %{
        state
        | workspace:
            MingaEditor.Session.State.transition_mode(
              state.workspace,
              :command,
              CommandState.new("%s/")
            )
      }
    end
  )
end
