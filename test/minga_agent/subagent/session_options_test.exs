defmodule MingaAgent.Subagent.SessionOptionsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.SessionOptions
  alias MingaAgent.SubagentContext

  test "preserves scratch working_folder and project_root from parent_context" do
    scratch_dir = "/Users/example/.local/share/minga/scratch/session-1"

    parent =
      SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "native",
        provider_id: "native",
        provider_source: {:bundle, :native_provider},
        project_root: scratch_dir,
        working_folder: {:scratch, scratch_dir}
      )

    assert {:ok, opts} = SessionOptions.build(parent_context: parent)
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert Keyword.fetch!(provider_opts, :working_folder) == {:scratch, scratch_dir}
    assert Keyword.fetch!(provider_opts, :project_root) == scratch_dir
  end

  test "preserves unavailable working_folder without falling back to Minga.Project.resolve_root/0" do
    parent =
      SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "native",
        provider_id: "native",
        provider_source: {:bundle, :native_provider},
        project_root: "/Users/example/.local/share/minga/no-folder",
        working_folder: {:unavailable, :none}
      )

    assert {:ok, opts} = SessionOptions.build(parent_context: parent)
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert Keyword.fetch!(provider_opts, :working_folder) == {:unavailable, :none}
    assert Keyword.fetch!(provider_opts, :project_root) == nil
  end

  test "preserves plain folder working_folder from parent_context" do
    folder_dir = "/Users/example/notes"

    parent =
      SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "native",
        provider_id: "native",
        provider_source: {:bundle, :native_provider},
        project_root: folder_dir,
        working_folder: {:folder, folder_dir}
      )

    assert {:ok, opts} = SessionOptions.build(parent_context: parent)
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert Keyword.fetch!(provider_opts, :working_folder) == {:folder, folder_dir}
    assert Keyword.fetch!(provider_opts, :project_root) == folder_dir
  end

  test "explicit remote project_root override does not leak local parent working_folder" do
    parent =
      SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "native",
        provider_id: "native",
        provider_source: {:bundle, :native_provider},
        project_root: "/local/repo",
        working_folder: {:project, "/local/repo"}
      )

    assert {:ok, opts} = SessionOptions.build(parent_context: parent, project_root: "/remote/wt")
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    refute Keyword.has_key?(provider_opts, :working_folder)
    assert Keyword.fetch!(provider_opts, :project_root) == "/remote/wt"
  end

  test "preserves explicit working_folder passed through provider_opts" do
    scratch_dir = "/Users/example/.local/share/minga/scratch/remote-1"

    parent =
      SubagentContext.new(
        provider_module: MingaAgent.Providers.Native,
        provider_name: "native",
        provider_id: "native",
        provider_source: {:bundle, :native_provider},
        project_root: "/local/repo",
        working_folder: {:project, "/local/repo"}
      )

    assert {:ok, scratch_opts} =
             SessionOptions.build(
               parent_context: parent,
               project_root: scratch_dir,
               provider_opts: [working_folder: {:scratch, scratch_dir}]
             )

    scratch_provider_opts = Keyword.fetch!(scratch_opts, :provider_opts)
    assert Keyword.fetch!(scratch_provider_opts, :working_folder) == {:scratch, scratch_dir}
    assert Keyword.fetch!(scratch_provider_opts, :project_root) == scratch_dir

    assert {:ok, unavailable_opts} =
             SessionOptions.build(
               parent_context: parent,
               project_root: scratch_dir,
               provider_opts: [working_folder: {:unavailable, :none}]
             )

    unavailable_provider_opts = Keyword.fetch!(unavailable_opts, :provider_opts)
    assert Keyword.fetch!(unavailable_provider_opts, :working_folder) == {:unavailable, :none}
    assert Keyword.fetch!(unavailable_provider_opts, :project_root) == nil
  end
end
