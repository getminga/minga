defmodule MingaAgent.Tools.SandboxBackend.ResolverTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias Minga.Test.PassthroughSandboxBackend
  alias Minga.Test.UnavailableSandboxBackend
  alias MingaAgent.Tools.SandboxBackend.Resolver
  alias MingaAgent.Tools.SandboxPolicy

  @tag :tmp_dir
  test "each settings owner and backend independently decides what to do with the same argv", %{
    tmp_dir: dir
  } do
    strict = start_supervised!({Options, name: nil, events_registry: nil}, id: :strict)
    fallback = start_supervised!({Options, name: nil, events_registry: nil}, id: :fallback)
    assert {:ok, true} = Options.set(strict, :agent_sandbox_enabled, true)
    assert {:ok, true} = Options.set(strict, :agent_sandbox_fail_if_unavailable, true)
    assert {:ok, true} = Options.set(fallback, :agent_sandbox_enabled, true)
    assert {:ok, false} = Options.set(fallback, :agent_sandbox_fail_if_unavailable, false)

    policy = %SandboxPolicy{workspace: dir, host_env: %{}, env: [{"FIXTURE", "yes"}]}
    argv = ["/usr/bin/true"]
    strict_opts = [options_server: strict, backend: UnavailableSandboxBackend]
    fallback_opts = [options_server: fallback, backend: UnavailableSandboxBackend]

    assert {:error, {:backend_unavailable, _message}} =
             Resolver.wrap_argv(policy, argv, strict_opts)

    assert {:ok, ["/usr/bin/env", "-i", "FIXTURE=yes" | ^argv]} =
             Resolver.wrap_argv(policy, argv, fallback_opts)

    assert {:ok, ["/usr/bin/env", "FIXTURE=yes" | ^argv]} =
             Resolver.wrap_argv(
               policy,
               argv,
               Keyword.put(strict_opts, :backend, PassthroughSandboxBackend)
             )

    assert {:error, {:backend_unavailable, _message}} =
             Resolver.wrap_argv(policy, argv, strict_opts)
  end
end
