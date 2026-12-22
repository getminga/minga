defmodule MingaEditor.Effects.ExtensionUpdateCheckTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Test.Call
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.Effects.ExtensionUpdateCheck, as: ExtUpdateCheckEffect
  alias MingaEditor.UI.NotificationCenter

  test "apply surfaces one notification with Update action and logs *Messages* entry" do
    Minga.Events.subscribe(:log_message)

    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    effect = %ExtUpdateCheckEffect{}
    request = Request.new(effect, :extension_update_check, Policy.latest_wins())

    updates = [
      %{
        name: :minga_snippets,
        source_type: :hex,
        old_ref: "0.3.0",
        new_ref: "0.3.1",
        commit_count: 0,
        branch: nil,
        pinned: false
      }
    ]

    outcome = Outcome.completed(request, {:update_available, updates})

    assert ExtUpdateCheckEffect.render?(outcome)

    {updated, ^outcome} = ExtUpdateCheckEffect.apply(state, outcome)

    note = NotificationCenter.find(updated.feedback.notifications, "extensions:update_available")
    assert note != nil
    assert note.dismissable == true
    assert note.level == :info
    assert note.title == "Extension update available"
    assert note.body =~ "minga_snippets"
    assert note.body =~ "0.3.0"
    assert note.body =~ "0.3.1"

    assert [
             %{
               id: "update_extensions",
               label: "Update",
               dispatch: {:command, {:apply_extension_updates, ^updates}}
             }
           ] = note.actions

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      text: "Extension updates available: minga_snippets (0.3.0 -> 0.3.1)",
                      level: :info
                    }}
  end

  test "apply on check failure shows no notification and logs to *Messages*" do
    Minga.Events.subscribe(:log_message)

    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    effect = %ExtUpdateCheckEffect{}
    request = Request.new(effect, :extension_update_check, Policy.latest_wins())
    outcome = Outcome.completed(request, {:error, [{:minga_snippets, "network timeout"}]})

    refute ExtUpdateCheckEffect.render?(outcome)
    assert {^state, ^outcome} = ExtUpdateCheckEffect.apply(state, outcome)

    assert NotificationCenter.find(state.feedback.notifications, "extensions:update_available") ==
             nil

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      text: "Extension update check failed: minga_snippets: network timeout"
                    }}
  end

  test "schedule is a no-op in test/headless editor environments" do
    ctx = start_editor("hello")
    state = Call.state(ctx.editor)

    assert ExtUpdateCheckEffect.schedule(state) == state
  end
end
