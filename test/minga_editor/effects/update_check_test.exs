defmodule MingaEditor.Effects.UpdateCheckTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Test.Call
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Effects.UpdateCheck, as: UpdateCheckEffect
  alias MingaEditor.UI.NotificationCenter

  test "apply surfaces a dismissible notification and logs one *Messages* entry when an update is available" do
    Minga.Events.subscribe(:log_message)

    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    effect = %UpdateCheckEffect{current_version: "0.1.0-dev.10", backend: :tui}
    request = Request.new(effect, :release_update_check, Policy.latest_wins())

    info = %{
      current_version: "0.1.0-dev.10",
      latest_version: "0.1.0",
      upgrade_command: "brew upgrade minga"
    }

    outcome = Outcome.completed(request, {:update_available, info})

    assert UpdateCheckEffect.render?(outcome)

    {updated, ^outcome} = UpdateCheckEffect.apply(state, outcome)

    note = NotificationCenter.find(updated.feedback.notifications, "minga:update_available")
    assert note != nil
    assert note.dismissable == true
    assert note.level == :info
    assert note.title == "Minga 0.1.0 available"
    assert note.body == "Run: brew upgrade minga"

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      text: "Minga 0.1.0 is available" <> _rest = message,
                      level: :info
                    }}

    assert message =~ "0.1.0-dev.10"
    assert message =~ "brew upgrade minga"
  end

  test "apply leaves state unchanged and skips render when no update is available" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    effect = %UpdateCheckEffect{current_version: "0.1.0", backend: :tui}
    request = Request.new(effect, :release_update_check, Policy.latest_wins())
    outcome = Outcome.completed(request, :no_update)

    refute UpdateCheckEffect.render?(outcome)
    assert {^state, ^outcome} = UpdateCheckEffect.apply(state, outcome)
    assert NotificationCenter.find(state.feedback.notifications, "minga:update_available") == nil
  end

  test "schedule is a no-op in test/headless editor environments" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    assert UpdateCheckEffect.schedule(state) == state

    assert UpdateCheckEffect.schedule(%{state | effect_scheduler: nil}) == %{
             state
             | effect_scheduler: nil
           }
  end
end
