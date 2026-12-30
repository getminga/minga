defmodule MingaAgent.Tools.OutputLimitProcessTest do
  # Spawns a real producer through a Port.
  use ExUnit.Case, async: false

  @moduletag :heavy

  alias Minga.Config.Options
  alias Minga.Test.FakeCommand
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.ProcessTreeSignal
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.OutputLimit.Result
  alias MingaAgent.Tools.SandboxPolicy

  @sandbox_resolver_opts [
    enabled: true,
    backend: PassthroughSandboxBackend,
    fail_if_unavailable: false
  ]

  test "with the sandbox on, a command without a sandbox policy is refused and never started" do
    id = make_ref()

    assert %Result{status: :refused, output: "Command not run" <> _} =
             OutputLimit.collect_command("/usr/bin/touch", ["never"],
               command_backend: FakeCommand.backend(id),
               sandbox_resolver_opts: @sandbox_resolver_opts
             )

    refute_received {:fake_command, ^id, :started, _info}
  end

  test "stopping at the byte allowance kills a producer that ignores its closed output" do
    root = Minga.Test.TempDir.create!()
    signal = ProcessTreeSignal.open!(root)
    options = start_supervised!({Options, name: nil, events_registry: nil})
    {:ok, policy} = SandboxPolicy.for_workspace(root, options_server: options)

    # The producer holds the signal open, so the signal closes only once the producer is dead.
    command = ProcessTreeSignal.shell_open(signal) <> "; printf abcdef; while :; do :; done"

    assert %Result{status: :terminated, capture: {:incomplete, :capture_byte_limit}} =
             OutputLimit.collect_command("/bin/sh", ["-c", command],
               max_bytes: 3,
               sandbox: policy,
               sandbox_resolver_opts: @sandbox_resolver_opts
             )

    ProcessTreeSignal.await_closed(signal)
  end
end
