defmodule Minga.Mode.Insert do
  @moduledoc """
  Vim Insert mode key handler.

  In Insert mode, most key presses insert the corresponding character into
  the buffer. A small number of special keys have dedicated meanings:

  | Key       | Action                              |
  |-----------|-------------------------------------|
  | `Escape`  | Transition back to Normal mode      |
  | Backspace | Delete character before cursor      |
  | Enter     | Insert a newline                    |
  | Tab       | Insert indentation at cursor        |
  | Arrow keys| Move cursor (without leaving Insert)|
  | Other     | Insert the UTF-8 character          |
  """

  @behaviour Minga.Mode

  alias Minga.Mode

  # Special codepoints
  @escape 27
  @enter 13
  @tab 9

  # Canonical protocol arrow codepoints.
  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_left 57_350
  @arrow_right 57_351

  @impl Mode
  @doc """
  Handles a key event in Insert mode.

  User-defined insert-mode bindings (via `Keymap.mode_trie(:insert)`)
  are checked first so they always take precedence over built-in keys.
  Otherwise, the default insert-mode handling applies.

  Returns a `t:Minga.Mode.result/0` indicating what the editor should do.
  """
  @spec handle_key(Mode.key(), Mode.state()) :: Mode.result()
  def handle_key(key, state) do
    case Mode.resolve_mode_binding(state, key) do
      {:command, command, next_state} -> {:execute, command, next_state}
      {:continue, next_state} -> {:continue, next_state}
      {:prefix_miss, next_state} -> handle_builtin_or_default(key, next_state)
      :not_found -> handle_builtin_or_default(key, state)
    end
  end

  @spec handle_builtin_or_default(Mode.key(), Mode.state()) :: Mode.result()

  # Escape → back to Normal.
  # Insert mode tracks the insertion point after the last typed character.
  # Normal mode rests on a character cell, so move left only after edits.
  defp handle_builtin_or_default({@escape, _mods}, %{insert_changed: true} = state) do
    {:execute_then_transition, [:move_left], :normal, %{state | insert_changed: false}}
  end

  defp handle_builtin_or_default({@escape, _mods}, state) do
    {:transition, :normal, state}
  end

  # Backspace (ASCII DEL 127 or BS 8)
  defp handle_builtin_or_default({cp, _mods}, state) when cp in [8, 127] do
    {:execute, :delete_before, mark_insert_changed(state)}
  end

  # Forward delete (Kitty 57376 / legacy 57349 / AppKit 0xF728)
  defp handle_builtin_or_default({cp, _mods}, state) when cp in [57_376, 57_349, 0xF728] do
    {:execute, :delete_at, mark_insert_changed(state)}
  end

  # Enter
  defp handle_builtin_or_default({@enter, _mods}, state) do
    {:execute, :insert_newline, mark_insert_changed(state)}
  end

  # Tab
  defp handle_builtin_or_default({@tab, 0}, state) do
    {:execute, :insert_tab, mark_insert_changed(state)}
  end

  # Arrow keys — allow cursor movement without leaving Insert mode
  defp handle_builtin_or_default({cp, _mods}, state) when cp in [@arrow_up, 0xF700] do
    {:execute, :move_up, state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [@arrow_down, 0xF701] do
    {:execute, :move_down, state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [@arrow_left, 0xF702] do
    {:execute, :move_left, state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [@arrow_right, 0xF703] do
    {:execute, :move_right, state}
  end

  # Navigation keys — move or scroll without leaving Insert mode
  defp handle_builtin_or_default({cp, _mods}, state) when cp in [57_360, 0xF729] do
    {:execute, :move_to_line_start, state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [57_361, 0xF72B] do
    {:execute, [:move_to_line_end, :move_after_character], state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [57_362, 0xF72C] do
    {:execute, :page_up, state}
  end

  defp handle_builtin_or_default({cp, _mods}, state) when cp in [57_363, 0xF72D] do
    {:execute, :page_down, state}
  end

  # Unbound Kitty and NSEvent functional keys are not private-use text.
  defp handle_builtin_or_default({codepoint, _mods}, state)
       when codepoint in 57_344..57_454 or codepoint in 0xF700..0xF747 do
    {:continue, state}
  end

  # Shifted text already carries its intended Unicode codepoint.
  defp handle_builtin_or_default({codepoint, modifiers}, state)
       when codepoint >= 32 and codepoint <= 0x10FFFF and modifiers in [0, 1] do
    char = <<codepoint::utf8>>
    {:execute, {:insert_char, char}, mark_insert_changed(state)}
  rescue
    ArgumentError -> {:continue, state}
  end

  # Ignore all other keys (control sequences, unknown modifiers, etc.)
  defp handle_builtin_or_default(_key, state) do
    {:continue, state}
  end

  @spec mark_insert_changed(Mode.state()) :: Mode.state()
  defp mark_insert_changed(%{insert_changed: _} = state), do: %{state | insert_changed: true}
  defp mark_insert_changed(state), do: state
end
