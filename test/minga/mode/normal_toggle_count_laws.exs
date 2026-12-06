defmodule Minga.Mode.NormalToggleCountLaws do
  # Lynx runs Lake to check the translated production handler.
  use ExUnit.Case, async: false
  @moduletag timeout: 120_000
  use Lynx.Case

  alias Minga.Mode.Normal
  alias Minga.Mode.State

  laws "a count belongs to one case edit rather than repeated dispatch" do
    cutoff(Access)
    cutoff(Enum)
    cutoff(&Minga.Keymap.Bindings.format_key/1)

    law(
      counted_toggle(count),
      requires: is_integer(count) and count > 0,
      expects:
        match?(
          {:execute, {:toggle_case, ^count}, %State{count: nil}},
          Normal.handle_key({?~, 0}, %State{count: count})
        ),
      proof: ~LEAN"""
      cases count <;>
        simp [«counted_toggle:requires/1», Erlang.erlang.«is_integer/1»,
          Lynx.Except.andAlso, Lynx.Term.true, Lynx.Term.false] at requires
      case integer n =>
        change Lynx.Except.guard
          (Erlang.erlang.«=:=/2» (.integer n) (.integer n))
          (fun _ => pure Lynx.Term.true) (fun _ => pure Lynx.Term.false) = _
        simp [Erlang.erlang.«=:=/2»]
      """
    )
  end
end
