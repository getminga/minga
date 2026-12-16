defmodule Minga.Extension.StderrTeeTest do
  # The tee swaps the VM-wide `:standard_error` registration, so these tests cannot run alongside others.
  use ExUnit.Case, async: false

  alias Minga.Extension.StderrTee

  test "overlapping runs from two processes leave the original :standard_error registered" do
    original = Process.whereis(:standard_error)
    test_pid = self()

    first =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")

        StderrTee.run(capture, fn ->
          send(test_pid, :first_running)

          receive do
            :finish_first -> :ok
          end
        end)
      end)

    assert_receive :first_running

    second =
      Task.async(fn ->
        {:ok, capture} = StringIO.open("")
        StderrTee.run(capture, fn -> send(test_pid, :second_running) end)
      end)

    # The second run waits for the first instead of stacking a tee on top of it.
    refute_receive :second_running, 100

    send(first.pid, :finish_first)
    assert Task.await(first) == :ok
    assert_receive :second_running
    Task.await(second)

    assert Process.whereis(:standard_error) == original
    assert Process.alive?(original)
  end
end
