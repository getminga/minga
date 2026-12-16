defmodule Minga.Mode.Command do
  @moduledoc """
  Vim Command mode (`:` command line) key handler.

  Command mode is entered from Normal mode when `:` is pressed. The user
  types a command string that is accumulated in the FSM state under the
  `:input` key. Pressing **Enter** parses and executes the command, then
  returns to Normal mode. Pressing **Escape** (or **Backspace** on an empty
  buffer) cancels without executing.

  ## Key bindings

  | Key         | Action                                              |
  |-------------|-----------------------------------------------------|
  | `Enter`     | Parse + execute command, transition to Normal       |
  | `Tab`       | Accept selected completion candidate                |
  | `Escape`    | Cancel, transition to Normal                        |
  | `Backspace`, `⌃H` | Delete before cursor; if empty → Normal        |
  | `⌃J` / `⌃K`, `↓` / `↑` | Navigate completion candidates            |
  | `⌃A` / `⌃E` | Move to the start / end of the input               |
  | `⌃W` / `⌃U` | Delete the word before the cursor / to the start   |
  | `←` / `→`  | Move the cursor within the command input             |
  | Printable   | Insert character at the command cursor               |

  ## State contract

  `Minga.Mode.CommandState` owns the input string and its grapheme cursor position. The editor creates an empty command state when entering command mode.
  """

  @behaviour Minga.Mode

  alias Minga.Command.Parser, as: CommandParser
  alias Minga.Editing.LineEdit
  alias Minga.Keymap.Bindings
  alias Minga.Keymap.PromptKeys
  alias Minga.Mode
  alias Minga.Mode.CommandState

  require Minga.Mode

  # Arrow key codepoints sent by libvaxis (exclude from printable range)
  @arrow_left 57_350
  @arrow_right 57_351

  @impl Mode
  @doc """
  Handles a key event in Command mode.

  User-defined command-mode bindings (`mode_trie`) take precedence over the default `:prompt` keymap scope (`PromptKeys`). Unbound keys fall through to the prompt trie and text-editing handlers.

  Returns a `t:Minga.Mode.result/0` describing the FSM transition.
  """
  @spec handle_key(Mode.key(), CommandState.t()) :: Mode.result()
  def handle_key(key, %CommandState{} = state) do
    case Mode.resolve_mode_binding(state, key) do
      {:command, command, next_state} ->
        dispatch_command_binding(command, next_state)

      {:continue, next_state} ->
        {:continue, next_state}

      {:prefix_miss, next_state} ->
        handle_prompt_or_edit(key, next_state)

      :not_found ->
        handle_prompt_or_edit(key, state)
    end
  end

  @spec handle_prompt_or_edit(Mode.key(), CommandState.t()) :: Mode.result()
  defp handle_prompt_or_edit(key, state) do
    case Bindings.lookup(PromptKeys.prompt_trie(list: true), key) do
      {:command, command} -> run(command, state)
      _unbound -> edit(key, state)
    end
  end

  @prompt_commands [:prompt_submit, :prompt_cancel, :prompt_complete, :prompt_next, :prompt_prev]

  @spec dispatch_command_binding(atom() | tuple(), CommandState.t()) :: Mode.result()
  defp dispatch_command_binding(command, state) when command in @prompt_commands,
    do: run(command, state)

  defp dispatch_command_binding(command, state), do: {:execute, command, state, :preserve_count}

  @spec run(atom(), CommandState.t()) :: Mode.result()

  # Enter → execute the highlighted candidate if navigated, otherwise parse raw input
  defp run(:prompt_submit, %CommandState{input: input, candidate_index: idx})
       when idx != 0 do
    {:execute_then_transition, [{:execute_command_candidate, input, idx}], :normal,
     Mode.initial_state()}
  end

  defp run(:prompt_submit, %CommandState{input: input, rename_target: target}) do
    command =
      case CommandParser.parse(input) do
        {:rename, _name} = parsed when target != nil -> {:execute_ex_command, parsed, target}
        parsed -> {:execute_ex_command, parsed}
      end

    {:execute_then_transition, [command], :normal, Mode.initial_state()}
  end

  # Escape → cancel, return to Normal without executing
  defp run(:prompt_cancel, _state),
    do: {:transition, :normal, Mode.initial_state()}

  # Tab → accept selected completion candidate
  defp run(:prompt_complete, state), do: {:execute, [{:accept_command_candidate}], state}

  defp run(:prompt_next, state), do: {:continue, CommandState.move_candidate(state, 1)}
  defp run(:prompt_prev, state), do: {:continue, CommandState.move_candidate(state, -1)}

  @spec edit(Mode.key(), CommandState.t()) :: Mode.result()

  # Backspace and ⌃H remove the grapheme before the cursor; empty input returns to Normal.
  defp edit({cp, _mods}, state) when cp in [8, 127], do: delete_backward(state)

  defp edit({@arrow_left, _mods}, state), do: {:continue, CommandState.move_cursor(state, :left)}

  defp edit({@arrow_right, _mods}, state),
    do: {:continue, CommandState.move_cursor(state, :right)}

  # Printable Unicode characters insert at the cursor and reset completion selection.
  defp edit({codepoint, 0}, state) when Mode.is_printable_codepoint(codepoint) do
    {:continue, CommandState.insert_text(state, <<codepoint::utf8>>)}
  end

  defp edit(key, state) do
    case LineEdit.edit_for_key(key) do
      nil -> {:continue, state}
      :delete_backward -> delete_backward(state)
      edit -> {:continue, CommandState.line_edit(state, edit)}
    end
  end

  @spec delete_backward(CommandState.t()) :: Mode.result()
  defp delete_backward(state) do
    case CommandState.backspace(state) do
      %CommandState{input: ""} -> {:transition, :normal, Mode.initial_state()}
      next -> {:continue, next}
    end
  end
end
