defmodule Minga.UserPathsTest do
  use ExUnit.Case, async: true

  alias Minga.UserPaths

  test "replaces the home prefix with a tilde only when it matches" do
    home = Path.expand("~")
    outside = Path.join(Path.dirname(home), "outside-#{Path.basename(home)}")

    assert UserPaths.collapse_home(home) == "~"
    assert UserPaths.collapse_home(Path.join(home, "project/file.ex")) == "~/project/file.ex"
    assert UserPaths.collapse_home(home <> "-backup") == "~-backup"
    assert UserPaths.collapse_home(outside) == outside
  end
end
