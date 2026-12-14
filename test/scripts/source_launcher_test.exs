defmodule Minga.SourceLauncherTest do
  @moduledoc "The source launcher starts Mix from the source tree and still opens what the caller asked for."

  # Not async: these tests spawn real shell processes, which can hit the BEAM child-process race.
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000

  @source_tree Path.expand("../..", __DIR__)
  @launcher Path.join(@source_tree, "bin/lib/minga")

  setup do
    tmp_dir = File.cd!(System.tmp_dir!(), &File.cwd!/0)
    root = Path.join(tmp_dir, "minga-source-launcher-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    fake_bin = Path.join(root, "bin")
    File.mkdir_p!(workspace)
    File.mkdir_p!(fake_bin)

    # Stands in for Mix: records where it runs and what it was given, then exits as the test asks.
    File.write!(Path.join(fake_bin, "mix"), """
    #!/bin/sh
    {
      printf 'cwd=%s\\n' "$(pwd -P)"
      printf 'launch_dir=%s\\n' "$MINGA_LAUNCH_DIR"
      for arg in "$@"; do printf 'arg=%s\\n' "$arg"; done
    } > "$MINGA_TEST_MIX_LOG"
    echo "output of the editor: $MINGA_TEST_MIX_SAYS"
    exit "${MINGA_TEST_MIX_STATUS:-0}"
    """)

    File.chmod!(Path.join(fake_bin, "mix"), 0o755)
    on_exit(fn -> File.rm_rf!(root) end)

    env = [
      {"PATH", fake_bin <> ":" <> System.get_env("PATH")},
      {"XDG_DATA_HOME", Path.join(root, "data")},
      {"MINGA_TEST_MIX_LOG", Path.join(root, "mix.log")},
      {"MINGA_SKIP_NATIVE_LAUNCH_BUILD", "1"}
    ]

    {:ok, root: root, workspace: workspace, fake_bin: fake_bin, env: env}
  end

  defp run_launcher(context, args, extra_env \\ []) do
    System.cmd(@launcher, args,
      cd: context.workspace,
      env: context.env ++ extra_env,
      stderr_to_stdout: true
    )
  end

  defp mix_log(context) do
    context.root
    |> Path.join("mix.log")
    |> File.read!()
    |> String.split("\n", trim: true)
  end

  test "Mix runs in the source tree, and the caller's directory and arguments travel with it",
       context do
    assert {"output of the editor: \n", 0} = run_launcher(context, ["--headless"])

    {:ok, source_tree} = Minga.Project.Root.canonical_path(@source_tree)
    {:ok, workspace} = Minga.Project.Root.canonical_path(context.workspace)

    assert mix_log(context) == [
             "cwd=#{source_tree}",
             "launch_dir=#{workspace}",
             "arg=minga",
             "arg=--",
             "arg=--headless"
           ]
  end

  test "minga mcp starts the bridge with and without further arguments", context do
    mcp_log = Path.join(context.root, "mcp.log")
    mcp_bin = Path.join(context.root, "minga-mcp")

    File.write!(mcp_bin, """
    #!/bin/sh
    : > "$MINGA_TEST_MCP_LOG"
    for arg in "$@"; do printf '[%s]\\n' "$arg" >> "$MINGA_TEST_MCP_LOG"; done
    """)

    File.chmod!(mcp_bin, 0o755)
    env = [{"MINGA_MCP_BIN", mcp_bin}, {"MINGA_TEST_MCP_LOG", mcp_log} | context.env]

    assert {"", 0} =
             System.cmd(@launcher, ["mcp"],
               cd: context.workspace,
               env: env,
               stderr_to_stdout: true
             )

    assert File.read!(mcp_log) == ""

    assert {"", 0} =
             System.cmd(@launcher, ["mcp", "--debug", "a b"],
               cd: context.workspace,
               env: env,
               stderr_to_stdout: true
             )

    assert File.read!(mcp_log) == "[--debug]\n[a b]\n"
  end

  test "a Linux graphical launch sets MINGA_LAUNCH_BACKEND=gtk and forwards file args", context do
    File.write!(Path.join(context.fake_bin, "uname"), "#!/bin/sh\necho Linux\n")
    File.chmod!(Path.join(context.fake_bin, "uname"), 0o755)

    fake_gtk = Path.join(context.root, "minga-renderer-gtk")
    File.write!(fake_gtk, "#!/bin/sh\nexit 0\n")
    File.chmod!(fake_gtk, 0o755)

    assert {_, 0} =
             run_launcher(context, ["notes/today.md"], [
               {"WAYLAND_DISPLAY", "wayland-1"},
               {"MINGA_GTK_RENDERER", fake_gtk}
             ])

    {:ok, source_tree} = Minga.Project.Root.canonical_path(@source_tree)
    {:ok, workspace} = Minga.Project.Root.canonical_path(context.workspace)

    assert mix_log(context) == [
             "cwd=#{source_tree}",
             "launch_dir=#{workspace}",
             "arg=minga",
             "arg=--",
             "arg=notes/today.md"
           ]
  end
end
