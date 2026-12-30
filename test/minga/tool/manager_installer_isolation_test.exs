defmodule Minga.Tool.ManagerInstallerIsolationTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Tool.{Installation, Manager}
  alias Minga.Tool.Installer.Stub

  @tag :tmp_dir
  test "one manager can finish an install while another holds the same recipe at its own gate", %{
    tmp_dir: dir
  } do
    {first_manager, first_table, first_installer} = start_manager(dir, :first)
    {second_manager, second_table, second_installer} = start_manager(dir, :second)

    assert :ok = Stub.set_install_result(first_installer, {:ok, "1.2.0"})
    assert :ok = Stub.set_install_result(second_installer, {:ok, "2.3.0"})
    first_gate = Stub.block_next_install(first_installer)
    second_gate = Stub.block_next_install(second_installer)

    assert :ok = Manager.install(:prettier, first_manager)
    assert_receive {:install_blocked, ^first_gate, first_worker, :prettier}
    assert :ok = Manager.install(:prettier, second_manager)
    assert_receive {:install_blocked, ^second_gate, second_worker, :prettier}

    Stub.release_install(second_worker, second_gate)
    assert_receive {:minga_event, :tool_install_complete, %{name: :prettier, version: "2.3.0"}}
    assert %Installation{version: "2.3.0"} = Manager.get_installation(:prettier, second_table)
    refute Manager.installed?(:prettier, first_table)

    Stub.release_install(first_worker, first_gate)
    assert_receive {:minga_event, :tool_install_complete, %{name: :prettier, version: "1.2.0"}}
    assert %Installation{version: "1.2.0"} = Manager.get_installation(:prettier, first_table)
  end

  defp start_manager(dir, suffix) do
    unique = System.unique_integer([:positive, :monotonic])
    name = :"installer_isolation_manager_#{unique}"
    table = :"installer_isolation_tools_#{unique}"
    events = :"installer_isolation_events_#{unique}"
    installer = Stub.new()

    start_supervised!({Events, name: events}, id: {Events, suffix})
    :ok = Events.subscribe(:tool_install_complete, registry: events)

    manager =
      start_supervised!(
        {Manager,
         name: name,
         table: table,
         tools_dir: Path.join(dir, Atom.to_string(suffix)),
         events_registry: events,
         installer: {Stub, installer}},
        id: {Manager, suffix}
      )

    {manager, table, installer}
  end
end
