defmodule MingaEditor.Agent.QueuedInputEditTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Test.Call
  alias MingaEditor.Agent.QueuedInputEdit
  alias MingaEditor.EffectScheduler

  test "a second Edit while the exact input loads does not schedule another read" do
    ctx = start_editor("scratch")
    owner = self()
    origin = {1, self(), "conversation"}

    request = fn identity, :read ->
      send(owner, {:reading, identity, self()})

      receive do
        :finish_read -> {:ok, "original input"}
      end
    end

    %{effect_scheduler: scheduler} =
      Call.replace_state(ctx.editor, &QueuedInputEdit.open(&1, origin, {1, 1}, request))

    assert_receive {:reading, {1, 1}, worker}

    Call.replace_state(ctx.editor, &QueuedInputEdit.open(&1, origin, {2, 1}, request))
    assert notice_message(ctx) == "A queued input is already loading."
    assert %{admitted: 1, running: 1} = EffectScheduler.stats(scheduler)

    send(worker, :finish_read)
  end
end
