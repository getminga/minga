defmodule Minga.Mode.SearchPrompt do
  @moduledoc """
  Search prompt mode for project-wide search.

  Entered via `SPC s p` or `SPC /`. The user types a search query that
  is accumulated in the FSM state. On Enter the query is confirmed and
  the editor runs the project search and opens a picker with results.

  ## Key bindings

  | Key         | Action                                    |
  |-------------|-------------------------------------------|
  | `Enter`     | Confirm query, run project search         |
  | `Escape`    | Cancel, return to normal mode             |
  | `Backspace` | Delete last character; if empty → cancel  |
  | Printable   | Append character to query                 |
  """

  @behaviour Minga.Mode

  import Bitwise

  alias Minga.Mode
  alias Minga.Mode.SearchPromptState

  require Minga.Mode

  @escape 27
  @enter 13

  # Enter held with Control, Alt or Command is not bound here, so it does nothing. Without enhanced key reporting a
  # terminal sends Esc then Enter as Alt+Enter when both arrive together, and that must not submit what was dropped.
  @chord_mods 0x0E

  @impl Mode
  @spec handle_key(Mode.key(), SearchPromptState.t()) :: Mode.result()

  def handle_key({@enter, mods}, %SearchPromptState{input: ""})
      when band(mods, @chord_mods) == 0 do
    {:transition, :normal, Mode.initial_state()}
  end

  def handle_key({@enter, mods}, %SearchPromptState{})
      when band(mods, @chord_mods) == 0 do
    {:execute_then_transition, [:confirm_project_search], :normal, Mode.initial_state()}
  end

  def handle_key({@escape, _mods}, %SearchPromptState{}) do
    {:transition, :normal, Mode.initial_state()}
  end

  # Backspace
  def handle_key({cp, _mods}, %SearchPromptState{input: input} = state) when cp in [8, 127] do
    case input do
      "" ->
        {:transition, :normal, Mode.initial_state()}

      _ ->
        new_input = String.slice(input, 0, String.length(input) - 1)
        {:continue, %{state | input: new_input}}
    end
  end

  # Printable characters
  def handle_key({codepoint, 0}, %SearchPromptState{input: input} = state)
      when Mode.is_printable_codepoint(codepoint) do
    {:continue, %{state | input: input <> <<codepoint::utf8>>}}
  end

  # Ignore all other keys
  def handle_key(_key, %SearchPromptState{} = state) do
    {:continue, state}
  end
end
