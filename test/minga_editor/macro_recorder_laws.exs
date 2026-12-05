defmodule MingaEditor.MacroRecorderLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.MacroRecorder

  @moduletag timeout: 120_000

  laws "a failed inner macro stops its caller but not the next independent replay" do
    law(
      nested_miss(register, recorded, macros),
      expects:
        unwind_after_miss(register, recorded, macros) ===
          {true, false, false, {:recording, register, recorded}, macros},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp unwind_after_miss(register, recorded, macros) do
    recording = %MacroRecorder{phase: {:recording, register, recorded}, registers: macros}

    outer =
      recording
      |> MacroRecorder.start_replay()
      |> MacroRecorder.start_replay()
      |> MacroRecorder.abort_replay()
      |> MacroRecorder.stop_replay()

    resumed = MacroRecorder.stop_replay(outer)
    next = MacroRecorder.start_replay(resumed)

    {MacroRecorder.replay_aborted?(outer), MacroRecorder.replay_aborted?(resumed),
     MacroRecorder.replay_aborted?(next), resumed.phase, resumed.registers}
  end
end
