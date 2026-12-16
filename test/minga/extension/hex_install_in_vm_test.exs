defmodule Minga.Extension.HexInstallInVmTest do
  # install_in_vm/2 tees the VM-wide registered `:standard_error` device for the install.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Minga.Extension.Hex, as: ExtHex

  test "a failed install reports the tail of the installer output and prints nothing" do
    mix_install = fn _deps, _opts ->
      Mix.shell().info("Resolving Hex dependencies...")
      for n <- 1..40, do: IO.puts("compile line #{n}")
      Mix.raise("Could not compile dependency :broken_ext")
    end

    printed =
      capture_io(fn ->
        send(self(), {:result, ExtHex.install_in_vm([], mix_install: mix_install)})
      end)

    assert printed == ""
    assert_received {:result, {:error, message}}

    assert message =~ "Mix.install failed: Could not compile dependency :broken_ext"
    assert message =~ "Installer output:\ncompile line 11\n"
    assert String.ends_with?(message, "compile line 40")
    refute message =~ "compile line 10\n"
    refute message =~ "Resolving Hex dependencies"
  end

  test "errors Mix reports on stderr reach the warning while stderr still gets every write" do
    record = ~s(MINGA_STARTUP_COMPILE\t{"name":"broken_ext"}\n)

    mix_install = fn _deps, _opts ->
      :io.put_chars(:standard_error, record)
      IO.puts("==> broken_ext")
      Mix.Shell.IO.error("** (CompileError) lib/broken.ex:1: undefined function oops/0")
      IO.puts(:stderr, "could not compile dependency :broken_ext")
      exit({:shutdown, 1})
    end

    stderr =
      capture_io(:stderr, fn ->
        device = Process.whereis(:standard_error)
        send(self(), {:result, ExtHex.install_in_vm([], mix_install: mix_install)})
        send(self(), {:restored, Process.whereis(:standard_error) == device})
      end)

    assert_received {:result, {:error, message}}
    assert_received {:restored, true}

    assert message ==
             Enum.join(
               [
                 "Mix.install failed",
                 "Installer output:",
                 "==> broken_ext",
                 "** (CompileError) lib/broken.ex:1: undefined function oops/0",
                 "could not compile dependency :broken_ext"
               ],
               "\n"
             )

    assert stderr ==
             record <>
               "** (CompileError) lib/broken.ex:1: undefined function oops/0\n" <>
               "could not compile dependency :broken_ext\n"
  end

  test "a successful install passes its options, prints nothing and restores the group leader" do
    leader = Process.group_leader()
    stderr = Process.whereis(:standard_error)

    mix_install = fn deps, opts ->
      IO.puts("Resolving Hex dependencies...")
      send(self(), {:installed, deps, opts})
    end

    printed =
      capture_io(fn ->
        send(
          self(),
          {:result,
           ExtHex.install_in_vm([{:ext, ">= 0.0.0"}], mix_install: mix_install, force: true)}
        )
      end)

    assert printed == ""
    assert_received {:result, :ok}
    assert_received {:installed, [{:ext, ">= 0.0.0"}], [force: true, start_applications: false]}
    assert Process.group_leader() == leader
    assert Process.whereis(:standard_error) == stderr
  end

  test "an unexpected exit or throw propagates after the output capture is undone" do
    leader = Process.group_leader()
    stderr = Process.whereis(:standard_error)

    installers = [
      {:exit, fn _deps, _opts -> exit(:boom) end},
      {:throw, fn _deps, _opts -> throw(:boom) end}
    ]

    for {kind, failing} <- installers do
      mix_install = fn deps, opts ->
        send(self(), {:capture, Process.group_leader(), Process.whereis(:standard_error)})
        failing.(deps, opts)
      end

      assert {^kind, :boom} =
               (try do
                  ExtHex.install_in_vm([], mix_install: mix_install)
                catch
                  caught, reason -> {caught, reason}
                end)

      assert_received {:capture, capture, tee}
      refute capture == leader
      refute tee == stderr
      refute Process.alive?(capture)

      # The tee finishes its last replies after the restore, so wait for it rather than expect it gone already.
      tee_monitor = Process.monitor(tee)
      assert_receive {:DOWN, ^tee_monitor, :process, ^tee, _reason}
      assert Process.group_leader() == leader
      assert Process.whereis(:standard_error) == stderr
    end
  end
end
