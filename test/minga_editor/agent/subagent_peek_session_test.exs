defmodule MingaEditor.Agent.SubagentPeekSessionTest do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers

  alias MingaAgent.Session.Transcript.{Cursor, Entry, Snapshot}
  alias MingaAgent.TranscriptEntry
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.SubagentPeekSession, as: PeekSession
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.State

  test "the first child snapshot cannot rewind a writable event or change the parent transcript" do
    cursor = Cursor.new(make_ref(), 0, 1)
    entry = Entry.new(TranscriptEntry.new(1, {:user, "child-only brief"}), 0, 1)

    snapshot =
      Snapshot.new(cursor, [entry], MapSet.new(), TurnUsage.new(), DateTime.utc_now(), 2, 1)

    responder =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, {:editor_transcript, :snapshot}} ->
               GenServer.reply(from, {nil, {:replace, :changed, snapshot, nil}})
           end
         end}
      )

    state = live(responder)
    parent_transcript = state.workspace.agent_ui.panel.transcript
    state = PeekSession.refresh(state, responder)

    assert_receive {_, {nil, {:replace, :changed, ^snapshot, nil}}} = response
    assert {:handled, state} = PeekSession.response(state, response)
    projection = state.agent_connection.peek_session.transcript

    assert Enum.any?(TranscriptProjection.presentation_entries(projection), fn
             {_key, {:annotated, item, _details}} -> elem(item, 1) == {:user, "child-only brief"}
             {_key, item} -> elem(item, 1) == {:user, "child-only brief"}
           end)

    assert state.workspace.agent_ui.panel.transcript == parent_transcript
  end

  test "a stopped child retires the reader and its late reply is ignored" do
    child = spawn_link(fn -> receive do: (:stop -> :ok) end)
    state = child |> live() |> PeekSession.refresh(child)
    assert {_request, false} = state.agent_connection.peek_session.read

    stopped = PeekSession.session_stopped(state, child)
    assert {:unavailable, :subagent_stopped} = stopped.agent_connection.peek_session.link
    assert stopped.agent_connection.peek_session.read == nil
    assert PeekSession.refresh(stopped, child) == stopped
    assert PeekSession.session_stopped(state, self()) == state
  end

  test "node_disconnected marks remote peek unavailable without clearing its transcript" do
    child = spawn_link(fn -> receive do: (:stop -> :ok) end)
    cursor = Cursor.new(make_ref(), 0, 1)
    entry = Entry.new(TranscriptEntry.new(1, {:user, "remote brief"}), 0, 1)

    snapshot =
      Snapshot.new(cursor, [entry], MapSet.new(), TurnUsage.new(), DateTime.utc_now(), 2, 1)

    responder =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, {:editor_transcript, :snapshot}} ->
               GenServer.reply(from, {nil, {:replace, :changed, snapshot, nil}})
           end
         end}
      )

    state = responder |> live() |> PeekSession.refresh(responder)
    assert_receive {_, {nil, {:replace, :changed, ^snapshot, nil}}} = response
    assert {:handled, state} = PeekSession.response(state, response)

    # Simulate a local-node disconnect check with node_disconnected(state, Node.self())
    disconnected = PeekSession.node_disconnected(state, node())

    assert {:unavailable, :subagent_disconnected} =
             disconnected.agent_connection.peek_session.link

    assert disconnected.agent_connection.peek_session.transcript ==
             state.agent_connection.peek_session.transcript

    unchanged = live(child)
    assert PeekSession.node_disconnected(unchanged, :other@host) == unchanged
  end

  defp live(pid) do
    peek = %PeekSession{
      identity: {"parent", "child-1"},
      link: {:live, pid},
      transcript: TranscriptProjection.new()
    }

    State.install_subagent_peek_session(base_state(), peek)
  end
end
