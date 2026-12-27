defmodule MingaAgent.Session.LiveEffectsTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EffectAdmission
  alias MingaAgent.Session.LiveEffects

  test "losing a claimed owner leaves that file unconfirmed, not unwritten" do
    test = self()

    owner =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:claim, admission} ->
               :ok = EffectAdmission.claim(admission)
               send(test, {:claimed, self()})
           end

           receive do
             :lose_owner -> :ok
           end
         end}
      )

    admission = EffectAdmission.new(self(), "call", owner, {:file, "effect.txt"})
    send(owner, {:claim, admission})
    assert_receive {:claimed, ^owner}

    effects =
      %LiveEffects{}
      |> LiveEffects.plan(["effect.txt", "later.txt"])
      |> LiveEffects.open(admission)
      |> LiveEffects.seal()

    send(owner, :lose_owner)
    settled = LiveEffects.settle_claimed(effects)

    assert LiveEffects.status(settled) == :indeterminate

    assert LiveEffects.file_report(settled) ==
             "Written: none\n  Not written: later.txt\n  Unconfirmed files: effect.txt"
  end
end
