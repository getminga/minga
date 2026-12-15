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

  alias Minga.Keymap.Bindings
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
  def handle_key(key, %{prefix_node: prefix} = state) when is_map(prefix) do
    case Bindings.lookup(prefix, key) do
      {:command, command} ->
        {:execute, command, %{state | prefix_node: nil}}

      {:prefix, sub_node} ->
        {:continue, %{state | prefix_node: sub_node}}

      :not_found ->
        handle_builtin_or_default(key, %{state | prefix_node: nil})
    end
  end

  def handle_key(key, %{mode_trie: trie} = state) when is_map(trie) do
    case Bindings.lookup(trie, key) do
      {:command, command} ->
        {:execute, command, state}

      {:prefix, sub_node} ->
        {:continue, %{state | prefix_node: sub_node}}

      :not_found ->
        handle_builtin_or_default(key, state)
    end
  end

  def handle_key(key, state), do: handle_builtin_or_default(key, state)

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
