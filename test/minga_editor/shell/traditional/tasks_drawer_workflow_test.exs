defmodule MingaEditor.Shell.Traditional.TasksDrawerWorkflowTest do
  use ExUnit.Case, async: true

  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.{NoticeWorkflow, TasksDrawerWorkflow}
  alias MingaEditor.State

  test "confirming stop for a background task reports when its turn could not be stopped" do
    session_id = "background-session"
    target = {session_id, "background-request"}

    session =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, {:stop_turn, ^target}} ->
               GenServer.reply(from, {:error, :stop_unconfirmed})
           end
         end}
      )

    opened =
      TestHelpers.base_state(buffer: nil)
      |> State.follow_agent_task(session, 0, title: "Background task", session_id: session_id)
      |> State.observe_agent_task_event(session, {:stop_target_changed, target}, 1)
      |> TasksDrawerWorkflow.open()

    assert %{rows: [%{id: row}]} = TasksDrawerBuilder.build_for_editor(opened, true)
    prompted = TasksDrawerWorkflow.click(opened, row, "x")

    assert %{prompt: prompt, key_offer: offer} =
             TasksDrawerBuilder.build_for_editor(prompted, true)

    assert prompt =~ "Stop “Background task”?"

    updated = TasksDrawerWorkflow.run(prompted, :tasks_approve, {offer, true})

    assert NoticeWorkflow.message(updated) ==
             "Could not confirm the turn stopped. Review any unfinished tools before starting a new conversation."

    assert %{prompt: ""} = TasksDrawerBuilder.build_for_editor(updated, true)
  end
end
