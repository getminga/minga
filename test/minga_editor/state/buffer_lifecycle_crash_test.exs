defmodule MingaEditor.State.BufferLifecycleCrashTest do
  @moduledoc "The crash a monitored buffer announces is held until the buffer is retired, and used once."

  use ExUnit.Case, async: true

  alias Minga.Events.BufferCrashedEvent
  alias MingaEditor.State.BufferLifecycle

  defp crash(pid),
    do: %BufferCrashedEvent{
      buffer: pid,
      path: "/project/notes.txt",
      swap_path: "/swap/notes.swap"
    }

  defp monitored(pid), do: BufferLifecycle.record_monitor(%BufferLifecycle{}, pid, make_ref())

  test "a monitored buffer's crash is taken once" do
    pid = self()
    lifecycle = pid |> monitored() |> BufferLifecycle.record_crash(crash(pid))

    assert {{:first, %BufferCrashedEvent{swap_path: "/swap/notes.swap"}}, lifecycle} =
             BufferLifecycle.take_crash(lifecycle, pid)

    assert {nil, ^lifecycle} = BufferLifecycle.take_crash(lifecycle, pid)
  end

  test "a crash from a buffer this editor does not monitor is ignored" do
    lifecycle = BufferLifecycle.record_crash(%BufferLifecycle{}, crash(self()))

    assert lifecycle == %BufferLifecycle{}
    assert {nil, _lifecycle} = BufferLifecycle.take_crash(lifecycle, self())
  end

  test "a buffer that stops without announcing a crash has none" do
    assert {nil, _lifecycle} = BufferLifecycle.take_crash(monitored(self()), self())
  end

  test "a buffer that crash recovery reopened announces a repeated crash" do
    pid = self()

    lifecycle =
      pid
      |> monitored()
      |> BufferLifecycle.mark_crash_recovered(pid)
      |> BufferLifecycle.record_crash(crash(pid))

    assert {{:repeated, %BufferCrashedEvent{buffer: ^pid}}, _lifecycle} =
             BufferLifecycle.take_crash(lifecycle, pid)
  end

  test "retiring the monitor forgets an untaken crash and the recovery mark" do
    pid = self()

    lifecycle =
      pid
      |> monitored()
      |> BufferLifecycle.mark_crash_recovered(pid)
      |> BufferLifecycle.record_crash(crash(pid))
      |> BufferLifecycle.retire_monitor(pid)

    assert lifecycle == %BufferLifecycle{}
  end

  test "recent_cursors keeps only the max_recent_cursors most recently recorded paths" do
    cap = BufferLifecycle.max_recent_cursors()

    lifecycle =
      Enum.reduce(1..(cap + 10), %BufferLifecycle{}, fn i, acc ->
        BufferLifecycle.record_cursor(acc, "/proj/file_#{i}.ex", i)
      end)

    assert map_size(lifecycle.recent_cursors) == cap
    refute Map.has_key?(lifecycle.recent_cursors, "/proj/file_1.ex")
    refute Map.has_key?(lifecycle.recent_cursors, "/proj/file_10.ex")
    assert Map.get(lifecycle.recent_cursors, "/proj/file_11.ex") == 11
    assert Map.get(lifecycle.recent_cursors, "/proj/file_#{cap + 10}.ex") == cap + 10

    # Re-recording an existing entry refreshes its recency so the next insertion evicts file_12 instead.
    refreshed =
      lifecycle
      |> BufferLifecycle.record_cursor("/proj/file_11.ex", 99)
      |> BufferLifecycle.record_cursor("/proj/file_#{cap + 11}.ex", 1)

    assert map_size(refreshed.recent_cursors) == cap
    assert Map.get(refreshed.recent_cursors, "/proj/file_11.ex") == 99
    refute Map.has_key?(refreshed.recent_cursors, "/proj/file_12.ex")
  end
end
