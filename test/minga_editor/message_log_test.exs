defmodule MingaEditor.MessageLogTest do
  use ExUnit.Case, async: true

  alias Minga.Events.LogMessageEvent
  alias Minga.Log.LocalTime
  alias MingaEditor.MessageLog
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State
  alias MingaEditor.UI.Panel.MessageStore

  describe "backfill/3" do
    test "adds history entries oldest first with their own level, subsystem and time" do
      logged_at = ~U[2026-12-01 08:15:42Z]

      state =
        MessageLog.backfill(
          base_state(),
          [
            event(1, "[warning] Extension :broken failed to start", :warning, logged_at),
            event(2, "[editor/info] Editor started", :info, ~U[2026-12-01 08:15:43Z], :editor)
          ],
          100
        )

      assert [warning, info] = rows(state)

      assert %{
               text: "Extension :broken failed to start",
               level: 2,
               ts_secs: ts_secs
             } = warning

      assert ts_secs == LocalTime.seconds_of_day(logged_at)
      assert %{text: "Editor started", level: 1, subsystem: 0} = info
    end

    test "shows a message broadcast during the handover once" do
      handover = event(12, "[warning] during handover", :warning)

      state =
        base_state()
        |> MessageLog.backfill([event(5, "[info] before", :info), handover], 10)
        |> MessageLog.receive_event(handover)
        |> MessageLog.receive_event(event(13, "[info] after", :info))

      assert Enum.map(rows(state), & &1.text) == ["before", "during handover", "after"]
      assert state.render.message_store.awaited == %{}
    end

    test "skips history entries this editor recorded itself" do
      state =
        MessageLog.backfill(
          base_state(),
          [
            %{event(1, "[info] mine", :info) | stored_by: self()},
            event(2, "[info] theirs", :info)
          ],
          0
        )

      assert Enum.map(rows(state), & &1.text) == ["theirs"]
    end
  end

  defp event(id, text, level, occurred_at \\ ~U[2026-12-01 08:00:00Z], subsystem \\ nil) do
    %LogMessageEvent{
      id: id,
      text: text,
      level: level,
      occurred_at: occurred_at,
      subsystem: subsystem
    }
  end

  defp base_state, do: %State{workspace: %SessionState{}}

  defp rows(state) do
    store = state.render.message_store

    for id <- 1..(store.next_id - 1)//1,
        {:value, row} <- [MessageStore.row(store, id)],
        do: row
  end
end
