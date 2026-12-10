defmodule Minga.SearchPathTest do
  use ExUnit.Case, async: true

  alias Minga.SearchPath

  doctest Minga.SearchPath

  test "folders/1 keeps absolute folders in search order, once each" do
    assert SearchPath.folders("/a:relative:/b::.:/a") == ["/a", "/b"]
    assert SearchPath.folders("") == []
  end

  test "looked_in/1 names every folder, with the home folder shortened" do
    home = Path.expand("~")

    assert SearchPath.looked_in([Path.join(home, ".local/bin"), "/usr/bin", "/bin"]) ==
             "Minga looked in ~/.local/bin, /usr/bin and /bin."

    assert SearchPath.looked_in(["/usr/bin"]) == "Minga looked in /usr/bin."
    assert SearchPath.looked_in([]) == "Minga had no folders to look in, because PATH names none."
  end
end
