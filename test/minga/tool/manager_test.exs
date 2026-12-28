defmodule Minga.Tool.ManagerTest do
  use ExUnit.Case, async: false

  alias Minga.Events
  alias Minga.Tool.{Installation, Manager}
  alias Minga.Tool.Installer.Stub

  @moduletag timeout: 60_000
  # Exercises the singleton Manager and async install tasks.
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  setup do
    Stub.reset()

    # Subscribe to install events so we can await completion without sleeping
    subscribe_install_events()

    # Clean up any tools installed by previous tests.
    # The Manager is a singleton with a global ETS table.
    for inst <- Manager.all_installed() do
      Manager.uninstall(inst.name)
    end

    :ok
  end

  # Subscribe to install events so await_install/1 can receive them.
  # Must be called BEFORE Manager.install so we don't miss the event.
  defp subscribe_install_events do
    Events.subscribe(:tool_install_complete)
    Events.subscribe(:tool_install_failed)
  end

  # Waits for the Manager's async install task to finish by receiving
  # the completion or failure event. No sleeping, no polling.
  defp await_install(tool_name) do
    receive do
      {:minga_event, :tool_install_complete, %{name: ^tool_name}} -> :ok
      {:minga_event, :tool_install_failed, %{name: ^tool_name}} -> :ok
    after
      wait_timeout() -> flunk("Install of #{tool_name} timed out")
    end
  end

  describe "installed?/1" do
    test "returns false for tools not installed" do
      refute Manager.installed?(:pyright)
    end
  end

  describe "all_installed/0" do
    test "returns empty list when nothing is installed" do
      assert Manager.all_installed() == []
    end
  end

  describe "install/1" do
    test "returns error for unknown tool" do
      assert {:error, :unknown_tool} = Manager.install(:nonexistent_xyz)
    end

    test "installs a known tool and records it" do
      Stub.set_install_result({:ok, "1.1.400"})

      assert :ok = Manager.install(:pyright)
      await_install(:pyright)

      # Verify installed
      assert Manager.installed?(:pyright)
      inst = Manager.get_installation(:pyright)
      assert %Installation{name: :pyright, version: "1.1.400", method: :npm} = inst
    end

    test "returns error when already installed" do
      Stub.set_install_result({:ok, "1.0.0"})
      assert :ok = Manager.install(:prettier)
      await_install(:prettier)

      assert {:error, :already_installed} = Manager.install(:prettier)
    end

    test "returns error when already installing" do
      gate_ref = Stub.block_next_install()
      assert :ok = Manager.install(:black)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      assert {:error, :already_installing} = Manager.install(:black)

      Stub.release_install(install_pid, gate_ref)
      await_install(:black)
    end

    test "handles install failure gracefully" do
      Stub.set_install_result({:error, "simulated failure"})

      assert :ok = Manager.install(:gopls)
      await_install(:gopls)

      # Should not be recorded as installed
      refute Manager.installed?(:gopls)
    end

    test "retains bounded install output capped at 200 lines and ignores late progress after finish" do
      Events.subscribe(:tool_install_progress)
      Stub.set_install_result({:error, "checksum mismatch"})
      gate_ref = Stub.block_next_install()
      assert :ok = Manager.install(:gopls)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :gopls}

      {:ok, initial} = Manager.install_output(:gopls)
      {_owner, attempt} = initial.run
      pid = Process.whereis(Manager)

      # Send more than 200 progress messages while installing and verify the cap + event {run, seq}.
      for i <- 1..225 do
        send(pid, {:tool_install_progress, :gopls, attempt, :downloading, "line #{i}"})
      end

      {:ok, capped} = Manager.install_output(:gopls)
      assert length(capped.lines) == Manager.max_output_lines()
      assert List.last(capped.lines) == "line 225"
      refute "line 1" in capped.lines
      assert capped.seq == initial.seq + 225

      assert_receive {:minga_event, :tool_install_progress,
                      %{name: :gopls, run: {_, ^attempt}, seq: seq, stage: :downloading}}

      assert seq == initial.seq + 1

      Stub.release_install(install_pid, gate_ref)
      await_install(:gopls)

      {:ok, failed} = Manager.install_output(:gopls)
      assert failed.failed?
      assert failed.stage == :failed
      assert failed.reason == "checksum mismatch"

      # A late progress message after finish cannot revert stage or message.
      send(pid, {:tool_install_progress, :gopls, attempt, :downloading, "late line"})
      {:ok, after_late} = Manager.install_output(:gopls)
      assert after_late.stage == :failed
      assert after_late.seq == failed.seq
      refute "late line" in after_late.lines
    end

    test "records install in stub history" do
      Stub.set_install_result({:ok, "1.0.0"})
      Manager.install(:stylua)
      await_install(:stylua)

      assert :stylua in Stub.installs()
    end
  end

  describe "uninstall/1" do
    test "returns error for unknown tool" do
      assert {:error, :unknown_tool} = Manager.uninstall(:nonexistent_xyz)
    end

    test "returns error when uninstalling a tool that is currently installing" do
      gate_ref = Stub.block_next_install()
      assert :ok = Manager.install(:black)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      assert {:error, :installing} = Manager.uninstall(:black)

      Stub.release_install(install_pid, gate_ref)
      await_install(:black)
    end

    test "uninstalls an installed tool" do
      Stub.set_install_result({:ok, "1.0.0"})
      Manager.install(:zls)
      await_install(:zls)
      assert Manager.installed?(:zls)

      assert :ok = Manager.uninstall(:zls)
      refute Manager.installed?(:zls)
    end
  end

  describe "tool_status_list/0" do
    test "returns statuses for all known recipes" do
      statuses = Manager.tool_status_list()
      assert Enum.count(statuses) >= 12

      # All should have recipe and status
      for s <- statuses do
        assert %{recipe: %Minga.Tool.Recipe{}, status: status} = s
        assert status in [:installed, :installing, :not_installed, :update_available, :failed]
      end
    end

    test "shows installed tools as :installed" do
      Stub.set_install_result({:ok, "1.0.0"})
      Manager.install(:clangd)
      await_install(:clangd)

      statuses = Manager.tool_status_list()
      clangd = Enum.find(statuses, fn s -> s.recipe.name == :clangd end)
      assert clangd.status == :installed
      assert clangd.installed_version == "1.0.0"
    end

    test "groups pending and failed tools first, then installed and available tools" do
      Stub.set_install_result({:ok, "1.0.0"})
      assert :ok = Manager.install(:zls)
      await_install(:zls)

      Stub.set_install_result({:error, "simulated failure"})
      assert :ok = Manager.install(:gopls)
      await_install(:gopls)

      Stub.set_install_result({:ok, "1.0.0"})
      gate_ref = Stub.block_next_install()
      assert :ok = Manager.install(:black)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      rows =
        try do
          Manager.tool_status_list()
        after
          Stub.release_install(install_pid, gate_ref)
        end

      await_install(:black)

      statuses =
        for %{recipe: %{name: name}, status: status} <- rows,
            name in [:black, :gopls, :zls, :clangd],
            do: {name, status}

      assert statuses == [
               black: :installing,
               gopls: :failed,
               zls: :installed,
               clangd: :not_installed
             ]
    end
  end

  describe "version/1 and single-writer protection" do
    test "table is protected and exposes a fresh epoch on restart" do
      id = System.unique_integer([:positive])
      name = :"tool_mgr_ver_#{id}"
      table = :"tool_mgr_tbl_#{id}"
      dir = Path.join(System.tmp_dir!(), "minga_tool_ver_#{id}")
      on_exit(fn -> File.rm_rf(dir) end)

      {:ok, first} = Manager.start_link(name: name, table: table, tools_dir: dir)
      assert :ets.info(table, :protection) == :protected
      assert_raise ArgumentError, fn -> :ets.insert(table, {:rogue, :write}) end
      assert {epoch1, 1} = Manager.version(table)
      assert is_integer(epoch1) and epoch1 > 0

      ref = Process.monitor(first)
      GenServer.stop(first)
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}

      {:ok, second} = Manager.start_link(name: name, table: table, tools_dir: dir)
      on_exit(fn -> if Process.alive?(second), do: GenServer.stop(second) end)

      assert {epoch2, 1} = Manager.version(table)
      assert is_integer(epoch2) and epoch2 > 0
      assert epoch2 != epoch1
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
