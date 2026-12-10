defmodule MingaEditor.Commands.TestingTest do
  # async: false - the test runner's output buffer is the global "*test*" CommandOutput.
  use Minga.Test.EditorCase, async: false

  @moduletag :heavy

  alias Minga.CommandOutput
  alias Minga.Events
  alias Minga.Test.Call

  setup do
    on_exit(fn -> _ = CommandOutput.kill("*test*") end)
    :ok
  end

  test "a finished test run leaves no notification behind" do
    ctx = start_editor("hello")
    Events.subscribe(:command_done, registry: ctx.events_registry)

    Call.replace_state(ctx.editor, fn state ->
      session = MingaEditor.State.Session.remember_test_command(state.session, {"echo done", "."})
      MingaEditor.Commands.Testing.test_rerun(%{state | session: session})
    end)

    assert_receive {:minga_event, :command_done,
                    %Events.CommandDoneEvent{name: "*test*", exit_code: 0}},
                   5_000

    assert editor_state(ctx).feedback.notifications.items == []
  end
end
