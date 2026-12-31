defmodule Minga.Extension.HexTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Hex, as: ExtHex
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.InstallPlan
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Test.HexInstallReport

  setup do
    name = :"hex_test_registry_#{System.unique_integer([:positive])}"
    {:ok, _} = ExtRegistry.start_link(name: name)
    {:ok, registry: name}
  end

  describe "collect_hex_deps/1" do
    test "returns empty list when no hex extensions", %{registry: r} do
      ExtRegistry.register(r, :local_ext, "/tmp/ext", [])
      assert ExtHex.collect_hex_deps(r) == []
    end

    test "collects hex deps with version constraints", %{registry: r} do
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      ExtRegistry.register_hex(r, :tools, "minga_tools", app: :minga_tools, version: ">= 1.0.0")

      deps = ExtHex.collect_hex_deps(r) |> Enum.sort()

      assert deps == [
               {:minga_snippets, "~> 0.3", [hex: "minga_snippets"]},
               {:minga_tools, ">= 1.0.0", [hex: "minga_tools"]}
             ]
    end

    test "uses >= 0.0.0 for extensions without version constraint", %{registry: r} do
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", [])

      deps = ExtHex.collect_hex_deps(r)
      assert deps == [{:minga_snippets, ">= 0.0.0", [hex: "minga_snippets"]}]
    end

    test "orders deps by app name whatever order their atoms were created in", %{registry: r} do
      suffix = System.unique_integer([:positive])

      # The later atom sorts first by name, so map order (atom creation order) and name order disagree.
      late_name = String.to_atom("minga_zz_#{suffix}")
      early_name = String.to_atom("minga_aa_#{suffix}")

      ExtRegistry.register_hex(r, late_name, Atom.to_string(late_name), [])
      ExtRegistry.register_hex(r, early_name, Atom.to_string(early_name), [])

      assert Enum.map(ExtHex.collect_hex_deps(r), &elem(&1, 0)) == [early_name, late_name]
    end

    test "ignores path and git extensions", %{registry: r} do
      ExtRegistry.register(r, :local, "/tmp/ext", [])
      ExtRegistry.register_git(r, :git_ext, "https://github.com/user/repo", [])
      ExtRegistry.register_hex(r, :minga_snippets, "minga_snippets", version: "~> 0.3")

      deps = ExtHex.collect_hex_deps(r)
      assert deps == [{:minga_snippets, "~> 0.3", [hex: "minga_snippets"]}]
    end
  end

  describe "install_all/1" do
    test "returns :ok when no hex extensions registered", %{registry: r} do
      assert :ok = ExtHex.install_all(r)
    end

    test "returns :ok when only path extensions registered", %{registry: r} do
      ExtRegistry.register(r, :local, "/tmp/ext", [])
      assert :ok = ExtHex.install_all(r)
    end

    test "pins minga_sdk and isolates incompatible hex extensions", %{registry: r} do
      ExtRegistry.register_hex(r, :good_ext, "good_ext", version: "~> 0.1")
      ExtRegistry.register_hex(r, :bad_ext, "bad_ext", version: "~> 9.0")

      test_pid = self()

      installer = fn deps, _opts ->
        send(test_pid, {:install_attempt, deps})

        if Enum.any?(deps, fn {app, _, _} -> app == :bad_ext end) do
          {:error, "no matching version for bad_ext"}
        else
          :ok
        end
      end

      assert {:partial, [%{extension: :bad_ext, reason: "no matching version for bad_ext"}]} =
               ExtHex.install_all(r, installer: installer)

      assert_received {:install_attempt, bulk_deps}
      assert ExtHex.sdk_dep() in bulk_deps

      assert_received {:install_attempt, [{:good_ext, "~> 0.1", hex: "good_ext"}, sdk]}
      assert sdk == ExtHex.sdk_dep()
    end
  end

  describe "stage_updates/2" do
    test "passes force, stage_only, sdk_dep, and the same deps as install_all", %{registry: r} do
      ExtRegistry.register_hex(r, :accepted_ext, "accepted_ext", version: "~> 0.1")
      ExtRegistry.register_hex(r, :other_ext, "other_ext", [])

      test_pid = self()

      installer = fn deps, opts ->
        send(test_pid, {:reinstall, deps, opts})
        :ok
      end

      assert :ok = ExtHex.stage_updates(r, installer: installer)

      assert_received {:reinstall, deps, opts}
      assert Keyword.get(opts, :force) == true
      assert Keyword.get(opts, :stage_only) == true
      assert {:accepted_ext, "~> 0.1", hex: "accepted_ext"} in deps
      assert {:other_ext, ">= 0.0.0", hex: "other_ext"} in deps
      assert ExtHex.sdk_dep() in deps
    end

    @tag :tmp_dir
    test "the next start finds a staged update installed and loads it before the first frame",
         %{registry: r, tmp_dir: root} do
      app = :"hex_staged_ext_#{System.unique_integer([:positive])}"
      ExtRegistry.register_hex(r, app, Atom.to_string(app), [])
      install_dir = Path.join(root, "install")
      File.mkdir_p!(install_dir)

      deps = [ExtHex.sdk_dep() | ExtHex.collect_hex_deps(r)]
      project_dir = HexIsolatedInstall.project_dir(install_dir, deps)
      ebin = Path.join([project_dir, "_build", "dev", "lib", "#{app}", "ebin"])
      File.mkdir_p!(ebin)
      report = %{"status" => "ok", "ebin_paths" => [ebin]}

      assert :ok =
               ExtHex.stage_updates(r,
                 install_dir: install_dir,
                 executable: HexInstallReport.executable(root, report, install_dir)
               )

      # Startup plans no background install for it...
      assert ExtHex.installed?(r, install_dir: install_dir)

      assert InstallPlan.missing(r,
               hex_installed?: &ExtHex.installed?(&1, install_dir: install_dir)
             ) ==
               []

      # ...and loads it from the cache: an installer that cannot start would fail the install.
      unavailable = Path.join(root, "no-such-erl")
      assert :ok = ExtHex.install_all(r, install_dir: install_dir, executable: unavailable)

      assert [selected] =
               Enum.filter(
                 :code.get_path(),
                 &String.ends_with?(List.to_string(&1), "/#{app}/ebin")
               )

      on_exit(fn -> Code.delete_path(selected) end)
      assert List.to_string(selected) =~ Path.join(install_dir, "generations") <> "/"
    end
  end

  @tag :tmp_dir
  test "normal retry rebuilds a refused generation without deleting its selection",
       %{registry: r, tmp_dir: root} do
    app = :"hex_retry_ext_#{System.unique_integer([:positive])}"
    ExtRegistry.register_hex(r, app, Atom.to_string(app), [])
    install_dir = Path.join(root, "install")
    deps = [ExtHex.sdk_dep() | ExtHex.collect_hex_deps(r)]
    project = HexIsolatedInstall.project_dir(install_dir, deps)
    template = Path.join([project, "_build", "dev", "lib", Atom.to_string(app), "ebin"])
    conflict = Path.join(template, "Elixir.Minga.UserPaths.beam")
    File.mkdir_p!(template)
    File.write!(conflict, "")
    report = %{"status" => "ok", "ebin_paths" => [template]}
    executable = HexInstallReport.executable(root, report, install_dir)
    opts = [install_dir: install_dir, executable: executable]

    assert :ok = ExtHex.stage_updates(r, opts)
    selector = Path.join(project, ".minga-admitted.json")
    selected_before = File.read!(selector)
    assert {:error, [%{extension: ^app, reason: reason}]} = ExtHex.install_all(r, opts)
    assert reason =~ "would shadow host module Elixir.Minga.UserPaths"
    assert File.read!(selector) == selected_before

    File.rm!(conflict)
    assert :ok = ExtHex.install_all(r, opts)
    refute File.read!(selector) == selected_before

    assert [new_path] =
             Enum.filter(:code.get_path(), &String.ends_with?(List.to_string(&1), "/#{app}/ebin"))

    on_exit(fn -> Code.delete_path(new_path) end)
    refute File.exists?(Path.join(List.to_string(new_path), Path.basename(conflict)))
  end

  describe "a partial install" do
    test "loads the extensions that build under the same list a later install of them asks for",
         %{registry: r} do
      ExtRegistry.register_hex(r, :good_ext, "good_ext", [])
      ExtRegistry.register_hex(r, :bad_ext, "bad_ext", [])
      test_pid = self()

      installer = fn deps, opts ->
        send(test_pid, {:install, deps, Keyword.get(opts, :stage_only, false)})
        if Enum.any?(deps, &(elem(&1, 0) == :bad_ext)), do: {:error, "no"}, else: :ok
      end

      assert {:partial, [%{extension: :bad_ext}]} = ExtHex.install_all(r, installer: installer)

      # The probes only build; the one list that loads is the SDK and the extensions that built.
      loaded = for {:install, deps, false} <- collect_installs(), do: deps
      assert [[_sdk, _good, _bad], subset] = loaded
      assert subset == [ExtHex.sdk_dep(), {:good_ext, ">= 0.0.0", hex: "good_ext"}]

      # A reload that starts only the extension that installed asks for that same list, so its build is a cache hit.
      assert :ok = ExtHex.install_all(r, only: [:good_ext], installer: installer)
      assert_received {:install, ^subset, false}
    end
  end

  defp collect_installs(acc \\ []) do
    receive do
      {:install, _deps, _stage_only} = message -> collect_installs([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
