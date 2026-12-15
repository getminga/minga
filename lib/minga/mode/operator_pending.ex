defmodule Minga.Mode.OperatorPending do
  @moduledoc """
  Operator-Pending mode — entered when `d`, `c`, or `y` is pressed in Normal mode.

  The mode waits for a **motion key** (or the operator repeated for a
  line-wise variant) and then emits the appropriate command tuple that the
  editor can execute via `Minga.Editing.Operator`.

  ## State keys added by this mode

  In addition to the standard `:count` key from `Minga.Mode.state/0`, the
  FSM state carries:

  * `:operator` — `:delete | :change | :yank` — the pending operator.
  * `:op_count` — `pos_integer() | nil` — explicit count accumulated *before*
    the operator key was pressed (e.g. the `3` in `3dw`).
  * `:pending_g` — `boolean()` — `true` while waiting for the second `g` of a
    `gg` (document-start) sequence.

  ## Emitted commands

  | Key sequence | Command(s)                               |
  |--------------|------------------------------------------|
  | `dw`         | `{:delete_motion, :word_forward}`        |
  | `db`         | `{:delete_motion, :word_backward}`       |
  | `de`         | `{:delete_motion, :word_end}`            |
  | `d0`         | `{:delete_motion, :line_start}`          |
  | `d$`         | `{:delete_motion, :line_end}`            |
  | `dgg`        | `{:delete_motion, :document_start}`      |
  | `dG`         | `{:delete_motion, :document_end}`        |
  | `dd`         | `{:delete_lines_counted, n}`             |
  | `cw`         | `{:change_motion, :word_forward}`        |
  | `cc`         | `{:change_lines_counted, n}`             |
  | `yw`         | `{:yank_motion, :word_forward}`          |
  | `yy`         | `{:yank_lines_counted, n}`               |

  The `c*` variants transition to `:insert` mode; all others return to `:normal`.

  ## Count semantics

  `3dw` saves `3` as `:op_count`. Pressing `w` emits one delete command with the multiplied count, so the motion selects one range before the document changes.

  `d3w` — the `3` is accumulated as the ordinary `:count` in this mode;
  the same multiplication applies.

  `G` and `gg` use an explicit multiplied count as an absolute line number,
  including an explicit count of one.

  ## Text object keys

  After the operator, pressing `i` or `a` enters **text-object mode**:

  * `i` → inner (`:inner`) — stored in `:text_object_modifier`
  * `a` → around (`:around`) — stored in `:text_object_modifier`

  The next key then selects the text object:

  | Key | Object                              |
  |-----|-------------------------------------|
  | `w` | word (`iw` / `aw`)                  |
  | `p` | paragraph (`ip` / `ap`)             |
  | `s` | sentence (`is` / `as`)              |
  | `"` | double-quoted string (`i"` / `a"`)  |
  | `'` | single-quoted string (`i'` / `a'`)  |
  | `(` or `)` | parentheses (`i(` / `a(`) |
  | `[` or `]` | brackets (`i[` / `a[`)   |
  | `{` or `}` | braces (`i{` / `a{`)     |

  The emitted command is `{:delete_text_object, modifier, spec}` (or
  `:change_text_object` / `:yank_text_object`), which the editor executes by
  calling the appropriate `Minga.Editing.TextObject` function.
  """

  @behaviour Minga.Mode

  import Bitwise

  alias Minga.Mode
  alias Minga.Mode.OperatorPendingState, as: OPState
  alias Minga.Mode.TextObjectKeys

  require Minga.Editing.Motion.Word, as: Word
  require Minga.Mode
  require TextObjectKeys

  @escape 27
  @ctrl 0x02

  @impl Mode
  @doc """
  Handles a key in Operator-Pending mode.

  Returns a `t:Minga.Mode.result/0`.
  """
  @spec handle_key(Mode.key(), Mode.state()) :: Mode.result()

  # Consume the search target before ordinary motion, count and text-object keys.
  def handle_key({codepoint, 0}, %OPState{pending_find: dir} = state)
      when dir != nil and Mode.is_printable_codepoint(codepoint) do
    execute_single_motion(
      state,
      {:char_search, dir, <<codepoint::utf8>>, OPState.total_count(state), :initial}
    )
  end

  def handle_key(_key, %OPState{pending_find: dir} = state) when dir != nil do
    {:transition, :normal, OPState.to_base_state(state)}
  end

  # ── Text object modifier (i / a) ─────────────────────────────────────────

  # `i` enters "inner" text object mode (only when no sub-pending state is active).
  def handle_key(
        {?i, 0},
        %OPState{text_object_modifier: nil, pending_g: false, pending_find: nil} = state
      ) do
    {:continue, %{state | text_object_modifier: :inner}}
  end

  # `a` enters "around" text object mode (only when no sub-pending state is active).
  def handle_key(
        {?a, 0},
        %OPState{text_object_modifier: nil, pending_g: false, pending_find: nil} = state
      ) do
    {:continue, %{state | text_object_modifier: :around}}
  end

  # ── Text object completion ─────────────────────────────────────────────────
  #
  # These clauses match only when a text_object_modifier is pending.

  def handle_key({key, 0}, %OPState{text_object_modifier: modifier} = state)
      when modifier in [:inner, :around] and TextObjectKeys.suffix?(key) do
    execute_text_object(state, modifier, TextObjectKeys.fetch!(key))
  end

  def handle_key(_key, %OPState{text_object_modifier: modifier} = state)
      when modifier in [:inner, :around] do
    {:transition, :normal, OPState.to_base_state(state)}
  end

  # ── Pending g prefix (gg = document start) ───────────────────────────────

  def handle_key({?g, 0}, %OPState{pending_g: true} = state) do
    execute_with_motion(%{state | pending_g: false}, :document_start)
  end

  def handle_key(_key, %OPState{pending_g: true} = state) do
    {:transition, :normal, OPState.to_base_state(state)}
  end

  # ── Mode-trie precedence before built-in motions/operators ────────────────

  def handle_key(key, %OPState{} = state) do
    case Mode.resolve_mode_binding(state, key) do
      {:command, command} ->
        {:execute, command, state}

      :not_found ->
        handle_builtin(key, state)
    end
  end

  @spec handle_builtin(Mode.key(), OPState.t()) :: Mode.result()

  # ── Count accumulation ───────────────────────────────────────────────────

  defp handle_builtin({digit, 0}, %OPState{count: count} = state) when digit in ?1..?9 do
    digit_val = digit - ?0
    new_count = if count, do: count * 10 + digit_val, else: digit_val
    {:continue, %{state | count: new_count}}
  end

  # `0` with an in-progress count extends it; otherwise it's the line-start motion.
  defp handle_builtin({?0, 0}, %OPState{count: count} = state) when is_integer(count) do
    {:continue, %{state | count: count * 10}}
  end

  defp handle_builtin({?0, 0}, %OPState{} = state) do
    execute_with_motion(state, :line_start)
  end

  # ── Two-key g prefix (gg = document start) ───────────────────────────────

  defp handle_builtin({?g, 0}, %OPState{} = state) do
    {:continue, %{state | pending_g: true}}
  end

  # ── Word motions ─────────────────────────────────────────────────────────

  defp handle_builtin({?w, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_forward)
  end

  defp handle_builtin({?b, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_backward)
  end

  defp handle_builtin({?e, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_end)
  end

  # ── Line / document motions ───────────────────────────────────────────────

  defp handle_builtin({?$, 0}, %OPState{} = state) do
    execute_with_motion(state, :line_end)
  end

  defp handle_builtin({?^, 0}, %OPState{} = state) do
    execute_with_motion(state, :first_non_blank)
  end

  defp handle_builtin({?G, 0}, %OPState{} = state) do
    execute_with_motion(state, :document_end)
  end

  # ── WORD motions ──────────────────────────────────────────────────────────

  defp handle_builtin({?W, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_forward_big)
  end

  defp handle_builtin({?B, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_backward_big)
  end

  defp handle_builtin({?E, 0}, %OPState{} = state) do
    execute_with_motion(state, :word_end_big)
  end

  # ── Paragraph motions ─────────────────────────────────────────────────────

  defp handle_builtin({?{, 0}, %OPState{} = state) do
    execute_with_motion(state, :paragraph_backward)
  end

  defp handle_builtin({?}, 0}, %OPState{} = state) do
    execute_with_motion(state, :paragraph_forward)
  end

  # ── Character searches ───────────────────────────────────────────────────

  defp handle_builtin({?f, 0}, %OPState{} = state), do: {:continue, %{state | pending_find: :f}}
  defp handle_builtin({?F, 0}, %OPState{} = state), do: {:continue, %{state | pending_find: :F}}
  defp handle_builtin({?t, 0}, %OPState{} = state), do: {:continue, %{state | pending_find: :t}}
  defp handle_builtin({?T, 0}, %OPState{} = state), do: {:continue, %{state | pending_find: :T}}

  defp handle_builtin({?;, 0}, %OPState{} = state),
    do: execute_single_motion(state, {:char_search_repeat, :same, OPState.total_count(state)})

  defp handle_builtin({?,, 0}, %OPState{} = state),
    do: execute_single_motion(state, {:char_search_repeat, :reverse, OPState.total_count(state)})

  # ── Bracket matching ──────────────────────────────────────────────────────

  defp handle_builtin({?%, 0}, %OPState{} = state) do
    execute_with_motion(state, :match_bracket)
  end

  # ── Double-operator: line-wise variants (dd / cc / yy / >> / <<) ─────────

  defp handle_builtin({?d, 0}, %OPState{operator: :delete} = state) do
    {:execute_then_transition, [{:delete_lines_counted, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  defp handle_builtin({?c, 0}, %OPState{operator: :change} = state) do
    {:execute_then_transition, [{:change_lines_counted, OPState.total_count(state)}], :insert,
     OPState.to_base_state(state)}
  end

  defp handle_builtin({?y, 0}, %OPState{operator: :yank} = state) do
    {:execute_then_transition, [{:yank_lines_counted, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  # gcc — comment current line(s)
  defp handle_builtin({?c, 0}, %OPState{operator: :comment} = state) do
    {:execute_then_transition, [{:comment_line, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  # >> — indent current line(s): the count before > is the number of lines
  defp handle_builtin({?>, 0}, %OPState{operator: :indent} = state) do
    {:execute_then_transition, [{:indent_lines, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  # << — dedent current line(s)
  defp handle_builtin({?<, 0}, %OPState{operator: :dedent} = state) do
    {:execute_then_transition, [{:dedent_lines, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  # == — reindent current line(s)
  defp handle_builtin({?=, 0}, %OPState{operator: :reindent} = state) do
    {:execute_then_transition, [{:reindent_lines, OPState.total_count(state)}], :normal,
     OPState.to_base_state(state)}
  end

  # ── Page / half-page motions ───────────────────────────────────────────────

  defp handle_builtin({?d, mods}, %OPState{} = state) when band(mods, @ctrl) != 0 do
    execute_with_motion(state, :half_page_down)
  end

  defp handle_builtin({?u, mods}, %OPState{} = state) when band(mods, @ctrl) != 0 do
    execute_with_motion(state, :half_page_up)
  end

  defp handle_builtin({?f, mods}, %OPState{} = state) when band(mods, @ctrl) != 0 do
    execute_with_motion(state, :page_down)
  end

  defp handle_builtin({?b, mods}, %OPState{} = state) when band(mods, @ctrl) != 0 do
    execute_with_motion(state, :page_up)
  end

  # ── Escape: cancel back to Normal ────────────────────────────────────────

  defp handle_builtin({@escape, _mods}, %OPState{} = state) do
    {:transition, :normal, OPState.to_base_state(state)}
  end

  # ── Unknown key: no-op ───────────────────────────────────────────────────

  defp handle_builtin(_key, state) do
    {:continue, state}
  end

  # ── Private helpers ───────────────────────────────────────────────────────
  @spec execute_single_motion(OPState.t(), atom() | tuple()) :: Mode.result()
  defp execute_single_motion(%OPState{operator: operator} = state, motion) do
    cmd = motion_command(operator, motion)
    target_mode = if operator == :change, do: :insert, else: :normal
    {:execute_then_transition, [cmd], target_mode, OPState.to_base_state(state)}
  end

  # Emits a text-object command and transitions to the appropriate mode.
  @spec execute_text_object(OPState.t(), OPState.text_object_modifier(), term()) :: Mode.result()
  defp execute_text_object(%OPState{operator: operator} = state, :around, :word)
       when operator in [:delete, :change, :yank] do
    finish_text_object(state, :around, {:word, OPState.total_count(state)})
  end

  defp execute_text_object(state, modifier, object_spec),
    do: finish_text_object(state, modifier, object_spec)

  @spec finish_text_object(OPState.t(), OPState.text_object_modifier(), term()) :: Mode.result()
  defp finish_text_object(%OPState{operator: operator} = state, modifier, object_spec) do
    cmd = text_object_command(operator, modifier, object_spec)
    target_mode = if operator == :change, do: :insert, else: :normal
    {:execute_then_transition, [cmd], target_mode, OPState.to_base_state(state)}
  end

  # Maps (operator, modifier, object_spec) → command tuple.
  @spec text_object_command(OPState.operator(), OPState.text_object_modifier(), term()) ::
          Mode.command()
  defp text_object_command(:delete, modifier, spec), do: {:delete_text_object, modifier, spec}
  defp text_object_command(:change, modifier, spec), do: {:change_text_object, modifier, spec}
  defp text_object_command(:yank, modifier, spec), do: {:yank_text_object, modifier, spec}
  defp text_object_command(:comment, modifier, spec), do: {:comment_text_object, modifier, spec}
  defp text_object_command(:indent, modifier, spec), do: {:indent_text_object, modifier, spec}
  defp text_object_command(:dedent, modifier, spec), do: {:dedent_text_object, modifier, spec}
  defp text_object_command(:reindent, modifier, spec), do: {:reindent_text_object, modifier, spec}

  # Build and emit the motion command, with correct repetition.
  @spec execute_with_motion(OPState.t(), atom()) :: Mode.result()
  defp execute_with_motion(%OPState{operator: operator} = state, motion)
       when operator in [:delete, :change, :yank] and
              motion in [:document_start, :document_end] do
    target =
      case OPState.explicit_count(state) do
        nil -> motion
        count -> {:goto_line, count}
      end

    execute_single_motion(state, target)
  end

  # The absolute line-origin motions ignore counts.
  defp execute_with_motion(%OPState{operator: operator} = state, motion)
       when operator in [:delete, :change, :yank] and
              motion in [:line_start, :first_non_blank],
       do: execute_single_motion(state, motion)

  defp execute_with_motion(%OPState{operator: operator} = state, motion) do
    count = OPState.total_count(state)

    cmds = motion_commands(operator, motion, count)

    target_mode = if operator == :change, do: :insert, else: :normal

    # We compute count ourselves — set count to nil so the dispatcher doesn't
    # double-multiply when processing {:execute_then_transition, ...}.
    {:execute_then_transition, cmds, target_mode, OPState.to_base_state(state)}
  end

  @spec motion_commands(OPState.operator(), atom(), pos_integer()) :: [Mode.command()]
  defp motion_commands(operator, motion, count)
       when count > 1 and operator in [:delete, :change, :yank] and
              (motion in [:line_end, :match_bracket] or Word.is_word_motion(motion)),
       do: [counted_motion_command(operator, motion, count)]

  defp motion_commands(operator, :match_bracket, count) when count > 1,
    do: [motion_command(operator, {:match_bracket, count})]

  defp motion_commands(:reindent, motion, count) when count > 1,
    do: [motion_command(:reindent, {:counted_motion, motion, count})]

  defp motion_commands(operator, motion, count),
    do: List.duplicate(motion_command(operator, motion), count)

  @spec counted_motion_command(OPState.operator(), atom(), pos_integer()) :: Mode.command()
  defp counted_motion_command(:delete, motion, count), do: {:delete_motion_counted, motion, count}
  defp counted_motion_command(:change, motion, count), do: {:change_motion_counted, motion, count}
  defp counted_motion_command(:yank, motion, count), do: {:yank_motion_counted, motion, count}

  # Maps (operator, motion) → the command atom/tuple the editor expects.
  @spec motion_command(OPState.operator(), atom() | tuple()) :: Mode.command()
  defp motion_command(:delete, motion), do: {:delete_motion, motion}
  defp motion_command(:change, motion), do: {:change_motion, motion}
  defp motion_command(:yank, motion), do: {:yank_motion, motion}
  defp motion_command(:comment, motion), do: {:comment_motion, motion}
  defp motion_command(:indent, motion), do: {:indent_motion, motion}
  defp motion_command(:dedent, motion), do: {:dedent_motion, motion}
  defp motion_command(:reindent, motion), do: {:reindent_motion, motion}
end
