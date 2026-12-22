defmodule Minga.Mode.Eval do
  @moduledoc """
  Eval mode (`SPC ;`) key handler.

  Eval mode is entered from Normal mode with the `SPC ;` leader key. The user
  types an Elixir expression that is accumulated in the FSM state under the
  `:input` key. Pressing **Enter** evaluates the expression, then returns
  to Normal mode. Pressing **Escape** (or **Backspace** on an empty buffer)
  cancels without evaluating.

  ## Key bindings

  | Key         | Action                                              |
  |-------------|-----------------------------------------------------|
  | `Enter`     | Evaluate expression, transition to Normal           |
  | `Escape`    | Cancel, transition to Normal                        |
  | `Backspace` | Delete last character; if empty → Normal            |
  | Printable   | Append character to the input buffer                |
  """

  @behaviour Minga.Mode

  import Bitwise

  alias Minga.Mode
  alias Minga.Mode.EvalState

  require Minga.Mode

  # Special codepoints
  @escape 27
  @enter 13

  # Enter held with Control, Alt or Command is not bound here, so it does nothing. Without enhanced key reporting a
  # terminal sends Esc then Enter as Alt+Enter when both arrive together, and that must not submit what was dropped.
  @chord_mods 0x0E

  # Arrow key codepoints sent by libvaxis (exclude from printable range)
  @arrow_up 57_352
  @arrow_down 57_353
  @arrow_left 57_350
  @arrow_right 57_351

  @impl Mode
  @doc """
  Handles a key event in Eval mode.

  Returns a `t:Minga.Mode.result/0` describing the FSM transition.
  """
  @spec handle_key(Mode.key(), EvalState.t()) :: Mode.result()

  # Enter → evaluate the accumulated input
  def handle_key({@enter, mods}, %EvalState{input: ""})
      when band(mods, @chord_mods) == 0 do
    {:transition, :normal, Mode.initial_state()}
  end

  def handle_key({@enter, mods}, %EvalState{input: input})
      when band(mods, @chord_mods) == 0 do
    {:execute_then_transition, [{:eval_expression, input}], :normal, Mode.initial_state()}
  end

  # Escape → cancel, return to Normal without evaluating
  def handle_key({@escape, _mods}, %EvalState{}) do
    {:transition, :normal, Mode.initial_state()}
  end

  # Backspace (DEL 127 or BS 8) — remove last char; if empty → Normal
  def handle_key({cp, _mods}, %EvalState{input: input} = state) when cp in [8, 127] do
    case input do
      "" ->
        {:transition, :normal, Mode.initial_state()}

      _ ->
        new_input = String.slice(input, 0, String.length(input) - 1)

        if new_input == "" do
          {:transition, :normal, Mode.initial_state()}
        else
          {:continue, %{state | input: new_input}}
        end
    end
  end

  # Arrow keys — ignored in eval mode
  def handle_key({cp, _mods}, %EvalState{} = state)
      when cp in [@arrow_up, @arrow_down, @arrow_left, @arrow_right] do
    {:continue, state}
  end

  # Printable Unicode characters (no modifiers) → append to input
  def handle_key({codepoint, 0}, %EvalState{input: input} = state)
      when Mode.is_printable_codepoint(codepoint) do
    {:continue, %{state | input: input <> <<codepoint::utf8>>}}
  end

  # Ignore all other keys (control sequences, etc.)
  def handle_key(_key, %EvalState{} = state) do
    {:continue, state}
  end
end
