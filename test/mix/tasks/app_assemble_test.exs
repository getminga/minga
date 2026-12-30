defmodule Mix.Tasks.App.AssembleTest do
  # Exercises a real Mix subprocess, which can hit the BEAM's erl_child_setup EPIPE race.
  use ExUnit.Case, async: false

  @moduletag :heavy
  @moduletag timeout: 60_000

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "a missing release invalidates the no-build handoff", %{tmp_dir: tmp_dir} do
    handoff = Path.join(tmp_dir, "app-path")
    build_path = Path.join(tmp_dir, "build")
    File.write!(handoff, "/previous/Minga.app\n")

    {output, status} = assemble(tmp_dir, ["--no-build", "--output-path-file", handoff])

    assert status != 0
    assert output =~ "BEAM release not found at #{build_path}/rel/minga_macos"
    refute File.exists?(handoff)
  end

  test "accepts --no-sign alongside --no-build", %{tmp_dir: tmp_dir} do
    handoff = Path.join(tmp_dir, "app-path")
    build_path = Path.join(tmp_dir, "build")
    File.write!(handoff, "/previous/Minga.app\n")

    {output, status} =
      assemble(tmp_dir, ["--no-build", "--no-sign", "--output-path-file", handoff])

    assert status != 0
    assert output =~ "BEAM release not found at #{build_path}/rel/minga_macos"
    refute File.exists?(handoff)
  end

  test "an incomplete supplied product invalidates the handoff instead of rebuilding", %{
    tmp_dir: tmp_dir
  } do
    handoff = Path.join(tmp_dir, "app-path")
    app = Path.join(tmp_dir, "Minga.app")
    File.write!(handoff, "/previous/Minga.app\n")
    File.mkdir_p!(Path.join(app, "Contents"))
    File.write!(Path.join(app, "Contents/Info.plist"), "unpacked plist")

    {output, status} =
      assemble(tmp_dir, ["--xcode-app", app, "--no-sign", "--output-path-file", handoff])

    assert status != 0
    assert output =~ "Supplied Xcode build product is missing or incomplete at #{app}"
    refute File.exists?(handoff)
  end

  defp assemble(tmp_dir, args) do
    System.cmd("mix", ["app.assemble" | args],
      env: [
        {"ELIXIR_ERL_OPTIONS", "+S 2:2"},
        {"MIX_BUILD_PATH", Path.join(tmp_dir, "build")},
        {"MIX_DEPS_PATH", Path.join(tmp_dir, "deps")},
        {"MIX_ENV", "prod"}
      ],
      stderr_to_stdout: true
    )
  end
end
