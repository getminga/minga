defmodule MingaEditor.Effects.TodoSearch.PortProcessTest do
  # Real OS Port processes can trigger erl_child_setup EPIPE races, so this spawns them serially.
  use ExUnit.Case, async: false

  alias Minga.Test.ProcessTreeSignal
  alias MingaEditor.Effects.TodoSearch.Port, as: TodoSearchPort

  @moduletag :heavy
  @moduletag :tmp_dir

  test "crossing the byte ceiling kills the direct child", %{tmp_dir: dir} do
    signal = ProcessTreeSignal.open!(dir)
    command = ProcessTreeSignal.shell_open(signal) <> "; exec yes x"

    assert TodoSearchPort.run("sh", ["-c", command]) ==
             {"command output exceeded 8388608 bytes", 125}

    ProcessTreeSignal.await_closed(signal)
  end
end
