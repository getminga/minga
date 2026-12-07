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
    File.write!(Path.join(workspace, ".bashrc"), "")
    denied = Path.join(root, "secrets")
    File.mkdir_p!(Path.join(denied, "public"))
    File.write!(Path.join(root, "token"), "x")
    extra_rw = Path.join(root, "rw")
    File.mkdir_p!(extra_rw)

    %{workspace: workspace, root: root, denied: denied, extra_rw: extra_rw}
  end

  defp policy(ctx, platform, attrs \\ []) do
    settings = %{
      deny_read: [ctx.denied, Path.join(ctx.root, "token"), Path.join(ctx.root, "absent")],
      allow_read: [Path.join(ctx.denied, "public")],
      allow_write: [ctx.extra_rw],
      deny_write: [Path.join(ctx.workspace, "vendor")],
      allow_mach_lookup: [],
      allow_unix_sockets: [],
      excluded_commands: [],
      credential_env_vars: []
    }

    {:ok, policy} =
      SandboxPolicy.for_workspace(
        ctx.workspace,
        [platform: platform, home: ctx.root, settings: settings] ++ attrs
      )

    policy
  end

  describe "Linux (bubblewrap)" do
    test "scope/1 lists exactly what the mount list makes readable, hidden, writable and read-only",
         ctx do
      policy = policy(ctx, :linux)
      scope = SandboxPolicy.scope(policy)
      placeholders = Bubblewrap.placeholders(policy)
      mounts = policy |> Bubblewrap.build_args() |> mounts()

      assert scope.read_paths == ["/"]
      assert mounts.readable_root == ["/"]

      assert MapSet.new(mounts.writable -- scope.pinned_paths) ==
               MapSet.new(present(scope.write_paths))

      assert MapSet.subset?(MapSet.new(present(scope.pinned_paths)), MapSet.new(mounts.writable))
      assert MapSet.new(mounts.hidden) == MapSet.new(present(scope.hidden_paths))

      assert MapSet.new(mounts.reallowed) == MapSet.new(present(scope.reallowed_paths))
      assert MapSet.new(mounts.read_only_over) == MapSet.new(scope.read_only_paths)
      assert placeholders -- mounts.read_only_over == []
    end

    test "a path that does not exist is listed as hidden but binds nothing", ctx do
      policy = policy(ctx, :linux)
      absent = Path.join(SandboxPolicy.canonical_path(ctx.root), "absent")

      assert absent in SandboxPolicy.scope(policy).hidden_paths
      refute absent in (policy |> Bubblewrap.build_args())
    end

    test "a read-only workspace reports no workspace write path", ctx do
      policy = policy(ctx, :linux, workspace_access: :read_only)
      mounts = policy |> Bubblewrap.build_args() |> mounts()

      refute policy.workspace in SandboxPolicy.scope(policy).write_paths
      refute policy.workspace in mounts.writable
    end
  end

  describe "macOS (sandbox-exec profile)" do
    test "scope/1 lists exactly what the profile allows, hides and protects", ctx do
      policy = policy(ctx, :macos)
      scope = SandboxPolicy.scope(policy)
      allowed = policy |> SandboxExec.build_profile() |> profile_paths()

      assert allowed.reads_everything?
      assert scope.read_paths == ["/"]
      assert MapSet.new(allowed.writable) == MapSet.new(canonical(scope.write_paths))
      assert MapSet.new(allowed.hidden) == MapSet.new(canonical(scope.hidden_paths))
      assert MapSet.new(allowed.reallowed) == MapSet.new(canonical(scope.reallowed_paths))
      assert MapSet.new(allowed.read_only) == MapSet.new(canonical(scope.read_only_paths))
      assert scope.pinned_paths != []

      assert MapSet.subset?(
               MapSet.new(canonical(scope.pinned_paths)),
               MapSet.new(allowed.in_place)
             )
    end

    test "the temp directory and the platform devices come from the policy", ctx do
      policy = policy(ctx, :macos)
      profile = SandboxExec.build_profile(policy)

      assert [temp] = policy.scratch_paths
      assert profile =~ ~s|(subpath "#{temp}")|
      assert SandboxPolicy.scope(policy).scratch_paths == [temp]
      assert "/dev/null" in SandboxPolicy.scope(policy).write_paths
    end
  end

  # Mounts a bwrap argument list establishes, by kind.
  defp mounts(args) do
    triples = Enum.chunk_every(args, 3, 1, :discard)

    # Read-only self-binds ahead of the first writable bind hold directories in place and are covered by it.
    uncovered = Enum.drop_while(triples, &(not match?(["--bind", _, _], &1)))

    %{
      readable_root: for(["--ro-bind", "/", "/"] <- triples, do: "/"),
      writable:
        Enum.flat_map(triples, fn
          ["--bind", _src, dst] -> [dst]
          ["--dev", dst, _next] -> [dst]
          _other -> []
        end),
      hidden:
        Enum.flat_map(triples, fn
          ["--tmpfs", dst, next] when next != "--remount-ro" -> [dst]
          ["--ro-bind", "/dev/null", dst] -> [dst]
          _other -> []
        end),
      reallowed:
        for(
          ["--ro-bind", src, dst] <- Enum.drop(uncovered, -after_last_bind(uncovered)),
          src == dst and src != "/" and src != "/dev/null",
          do: dst
        ),
      # The protected paths are bound after the last writable bind.
      read_only_over:
        for(
          [flag, _src, dst] <- Enum.take(triples, -after_last_bind(triples)),
          flag in ["--ro-bind", "--ro-bind-try"],
          do: dst
        )
    }
  end

  # How many triples follow the last writable bind.
  defp after_last_bind(triples) do
    triples |> Enum.reverse() |> Enum.take_while(&(not match?(["--bind", _, _], &1))) |> length()
  end

  # What an SBPL profile allows, hides and protects.
  # File metadata is allowed everywhere by design and is not a path in the scope.
  defp profile_paths(profile) do
    lines = String.split(profile, "\n")

    quoted = fn line ->
      ~r/\((?:subpath|literal) "([^"]*)"\)/
      |> Regex.scan(line, capture: :all_but_first)
      |> List.flatten()
    end

    collect = fn prefix ->
      lines |> Enum.filter(&String.starts_with?(&1, prefix)) |> Enum.flat_map(quoted)
    end

    %{
      reads_everything?: "(allow file-read*)" in lines,
      writable: collect.("(allow file-write"),
      hidden: collect.("(deny file-read*"),
      reallowed: collect.("(allow file-read* ("),
      read_only: collect.("(deny file-write*"),
      in_place: collect.("(deny file-write-unlink")
    }
  end

  defp present(paths) do
    paths
    |> Enum.filter(&(File.exists?(&1) or match?({:ok, _}, File.read_link(&1))))
    |> Enum.uniq()
  end

  # The profile resolves symlinks in every path except the device nodes,
  # which it names exactly (on macOS `/dev/fd` is a real directory; a Linux host would resolve it to `/proc`).
  defp canonical(paths) do
    paths
    |> Enum.map(fn
      "/dev" <> _rest = device -> device
      path -> SandboxPolicy.canonical_path(path)
    end)
    |> Enum.uniq()
  end
end
