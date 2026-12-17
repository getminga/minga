defmodule Minga.Extension.HexTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Hex, as: ExtHex
  alias Minga.Extension.Registry, as: ExtRegistry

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
  end

  describe "install_route/2" do
    test "a release runs Mix.install in this VM only for an install that did not ask for isolation" do
      assert ExtHex.install_route([], false) == :in_vm
      assert ExtHex.install_route([isolated: true], false) == :isolated
    end

    test "inside a Mix project every install is isolated" do
      assert ExtHex.install_route([], true) == :isolated
      assert ExtHex.install_route([isolated: true], true) == :isolated
    end
  end
end
