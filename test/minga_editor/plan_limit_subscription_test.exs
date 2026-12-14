defmodule MingaEditor.PlanLimitSubscriptionTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  test "the Editor listens for route status changes so the plan segment updates without polling" do
    ctx = start_editor("hello")

    assert ctx.editor in Minga.Events.subscribers(
             :inference_route_status_changed,
             ctx.events_registry
           )
  end

  test "the Editor listens for updated model discovery snapshots" do
    ctx = start_editor("hello")

    assert ctx.editor in Minga.Events.subscribers(
             :agent_model_discovery_changed,
             ctx.events_registry
           )
  end
end
