defmodule Minga.Extension.InstallPlanTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.InstallPlan
  alias Minga.Extension.Registry, as: ExtRegistry

  setup do
    name = :"install_plan_registry_#{System.unique_integer([:positive])}"
    {:ok, _pid} = ExtRegistry.start_link(name: name)
    :ok = ExtRegistry.register(name, :local, "/tmp/local", [])
    :ok = ExtRegistry.register_hex(name, :minga_org, "minga_org", [])
    :ok = ExtRegistry.register_git(name, :from_git, "https://example.com/from_git.git", [])
    :ok = ExtRegistry.register_hex(name, :minga_tools, "minga_tools", [])
    {:ok, registry: name}
  end

  test "nothing is missing when the Hex build and every Git checkout are on disk", %{registry: r} do
    assert InstallPlan.missing(r,
             hex_installed?: fn ^r -> true end,
             git_cloned?: fn _name, _opts -> true end
           ) ==
             []
  end

  test "a missing Hex build makes every Hex extension missing, in config order", %{registry: r} do
    assert InstallPlan.missing(r,
             hex_installed?: fn _ -> false end,
             git_cloned?: fn _name, _opts -> true end
           ) ==
             [:minga_org, :minga_tools]
  end

  test "a Git extension is missing only while its checkout is absent", %{registry: r} do
    assert InstallPlan.missing(r,
             hex_installed?: fn _ -> true end,
             git_cloned?: fn name, _opts -> name != :from_git end
           ) == [:from_git]
  end

  test "path extensions never need an install", %{registry: r} do
    refute :local in InstallPlan.missing(r,
             hex_installed?: fn _ -> false end,
             git_cloned?: fn _name, _opts -> false end
           )
  end

  describe "reload_pending/2" do
    test "after a partial Hex install, the extension that installed restarts and the one that failed stays pending",
         %{registry: r} do
      # minga_org installed and started; minga_tools failed, so the build of the whole Hex list is not on disk.
      missing =
        InstallPlan.missing(r,
          hex_installed?: fn _ -> false end,
          git_cloned?: fn _, _ -> true end
        )

      assert missing == [:minga_org, :minga_tools]

      assert InstallPlan.reload_pending(missing, %{installing: [], installed: [:minga_org]}) ==
               [:minga_tools]
    end

    test "what is still installing stays with the background install even when its build is on disk",
         %{registry: r} do
      missing =
        InstallPlan.missing(r, hex_installed?: fn _ -> true end, git_cloned?: fn _, _ -> true end)

      assert missing == []

      assert InstallPlan.reload_pending(missing, %{installing: [:from_git], installed: []}) ==
               [:from_git]
    end
  end
end
