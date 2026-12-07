defmodule MingaAgent.Tools.SandboxScopeTest do
  # Reads the host's tool directories and builds throwaway repositories, so it does not run async.
  use ExUnit.Case, async: false

  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  # `SandboxPolicy.scope/1` is what an approval card and a denial report show. These tests build each backend's real mount list or profile from one policy and require the two to agree in both directions: nothing the backend allows is missing from the scope, and nothing the scope lists is missing from what the backend allows.

  setup do
    root = Minga.Test.TempDir.create!()
    workspace = Path.join(root, "project")
    File.mkdir_p!(Path.join(workspace, ".git/hooks"))
    File.write!(Path.join(workspace, ".git/config"), "")
    extra_ro = Path.join(root, "ro")
    extra_rw = Path.join(root, "rw")
    home = Path.join(root, "home")
    Enum.each([extra_ro, extra_rw, home], &File.mkdir_p!/1)

    %{workspace: workspace, extra_ro: extra_ro, extra_rw: extra_rw, home: home}
  end

  defp policy(ctx, platform, attrs \\ []) do
    {:ok, policy} =
      SandboxPolicy.for_workspace(ctx.workspace, [platform: platform, home: ctx.home] ++ attrs)

    %{
      policy
      | extra_ro_binds: [{ctx.extra_ro, ctx.extra_ro}],
        extra_rw_binds: policy.extra_rw_binds ++ [{ctx.extra_rw, ctx.extra_rw}]
    }
  end

  describe "Linux (bubblewrap)" do
    test "scope/1 lists exactly the paths the mount list makes visible and writable", ctx do
      policy = policy(ctx, :linux)
      scope = SandboxPolicy.scope(policy)
      args = Bubblewrap.build_args(policy)

      mounts = mounts(args)

      # Mounted paths that do not exist on this host are skipped by the backend, so they are not enforced.
      expected_read = present(scope.read_paths ++ scope.scratch_paths)
      expected_write = present(scope.write_paths ++ scope.scratch_paths)

      assert MapSet.new(mounts.readable) == MapSet.new(expected_read)
      assert MapSet.new(mounts.writable) == MapSet.new(expected_write)
      assert MapSet.new(mounts.read_only_over) == MapSet.new(scope.read_only_paths)
    end

    test "the private /tmp and the empty home are reported as scratch, not as host paths", ctx do
      policy = policy(ctx, :linux)
      scope = SandboxPolicy.scope(policy)

      assert "/tmp" in scope.scratch_paths
      assert policy.home in scope.scratch_paths
      refute policy.home in scope.read_paths
      assert "--tmpfs" in Bubblewrap.build_args(policy)
    end

    test "a read-only workspace reports no workspace write path", ctx do
      policy = policy(ctx, :linux, workspace_access: :read_only)
      scope = SandboxPolicy.scope(policy)
      mounts = policy |> Bubblewrap.build_args() |> mounts()

      refute policy.workspace in scope.write_paths
      refute policy.workspace in mounts.writable
      assert policy.workspace in mounts.readable
    end
  end

  describe "macOS (sandbox-exec profile)" do
    test "scope/1 lists exactly the paths the profile allows", ctx do
      policy = policy(ctx, :macos)
      scope = SandboxPolicy.scope(policy)
      profile = SandboxExec.build_profile(policy)
      allowed = profile_paths(profile)

      scope_read = canonical(scope.read_paths ++ scope.scratch_paths)
      scope_write = canonical(scope.write_paths ++ scope.scratch_paths)

      # Nothing is enforced that the scope does not say.
      assert Enum.all?(allowed.readable, &covered?(&1, scope_read))
      assert Enum.all?(allowed.writable, &covered?(&1, scope_write))
      # Nothing is said that the profile does not enforce.
      assert Enum.all?(scope_read, &covered?(&1, allowed.readable))
      assert Enum.all?(scope_write, &covered?(&1, allowed.writable))

      assert MapSet.new(allowed.hidden) == MapSet.new(canonical(scope.hidden_paths))
      assert MapSet.new(allowed.read_only) == MapSet.new(canonical(scope.read_only_paths))
    end

    test "the platform roots and the scratch directory come from the policy", ctx do
      policy = policy(ctx, :macos)
      profile = SandboxExec.build_profile(policy)

      assert "/System" in policy.platform_read_roots
      assert [scratch] = policy.scratch_paths
      assert profile =~ ~s|(subpath "#{scratch}")|

      assert SandboxPolicy.scope(policy).scratch_paths == policy.scratch_paths
      assert SandboxPolicy.scope(policy).hidden_paths == policy.hidden_paths
    end
  end

  # Readable, writable and read-only-over paths a bwrap argument list establishes.
  defp mounts(args) do
    triples = Enum.chunk_every(args, 3, 1, :discard)

    %{
      readable:
        Enum.flat_map(triples, fn
          ["--ro-bind", _src, dst] -> [dst]
          ["--bind", _src, dst] -> [dst]
          ["--symlink", _target, dst] -> [dst]
          ["--tmpfs", dst, _next] -> [dst]
          ["--proc", dst, _next] -> [dst]
          ["--dev", dst, _next] -> [dst]
          _other -> []
        end),
      writable:
        Enum.flat_map(triples, fn
          ["--bind", _src, dst] -> [dst]
          ["--tmpfs", dst, _next] -> [dst]
          ["--dev", dst, _next] -> [dst]
          _other -> []
        end),
      read_only_over: for(["--ro-bind-try", _src, dst] <- triples, do: dst)
    }
  end

  # Readable, writable, hidden and write-protected paths an SBPL profile allows. The root directory entry and file metadata are allowed everywhere by design and are not paths in the scope.
  defp profile_paths(profile) do
    lines = String.split(profile, "\n")

    quoted = fn line ->
      ~r/\((?:subpath|literal) "([^"]*)"\)/
      |> Regex.scan(line, capture: :all_but_first)
      |> List.flatten()
      |> Enum.reject(&(&1 == "/"))
    end

    collect = fn prefix, filter ->
      lines
      |> Enum.filter(&(String.starts_with?(&1, prefix) and filter.(&1)))
      |> Enum.flat_map(quoted)
    end

    %{
      readable: collect.("(allow file-read-data", fn _line -> true end),
      writable:
        collect.("(allow file-read-data", &String.contains?(&1, "file-write*")) ++
          collect.("(allow file-write-data", fn _line -> true end),
      hidden: collect.("(deny file-read-data", fn _line -> true end),
      read_only: collect.("(deny file-write*", fn _line -> true end)
    }
  end

  defp present(paths) do
    paths
    |> Enum.filter(&(File.exists?(&1) or match?({:ok, _}, File.read_link(&1))))
    |> Enum.uniq()
  end

  # The profile resolves symlinks in every path except the device nodes, which it names exactly (on macOS `/dev/fd` is a real directory; a Linux host would resolve it to `/proc`).
  defp canonical(paths) do
    paths
    |> Enum.map(fn
      "/dev" <> _rest = device -> device
      path -> SandboxPolicy.canonical_path(path)
    end)
    |> Enum.uniq()
  end

  defp covered?(path, roots) do
    Enum.any?(roots, fn root -> path == root or String.starts_with?(path, root <> "/") end)
  end
end
