defmodule Minga.Extension.HexIsolatedInstallUnitTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.HexIsolatedInstall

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

  defp create_ebin(install_dir, app, beam_files) do
    ebin = Path.join([install_dir, "fixture", "build", "_build", "prod", "lib", "#{app}", "ebin"])
    File.mkdir_p!(ebin)

    for file <- beam_files do
      File.write!(Path.join(ebin, file), "")
    end

    ebin
  end
end
