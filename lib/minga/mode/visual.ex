defmodule Minga.Mode.Visual do
  @moduledoc """
  Vim Visual mode key handler.

  Visual mode is entered from Normal mode via:

  * `v` — characterwise visual (selects individual characters)
  * `V` — linewise visual (selects whole lines)

  The selection spans from the **anchor** (cursor position when visual mode was
  entered, injected into the FSM state by `MingaEditor`) to the **current
  cursor position** (the moving end). All standard motion keys move the cursor
  end, extending or shrinking the selection.

  ## Operators

  | Key      | Action                                          |
  |----------|-------------------------------------------------|
  | `d`      | Delete selection → Normal mode                  |
  | `c`      | Delete selection → Insert mode                  |
  | `y`      | Yank (copy) selection → Normal mode             |
  | `Escape` | Cancel selection → Normal mode                  |

  ## Motions (extend selection)

  | Key    | Motion          |
  |--------|-----------------|
  | `h`    | Move left       |
  | `j`    | Move down       |
  | `k`    | Move up         |
  | `l`    | Move right      |
  | `w`    | Word forward    |
  | `b`    | Word backward   |
  | `e`    | End of word     |
  | `C-d`  | Half-page down  |
  | `C-u`  | Half-page up    |
  | `C-f`  | Page down       |
  | `C-b`  | Page up         |
  | Arrows | Directional move|

  ## State contract

  Visual mode expects the following extra keys in the FSM state (set by the
  editor when transitioning *into* visual mode):

  * `:visual_anchor` — `t:Minga.Buffer.Document.position/0` — the fixed end
    of the selection.
  * `:visual_type` — `:char | :line` — selection granularity.
  """

  @behaviour Minga.Mode

  import Bitwise

  alias Minga.Keymap.Bindings
  alias Minga.Mode
  alias Minga.Mode.CommandState
  alias Minga.Mode.TextObjectKeys
  alias Minga.Mode.VisualState

  require Minga.Mode
  require TextObjectKeys

  # Special codepoints
  @escape 27
  @space 32
  @backspace 127

  # Modifier flags (mirrors MingaEditor.Frontend.Protocol)
  @ctrl 0x02
  @alt 0x04
  @super 0x08

  # Arrow key codepoints sent by libvaxis
  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_left 57_350
  @arrow_right 57_351

  @impl Mode
  @doc """
  Handles a key event in Visual mode.

  Returns a `t:Minga.Mode.result/0` describing what the editor should do.
  """
  @spec handle_key(Mode.key(), VisualState.t()) :: Mode.result()

  # ── Active leader sequence ─────────────────────────────────────────────────

  def handle_key({@escape, _mods}, %VisualState{leader_node: node} = state) when is_map(node) do
    {:execute, :leader_cancel, clear_visual_leader(state, true)}
  end

  def handle_key(
        {@backspace, 0},
        %VisualState{leader_node: node, leader_stack: [parent | stack]} = state
      )
      when is_map(node) do
    new_state = %{
      state
      | leader_node: parent,
        leader_keys: tl(state.leader_keys),
        leader_stack: stack
    }

    {:execute, {:leader_progress, parent}, new_state, :preserve_count}
  end

  def handle_key({@backspace, 0}, %VisualState{leader_node: node} = state) when is_map(node) do
    {:execute, :leader_cancel, clear_visual_leader(state, true)}
  end

  def handle_key(key, %VisualState{leader_node: node} = state) when is_map(node) do
    case Bindings.lookup(node, key) do
      :not_found ->
        {:execute, :leader_cancel, clear_visual_leader(state, true)}

      {:prefix, sub_node} ->
        {:execute, {:leader_progress, sub_node}, descend_leader(state, key, sub_node),
         :preserve_count}

      {:command, command} ->
        {:execute, [:leader_cancel, command], clear_visual_leader(state, true)}
    end
  end

  # ── Pending g prefix (gg / gc / g.) ────────────────────────────────────────

  # g prefix for gg
  def handle_key({?g, 0}, %VisualState{pending_g: true} = state) do
    {:execute, :move_to_document_start, %{state | pending_g: false, count: nil}}
  end

  # gc: toggle comment on visual selection
  def handle_key({?c, 0}, %VisualState{pending_g: true}) do
    {:execute_then_transition, [:comment_visual_selection], :normal, Mode.initial_state()}
  end

  def handle_key({?., 0}, %VisualState{pending_g: true} = state) do
    {:execute, :act_menu, %{state | pending_g: false, count: nil}}
  end

  def handle_key(_key, %VisualState{pending_g: true} = state) do
    {:continue, %{state | pending_g: false, count: nil}}
  end

  # ── Pending find-char motion (f / F / t / T) ───────────────────────────────

  def handle_key({codepoint, 0}, %VisualState{pending_find: dir} = state)
      when dir in [:f, :F, :t, :T] and Mode.is_printable_codepoint(codepoint) do
    char = <<codepoint::utf8>>

    {:execute, {:find_char, dir, char, state.count || 1},
     %{state | pending_find: nil, count: nil}}
  end

  def handle_key(_key, %VisualState{pending_find: dir} = state) when dir != nil do
    {:continue, %{state | pending_find: nil, count: nil}}
  end

  # ── Pending text object modifier (i / a) ──────────────────────────────────

  def handle_key({key, 0}, %VisualState{text_object_modifier: modifier} = state)
      when modifier in [:inner, :around] and TextObjectKeys.suffix?(key) do
    {:execute, [{:visual_text_object, modifier, TextObjectKeys.fetch!(key)}],
     %{state | text_object_modifier: nil, count: nil}}
  end

  def handle_key(_key, %VisualState{text_object_modifier: modifier} = state)
      when modifier in [:inner, :around] do
    {:continue, %{state | text_object_modifier: nil, count: nil}}
  end

  # ── Mode-trie precedence before built-in Visual actions ────────────────────

  def handle_key(key, %VisualState{} = state) do
    case Mode.resolve_mode_binding(state, key) do
      {:command, command, next_state} ->
        {:execute, command, next_state, :preserve_count}

      {:continue, next_state} ->
        {:continue, next_state}

      {:prefix_miss, next_state} ->
        {:continue, %{next_state | count: nil}}

      :not_found ->
        handle_builtin(key, state)
    end
  end

  @spec handle_builtin(Mode.key(), VisualState.t()) :: Mode.result()

  defp handle_builtin({@space, 0}, %VisualState{leader_trie: trie} = state)
       when is_map(trie) and map_size(trie.children) > 0 do
    new_state = %{
      state
      | leader_node: trie,
        leader_keys: ["SPC"],
        leader_stack: []
    }

    {:execute, {:leader_start, trie}, new_state, :preserve_count}
  end

  # ── Count prefix accumulation ──────────────────────────────────────────────

  defp handle_builtin({digit, 0}, %VisualState{count: count} = state) when digit in ?1..?9 do
    digit_value = digit - ?0
    new_count = if count, do: count * 10 + digit_value, else: digit_value
    {:continue, %{state | count: new_count}}
  end

  defp handle_builtin({?0, 0}, %VisualState{count: count} = state) when is_integer(count) do
    {:continue, %{state | count: count * 10}}
  end

  defp handle_builtin({?0, 0}, state) do
    {:execute, :move_to_line_start, state}
  end

  # ── Motions ─────────────────────────────────────────────────────────────────

  defp handle_builtin({?h, 0}, state), do: {:execute, :move_left, state}
  defp handle_builtin({?j, 0}, state), do: {:execute, :move_down, state}
  defp handle_builtin({?k, 0}, state), do: {:execute, :move_up, state}
  defp handle_builtin({?l, 0}, state), do: {:execute, :move_right, state}

  defp handle_builtin({?h, mods}, state) when band(mods, @alt) != 0,
    do: {:execute, :nav_parent, state}

  defp handle_builtin({?l, mods}, state) when band(mods, @alt) != 0,
    do: {:execute, :nav_first_child, state}

  defp handle_builtin({?j, mods}, state) when band(mods, @alt) != 0,
    do: {:execute, :nav_next_sibling, state}

  defp handle_builtin({?k, mods}, state) when band(mods, @alt) != 0,
    do: {:execute, :nav_prev_sibling, state}

  defp handle_builtin({?w, 0}, state), do: {:execute, :word_forward, state}
  defp handle_builtin({?b, 0}, state), do: {:execute, :word_backward, state}
  defp handle_builtin({?e, 0}, state), do: {:execute, :word_end, state}
  defp handle_builtin({?$, 0}, state), do: {:execute, :move_to_line_end, state}
  defp handle_builtin({?^, 0}, state), do: {:execute, :move_to_first_non_blank, state}
  defp handle_builtin({?G, 0}, state), do: {:execute, :move_to_document_end, state}
  defp handle_builtin({?g, 0}, state), do: {:continue, %{state | pending_g: true}}

  # WORD motions
  defp handle_builtin({?W, 0}, state), do: {:execute, :word_forward_big, state}
  defp handle_builtin({?B, 0}, state), do: {:execute, :word_backward_big, state}
  defp handle_builtin({?E, 0}, state), do: {:execute, :word_end_big, state}

  # Character search
  defp handle_builtin({?f, 0}, state), do: {:continue, %{state | pending_find: :f}}
  defp handle_builtin({?F, 0}, state), do: {:continue, %{state | pending_find: :F}}
  defp handle_builtin({?t, 0}, state), do: {:continue, %{state | pending_find: :t}}
  defp handle_builtin({?T, 0}, state), do: {:continue, %{state | pending_find: :T}}

  defp handle_builtin({?;, 0}, state),
    do: {:execute, {:repeat_find_char, state.count || 1}, %{state | count: nil}}

  defp handle_builtin({?,, 0}, state),
    do: {:execute, {:repeat_find_char_reverse, state.count || 1}, %{state | count: nil}}

  # Paragraph motions
  defp handle_builtin({?{, 0}, state), do: {:execute, :paragraph_backward, state}
  defp handle_builtin({?}, 0}, state), do: {:execute, :paragraph_forward, state}

  # Bracket matching
  defp handle_builtin({?%, 0}, state), do: {:execute, :match_bracket, state}

  # Screen-relative
  defp handle_builtin({?H, 0}, state), do: {:execute, {:move_to_screen, :top}, state}
  defp handle_builtin({?M, 0}, state), do: {:execute, {:move_to_screen, :middle}, state}
  defp handle_builtin({?L, 0}, state), do: {:execute, {:move_to_screen, :bottom}, state}

  # ── Page / half-page scrolling ──────────────────────────────────────────────

  defp handle_builtin({?d, mods}, state) when band(mods, @ctrl) != 0,
    do: {:execute, :half_page_down, state}

  defp handle_builtin({?u, mods}, state) when band(mods, @ctrl) != 0,
    do: {:execute, :half_page_up, state}

  defp handle_builtin({?f, mods}, state) when band(mods, @ctrl) != 0,
    do: {:execute, :page_down, state}

  defp handle_builtin({?b, mods}, state) when band(mods, @ctrl) != 0,
    do: {:execute, :page_up, state}

  # Arrow keys
  defp handle_builtin({@arrow_up, _mods}, state), do: {:execute, :move_up, state}
  defp handle_builtin({@arrow_down, _mods}, state), do: {:execute, :move_down, state}
  defp handle_builtin({@arrow_left, _mods}, state), do: {:execute, :move_left, state}
  defp handle_builtin({@arrow_right, _mods}, state), do: {:execute, :move_right, state}

  # ── Wrapping (auto-pair) ──────────────────────────────────────────────────────

  defp handle_builtin({?(, 0}, _state),
    do:
      {:execute_then_transition, [{:wrap_visual_selection, "(", ")"}], :normal,
       Mode.initial_state()}

  defp handle_builtin({?[, 0}, _state),
    do:
      {:execute_then_transition, [{:wrap_visual_selection, "[", "]"}], :normal,
       Mode.initial_state()}

  # Note: { and } are paragraph motions in Visual mode, so { wrapping is not
  # available here. Use operator-pending text objects instead (e.g. vi{).

  defp handle_builtin({?", 0}, _state),
    do:
      {:execute_then_transition, [{:wrap_visual_selection, "\"", "\""}], :normal,
       Mode.initial_state()}

  defp handle_builtin({?', 0}, _state),
    do:
      {:execute_then_transition, [{:wrap_visual_selection, "'", "'"}], :normal,
       Mode.initial_state()}

  defp handle_builtin({?`, 0}, _state),
    do:
      {:execute_then_transition, [{:wrap_visual_selection, "`", "`"}], :normal,
       Mode.initial_state()}

  defp handle_builtin({?A, modifiers}, state) when modifiers in [0, 1],
    do: {:execute, :agent_attach_selection, state}

  # ── Text object selection ──────────────────────────────────────────────────────

  defp handle_builtin({?i, 0}, state), do: {:continue, %{state | text_object_modifier: :inner}}
  defp handle_builtin({?a, 0}, state), do: {:continue, %{state | text_object_modifier: :around}}

  # ── Operators ────────────────────────────────────────────────────────────────

  defp handle_builtin({?>, 0}, _state),
    do: {:execute_then_transition, [:indent_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({?<, 0}, _state),
    do: {:execute_then_transition, [:dedent_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({?=, 0}, _state),
    do: {:execute_then_transition, [:reindent_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({key, 0}, _state) when key in [?d, ?x],
    do: {:execute_then_transition, [:delete_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({?c, mods}, _state) when band(mods, @super) != 0,
    do: {:execute_then_transition, [:yank_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({?c, 0}, _state),
    do: {:execute_then_transition, [:change_visual_selection], :insert, Mode.initial_state()}

  defp handle_builtin({?y, 0}, _state),
    do: {:execute_then_transition, [:yank_visual_selection], :normal, Mode.initial_state()}

  defp handle_builtin({?:, 0}, _state), do: {:transition, :command, %CommandState{}}

  # ── Escape: cancel visual selection ─────────────────────────────────────────

  defp handle_builtin({@escape, _mods}, _state),
    do: {:transition, :normal, Mode.initial_state()}

  defp handle_builtin(_key, state), do: {:continue, state}

  @spec descend_leader(VisualState.t(), Mode.key(), Bindings.node_t()) :: VisualState.t()
  defp descend_leader(state, key, sub_node) do
    %{
      state
      | leader_node: sub_node,
        leader_keys: [Bindings.format_key(key) | state.leader_keys],
        leader_stack: [state.leader_node | state.leader_stack]
    }
  end

  @spec clear_visual_leader(VisualState.t(), boolean()) :: VisualState.t()
  defp clear_visual_leader(state, clear_count?) do
    %{
      state
      | leader_node: nil,
        leader_keys: [],
        leader_stack: [],
        count: if(clear_count?, do: nil, else: state.count)
    }
  end
end
