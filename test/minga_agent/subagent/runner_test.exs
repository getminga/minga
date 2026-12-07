defmodule MingaAgent.Subagent.RunnerTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.Runner

  # A stand-in child session: it admits every prompt as a new turn and has no messages.
  defp fake_child do
    spawn_link(fn -> answer_calls() end)
  end

  defp answer_calls do
    receive do
      {:"$gen_call", from, {:send_prompt, _prompt}} -> GenServer.reply(from, :ok)
      {:"$gen_call", from, _request} -> GenServer.reply(from, [])
    end

    answer_calls()
  end

  defp awaiting(child) do
    %{
      parent: self(),
      id: "agent-1",
      agent: :task,
      task: "work",
      first_prompt: "work",
      manager: :no_session_manager,
      child: child,
      session_id: "session-1",
      phase: {:awaiting, 0, true},
      stop_target: nil,
      last_error: nil
    }
  end

  test "a message that reaches a child just gone idle becomes the request, and only its turn settles it" do
    child = fake_child()

    {:noreply, state} = Runner.handle_cast({:steer, "also check x"}, awaiting(child))
    # The idle event of the turn that ended before the message arrived.
    {:noreply, state} = Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)
    refute_received {:child_agent_event, "agent-1", _runner, {:settled, _outcome, _text}}

    {:noreply, state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, state)

    {:noreply, _state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)

    assert_received {:child_agent_event, "agent-1", _runner, {:settled, :completed, _text}}
  end

  test "a message for a child that went idle and whose runner has settled goes back to the parent" do
    state = %{awaiting(fake_child()) | phase: :idle}
    {:noreply, _state} = Runner.handle_cast({:steer, "also check x"}, state)
    assert_received {:child_agent_event, "agent-1", _runner, {:steer_missed, "also check x"}}
  end
end
