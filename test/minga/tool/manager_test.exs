defmodule Minga.Tool.ManagerTest do
  # Successful installs for some methods invoke the real `find` command.
  use ExUnit.Case, async: false

  alias Minga.Events
  alias Minga.Tool.{Installation, Manager}
  alias Minga.Tool.Installer.Stub

  @moduletag :tmp_dir
  @moduletag timeout: 60_000
  # Excluded from test.llm; runs in test.heavy and full suite.
  @moduletag :heavy

  setup %{tmp_dir: tmp_dir} do
    id = System.unique_integer([:positive])
    table = :"tool_manager_table_#{id}"
    events = :"tool_manager_events_#{id}"
    stub = Stub.new()

    start_supervised!({Events, name: events})
    Events.subscribe(:tool_install_complete, events)
    Events.subscribe(:tool_install_failed, events)

    manager_opts = [
      name: :"tool_manager_#{id}",
      table: table,
      tools_dir: tmp_dir,
      events_registry: events,
      installer: {Stub, stub}
    ]

    manager = start_supervised!({Manager, manager_opts})
    %{manager: manager, manager_opts: manager_opts, table: table, events: events, stub: stub}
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
    test "returns false for tools not installed", ctx do
      refute Manager.installed?(:pyright, ctx.table)
    end
  end

  describe "all_installed/0" do
    test "returns empty list when nothing is installed", ctx do
      assert Manager.all_installed(ctx.table) == []
    end
  end

  describe "install/1" do
    test "returns error for unknown tool", ctx do
      assert {:error, :unknown_tool} = Manager.install(:nonexistent_xyz, ctx.manager)
    end

    test "installs a known tool and records it", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.1.400"})

      assert :ok = Manager.install(:pyright, ctx.manager)
      await_install(:pyright)

      # Verify installed
      assert Manager.installed?(:pyright, ctx.table)
      inst = Manager.get_installation(:pyright, ctx.table)
      assert %Installation{name: :pyright, version: "1.1.400", method: :npm} = inst
    end

    test "returns error when already installed", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      assert :ok = Manager.install(:prettier, ctx.manager)
      await_install(:prettier)

      assert {:error, :already_installed} = Manager.install(:prettier, ctx.manager)
    end

    test "returns error when already installing", ctx do
      gate_ref = Stub.block_next_install(ctx.stub)
      assert :ok = Manager.install(:black, ctx.manager)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      assert {:error, :already_installing} = Manager.install(:black, ctx.manager)

      Stub.release_install(install_pid, gate_ref)
      await_install(:black)
    end

    test "handles install failure gracefully", ctx do
      Stub.set_install_result(ctx.stub, {:error, "simulated failure"})

      assert :ok = Manager.install(:gopls, ctx.manager)
      await_install(:gopls)

      # Should not be recorded as installed
      refute Manager.installed?(:gopls, ctx.table)
    end

    test "retains bounded install output capped at 200 lines and ignores late progress after finish",
         ctx do
      Events.subscribe(:tool_install_progress, ctx.events)
      Stub.set_install_result(ctx.stub, {:error, "checksum mismatch"})
      gate_ref = Stub.block_next_install(ctx.stub)
      assert :ok = Manager.install(:gopls, ctx.manager)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :gopls}
      assert_receive {:minga_event, :tool_install_progress, %{name: :gopls, stage: :installing}}

      {:ok, initial} = Manager.install_output(:gopls, ctx.manager)
      {_owner, attempt} = initial.run

      # Send more than 200 progress messages while installing and verify the cap + event {run, seq}.
      for i <- 1..225 do
        send(ctx.manager, {:tool_install_progress, :gopls, attempt, :downloading, "line #{i}"})
      end

      {:ok, capped} = Manager.install_output(:gopls, ctx.manager)
      assert length(capped.lines) == Manager.max_output_lines()
      assert List.last(capped.lines) == "line 225"
      refute "line 1" in capped.lines
      assert capped.seq == initial.seq + 225

      assert_receive {:minga_event, :tool_install_progress,
                      %{name: :gopls, run: {_, ^attempt}, seq: seq, stage: :downloading}}

      assert seq == initial.seq + 1

      Stub.release_install(install_pid, gate_ref)
      await_install(:gopls)

      {:ok, failed} = Manager.install_output(:gopls, ctx.manager)
      assert failed.failed?
      assert failed.stage == :failed
      assert failed.reason == "checksum mismatch"

      # A late progress message after finish cannot revert stage or message.
      send(ctx.manager, {:tool_install_progress, :gopls, attempt, :downloading, "late line"})
      {:ok, after_late} = Manager.install_output(:gopls, ctx.manager)
      assert after_late.stage == :failed
      assert after_late.seq == failed.seq
      refute "late line" in after_late.lines
    end

    test "records install in stub history", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      Manager.install(:stylua, ctx.manager)
      await_install(:stylua)

      assert :stylua in Stub.installs(ctx.stub)
    end
  end

  describe "uninstall/1" do
    test "returns error for unknown tool", ctx do
      assert {:error, :unknown_tool} = Manager.uninstall(:nonexistent_xyz, ctx.manager)
    end

    test "returns error when uninstalling a tool that is currently installing", ctx do
      gate_ref = Stub.block_next_install(ctx.stub)
      assert :ok = Manager.install(:black, ctx.manager)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      assert {:error, :installing} = Manager.uninstall(:black, ctx.manager)

      Stub.release_install(install_pid, gate_ref)
      await_install(:black)
    end

    test "uninstalls an installed tool", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      Manager.install(:zls, ctx.manager)
      await_install(:zls)
      assert Manager.installed?(:zls, ctx.table)

      assert :ok = Manager.uninstall(:zls, ctx.manager)
      refute Manager.installed?(:zls, ctx.table)
      assert Stub.uninstalls(ctx.stub) == [:zls]
    end
  end

  describe "tool_status_list/0" do
    test "returns statuses for all known recipes", ctx do
      statuses = Manager.tool_status_list(ctx.manager)
      assert Enum.count(statuses) >= 12

      # All should have recipe and status
      for s <- statuses do
        assert %{recipe: %Minga.Tool.Recipe{}, status: status} = s
        assert status in [:installed, :installing, :not_installed, :update_available, :failed]
      end
    end

    test "shows installed tools as :installed", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      Manager.install(:clangd, ctx.manager)
      await_install(:clangd)

      statuses = Manager.tool_status_list(ctx.manager)
      clangd = Enum.find(statuses, fn s -> s.recipe.name == :clangd end)
      assert clangd.status == :installed
      assert clangd.installed_version == "1.0.0"
    end

    test "groups pending and failed tools first, then installed and available tools", ctx do
      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      assert :ok = Manager.install(:zls, ctx.manager)
      await_install(:zls)

      Stub.set_install_result(ctx.stub, {:error, "simulated failure"})
      assert :ok = Manager.install(:gopls, ctx.manager)
      await_install(:gopls)

      Stub.set_install_result(ctx.stub, {:ok, "1.0.0"})
      gate_ref = Stub.block_next_install(ctx.stub)
      assert :ok = Manager.install(:black, ctx.manager)
      assert_receive {:install_blocked, ^gate_ref, install_pid, :black}

      rows =
        try do
          Manager.tool_status_list(ctx.manager)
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
    test "table is protected and exposes a fresh epoch on restart", %{manager: first} = ctx do
      assert :ets.info(ctx.table, :protection) == :protected
      assert_raise ArgumentError, fn -> :ets.insert(ctx.table, {:rogue, :write}) end
      assert {epoch1, 1} = Manager.version(ctx.table)
      assert is_integer(epoch1) and epoch1 > 0

      ref = Process.monitor(first)
      stop_supervised!(Manager)
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}

      start_supervised!({Manager, ctx.manager_opts})

      assert {epoch2, 1} = Manager.version(ctx.table)
      assert is_integer(epoch2) and epoch2 > 0
      assert epoch2 != epoch1
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
