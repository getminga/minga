defmodule Minga.Extension.HexIsolatedInstallUnitTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Test.HexInstallReport

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    install_dir = Path.join(root, "install")
    File.mkdir_p!(install_dir)
    %{root: root, install_dir: install_dir}
  end

  test "refuses a dependency that would shadow a host module", %{install_dir: install_dir} do
    app = :"hex_iso_shadow_#{System.unique_integer([:positive])}"
    ebin = create_ebin(install_dir, app, ["Elixir.Minga.UserPaths.beam"])
    host_beam = :code.which(Minga.UserPaths)

    assert {:error, message} = HexIsolatedInstall.admit_ebins([ebin], install_dir, [app])
    assert message =~ "would shadow host module Elixir.Minga.UserPaths"
    assert :code.which(Minga.UserPaths) == host_beam
  end

  test "refuses an ebin reached through a symbolic link", %{
    root: root,
    install_dir: install_dir
  } do
    app = :"hex_iso_link_#{System.unique_integer([:positive])}"
    outside = Path.join(root, "outside")
    File.mkdir_p!(Path.join(outside, "ebin"))

    lib_dir = Path.join([install_dir, "fixture", "build", "_build", "prod", "lib"])
    File.mkdir_p!(lib_dir)
    app_dir = Path.join(lib_dir, Atom.to_string(app))
    File.ln_s!(outside, app_dir)

    ebin = Path.join(app_dir, "ebin")
    assert {:error, message} = HexIsolatedInstall.admit_ebins([ebin], install_dir, [app])
    assert message =~ "not a real directory"
  end

  test "skips a shared dependency the host already provides", %{install_dir: install_dir} do
    app = :"hex_iso_shared_#{System.unique_integer([:positive])}"
    host_jason = :code.lib_dir(:jason)
    jason_ebin = create_ebin(install_dir, :jason, ["Elixir.HexIsoFakeJason.beam"])
    app_ebin = create_ebin(install_dir, app, ["Elixir.HexIsoShared.beam"])

    assert {:ok, accepted} =
             HexIsolatedInstall.admit_ebins([jason_ebin, app_ebin], install_dir, [app])

    assert accepted == [app_ebin]
    assert :code.lib_dir(:jason) == host_jason
  end

  test "refuses a declared extension application that the host already provides", %{
    install_dir: install_dir
  } do
    jason_ebin = create_ebin(install_dir, :jason, ["Elixir.HexIsoDeclaredJason.beam"])

    assert {:error, message} =
             HexIsolatedInstall.admit_ebins([jason_ebin], install_dir, [:jason])

    assert message =~ "Hex extension application :jason conflicts with a host application"
  end

  test "makes the install directory private", %{install_dir: install_dir} do
    File.chmod!(install_dir, 0o777)
    uid = File.stat!(install_dir).uid

    # The directory is prepared before dependencies are encoded, so an invalid dependency
    # stops the install without starting the child.
    assert {:error, "unsupported Hex extension dependency" <> _rest} =
             HexIsolatedInstall.install([:not_a_dependency], [],
               install_dir: install_dir,
               owner_uid: uid
             )

    assert Bitwise.band(File.stat!(install_dir).mode, 0o777) == 0o700
  end

  test "refuses an install directory owned by another user", %{install_dir: install_dir} do
    other_uid = File.stat!(install_dir).uid + 1

    assert {:error, message} =
             HexIsolatedInstall.install([:not_a_dependency], [],
               install_dir: install_dir,
               owner_uid: other_uid
             )

    assert message =~ "is not owned by the current user"
  end

  test "redacts URL credentials in installer output, including passwords containing @" do
    raw =
      "fetch failed for https://deploy:s3cret-token@git.example.com/repo.git and " <>
        "https://ci:p@ss-tail@mirror.example.com/x"

    redacted = HexIsolatedInstall.redact_url_credentials(raw)

    assert redacted =~ "https://[REDACTED]@git.example.com/repo.git"
    refute redacted =~ "s3cret-token"
    assert redacted =~ "https://[REDACTED]@mirror.example.com/x"
    refute redacted =~ "ss-tail"
  end

  describe "the admitted-build cache" do
    # A build laid out the way the installer leaves it, for the dependency list `deps`.
    defp cached_build(install_dir, app, beam_files) do
      deps = [{app, ">= 0.0.0", hex: Atom.to_string(app)}]
      generation = Path.join([install_dir, "generations", "test-generation0"])
      project_dir = HexIsolatedInstall.project_dir(generation, deps)
      ebin = Path.join([project_dir, "_build", "dev", "lib", "#{app}", "ebin"])
      File.mkdir_p!(ebin)
      Enum.each(beam_files, &File.write!(Path.join(ebin, &1), ""))

      selector =
        Path.join(HexIsolatedInstall.project_dir(install_dir, deps), ".minga-admitted.json")

      File.mkdir_p!(Path.dirname(selector))
      {deps, ebin, selector}
    end

    defp record(selector, [ebin | _] = ebins) do
      project = ebin |> Path.split() |> Enum.drop(-5) |> Path.join()

      File.write!(
        Path.join(project, ".minga-admitted.json"),
        JSON.encode!(%{"ebins" => ebins, "sdk_requirements" => %{}})
      )

      File.write!(selector, JSON.encode!(%{"generation" => "test-generation0"}))
    end

    test "a build that did not finish is not installed and loads nothing", %{install_dir: dir} do
      app = :"hex_cache_failed_#{System.unique_integer([:positive])}"
      {deps, _ebin, _admitted} = cached_build(dir, app, [])

      refute HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir) == :miss
    end

    test "a completed, admitted build is installed and loads through admission", %{
      install_dir: dir
    } do
      app = :"hex_cache_ok_#{System.unique_integer([:positive])}"
      {deps, ebin, admitted} = cached_build(dir, app, [])
      record(admitted, [ebin])

      assert HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert {:ok, [^ebin]} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      on_exit(fn -> Code.delete_path(ebin) end)
      assert String.to_charlist(ebin) in :code.get_path()
    end

    test "one conflicting path rejects the whole cached build without deleting its shared selection",
         %{
           install_dir: dir
         } do
      app = :"hex_cache_refused_#{System.unique_integer([:positive])}"
      sibling = :"hex_cache_sibling_#{System.unique_integer([:positive])}"
      {deps, ebin, admitted} = cached_build(dir, app, ["Elixir.Minga.UserPaths.beam"])

      sibling_ebin =
        Path.join([Path.dirname(Path.dirname(ebin)), Atom.to_string(sibling), "ebin"])

      File.mkdir_p!(sibling_ebin)
      record(admitted, [sibling_ebin, ebin])
      on_exit(fn -> Enum.each([sibling_ebin, ebin], &Code.delete_path/1) end)
      host_beam = :code.which(Minga.UserPaths)

      assert {:error, message} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      assert message =~ "would shadow host module Elixir.Minga.UserPaths"
      assert :code.which(Minga.UserPaths) == host_beam
      paths = :code.get_path()
      refute String.to_charlist(sibling_ebin) in paths
      refute String.to_charlist(ebin) in paths
      refute HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert File.read!(admitted) == ~s({"generation":"test-generation0"})
    end

    test "a failed install leaves the previous build selected",
         %{
           root: root,
           install_dir: dir
         } do
      app = :"hex_cache_rerun_#{System.unique_integer([:positive])}"
      {deps, ebin, admitted} = cached_build(dir, app, [])
      record(admitted, [ebin])

      # An installer that cannot start, at a path that carries a credential: the error must not repeat it.
      executable = Path.join(root, "https:/deploy:s3cret-token@example.com/erl")

      assert {:error, message} =
               HexIsolatedInstall.install(deps, [app], install_dir: dir, executable: executable)

      assert message == "isolated Hex installer could not start"
      assert HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert {:ok, [^ebin]} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      on_exit(fn -> Code.delete_path(ebin) end)
    end

    test "a staged update is installed, and the next start loads it from the cache without running the installer",
         %{root: root, install_dir: dir} do
      app = :"hex_cache_staged_#{System.unique_integer([:positive])}"
      {deps, ebin, _admitted} = cached_build(dir, app, [])

      assert {:ok, [next_ebin]} =
               HexIsolatedInstall.install(deps, [app],
                 install_dir: dir,
                 force: true,
                 stage_only: true,
                 executable:
                   HexInstallReport.executable(
                     root,
                     %{"status" => "ok", "ebin_paths" => [ebin]},
                     dir
                   )
               )

      on_exit(fn -> Code.delete_path(next_ebin) end)

      # Staging leaves this VM alone.
      refute String.to_charlist(next_ebin) in :code.get_path()
      assert HexIsolatedInstall.installed?(deps, [app], install_dir: dir)

      # The next start loads it through admission, with no installer to run.
      assert {:ok, [^next_ebin]} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      assert String.to_charlist(next_ebin) in :code.get_path()
    end

    test "a build cannot load or stage without saving its admission record", %{
      root: root,
      install_dir: dir
    } do
      app = :"hex_cache_unrecorded_#{System.unique_integer([:positive])}"
      {deps, ebin, admitted} = cached_build(dir, app, [])
      File.mkdir!(admitted)

      executable =
        HexInstallReport.executable(root, %{"status" => "ok", "ebin_paths" => [ebin]}, dir)

      for stage_only <- [false, true] do
        assert {:error, message} =
                 HexIsolatedInstall.install(deps, [app],
                   install_dir: dir,
                   executable: executable,
                   stage_only: stage_only
                 )

        assert message =~ "cannot save isolated Hex admission metadata"
        refute HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
        refute Enum.any?(:code.get_path(), &String.ends_with?(List.to_string(&1), "/#{app}/ebin"))
      end
    end

    test "a failed stage leaves the previous generation selected", %{root: root, install_dir: dir} do
      app = :"hex_cache_stage_failed_#{System.unique_integer([:positive])}"
      {deps, ebin, admitted} = cached_build(dir, app, [])
      record(admitted, [ebin])

      assert {:error, "no matching version"} =
               HexIsolatedInstall.install(deps, [app],
                 install_dir: dir,
                 force: true,
                 stage_only: true,
                 executable:
                   HexInstallReport.executable(root, %{
                     "status" => "error",
                     "message" => "no matching version"
                   })
               )

      assert HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert {:ok, [^ebin]} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      on_exit(fn -> Code.delete_path(ebin) end)
    end

    test "a refused staged build never loads and does not overwrite or delete the selector",
         %{root: root, install_dir: dir} do
      app = :"hex_cache_staged_refused_#{System.unique_integer([:positive])}"
      {deps, ebin, _admitted} = cached_build(dir, app, ["Elixir.Minga.UserPaths.beam"])
      host_beam = :code.which(Minga.UserPaths)

      assert {:ok, [staged_ebin]} =
               HexIsolatedInstall.install(deps, [app],
                 install_dir: dir,
                 stage_only: true,
                 executable:
                   HexInstallReport.executable(
                     root,
                     %{"status" => "ok", "ebin_paths" => [ebin]},
                     dir
                   )
               )

      assert {:error, message} = HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir)
      assert message =~ "would shadow host module Elixir.Minga.UserPaths"
      assert :code.which(Minga.UserPaths) == host_beam
      refute String.to_charlist(staged_ebin) in :code.get_path()
      refute HexIsolatedInstall.installed?(deps, [app], install_dir: dir)
      assert HexIsolatedInstall.admit_cached(deps, [app], install_dir: dir) == :miss
    end
  end

  defp create_ebin(install_dir, app, beam_files) do
    ebin = Path.join([install_dir, "fixture", "build", "_build", "prod", "lib", "#{app}", "ebin"])
    File.mkdir_p!(ebin)

    for file <- beam_files do
      File.write!(Path.join(ebin, file), "")
    end

    ebin
  end
end
