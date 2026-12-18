defmodule Minga.Extension.InstallProgressTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.InstallProgress

  test "Mix's step lines map to install stages for the batch's applications" do
    apps = [:minga_org, :minga_tools]

    assert InstallProgress.step("Resolving Hex dependencies...", apps) == {:all, :resolving}
    assert InstallProgress.step("* Getting minga_org (Hex package)", apps) == {:all, :downloading}
    assert InstallProgress.step("==> minga_tools", apps) == {:app, :minga_tools, :compiling}
    assert InstallProgress.step("==> minga_sdk", apps) == nil
    assert InstallProgress.step("Compiling 12 files (.ex)", apps) == nil
  end

  test "lines/1 keeps an unfinished line for the next chunk" do
    assert InstallProgress.lines("Resolving Hex dependencies...\n* Getting min") ==
             {["Resolving Hex dependencies..."], "* Getting min"}

    assert InstallProgress.lines("done\n") == {["done"], ""}
  end
end
