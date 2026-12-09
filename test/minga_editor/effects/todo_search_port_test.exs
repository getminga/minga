defmodule MingaEditor.Effects.TodoSearch.PortTest do
  use ExUnit.Case, async: true

  alias Minga.Test.FakeCommand
  alias MingaEditor.Effects.TodoSearch.Port, as: TodoSearchPort

  # The command never starts: a fake backend reports only what each test sends it.
  # `TodoSearch.PortProcessTest` proves the real child dies.
  defp run(events) do
    id = make_ref()
    FakeCommand.script(id, events)

    {TodoSearchPort.run("sh", ["-c", "search"], 5_000, command_backend: FakeCommand.backend(id)),
     id}
  end

  test "a command that exits returns its output and status" do
    assert {{"one\ntwo\n", 1}, id} = run([{:data, "one\n"}, {:data, "two\n"}, {:exit_status, 1}])
    assert_received {:fake_command, ^id, :started, %{opts: opts}}
    assert opts[:stderr_to_stdout] == true
    refute_received {:fake_command, ^id, :stopped}
  end

  test "at the command deadline the child is stopped and the search reports a timeout" do
    assert {{"command timed out", 124}, id} = run([{:data, "partial\n"}, :timeout])
    assert_received {:fake_command, ^id, :stopped}
  end

  test "output past the total byte ceiling stops the child, while output at the ceiling does not" do
    ceiling = 8 * 1_024 * 1_024
    at_ceiling = :binary.copy("x", ceiling)

    assert {{^at_ceiling, 0}, id} = run([{:data, at_ceiling}, {:exit_status, 0}])
    refute_received {:fake_command, ^id, :stopped}

    assert {{"command output exceeded 8388608 bytes", 125}, id} =
             run([{:data, at_ceiling}, {:data, "x"}, {:exit_status, 0}])

    assert_received {:fake_command, ^id, :stopped}
  end
end
