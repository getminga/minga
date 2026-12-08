defmodule MingaAgent.FileMentionFolderTest do
  # Folder listings run git-backed ignore checks, which spawn OS processes and must remain serialized.
  # ExUnit's tmp_dir sits under the repository's ignored `tmp/`, which would hide every entry,
  # so these tests use a project outside the repository.
  use ExUnit.Case, async: false

  alias Minga.Project.Root
  alias MingaAgent.FileMention

  @moduletag :heavy

  describe "resolve_prompt/2 with folders" do
    setup do
      dir = Path.join(System.tmp_dir!(), "mention-folders-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, root} = Root.directory(dir)
      boards = Path.join(dir, "design/boards")
      File.mkdir_p!(Path.join(boards, "drafts"))
      File.mkdir_p!(Path.join(boards, "node_modules"))
      File.write!(Path.join(boards, "composer.html"), "<h1>secret contents</h1>")
      %{root: root, tmp_dir: dir}
    end

    test "a typed folder mention stays in the text and attaches the top-level listing", %{
      root: root
    } do
      {:ok, result} =
        FileMention.resolve_prompt("Look in the @design/boards folder for information", root)

      assert result =~ "Top level of folder design/boards/"
      assert result =~ "drafts/\ncomposer.html"
      assert result =~ "Look in the @design/boards folder for information"
      refute result =~ "secret contents"
      refute result =~ "node_modules"
    end

    test "a trailing slash names the same folder", %{root: root} do
      {:ok, result} = FileMention.resolve_prompt("Read @design/boards/ please", root)

      assert result =~ "Top level of folder design/boards/"
      assert result =~ "Read @design/boards/ please"
    end

    test "a long listing ends with how many entries it left out", %{tmp_dir: dir, root: root} do
      many = Path.join(dir, "many")
      File.mkdir_p!(many)

      for i <- 1..105,
          do: File.write!(Path.join(many, "f#{String.pad_leading("#{i}", 3, "0")}"), "")

      {:ok, result} = FileMention.resolve_prompt("@many", root)
      assert result =~ "f100\n+5 more"
      refute result =~ "f101"
    end

    test "a folder outside the project is refused like a file", %{tmp_dir: dir, root: root} do
      outside = Path.join(Path.dirname(dir), "outside-#{System.unique_integer([:positive])}")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf(outside) end)

      assert {:error, msg} =
               FileMention.resolve_prompt("@../#{Path.basename(outside)}/ look", root)

      assert msg =~ "outside the active workspace"
    end

    test "a missing folder is reported like a missing file", %{root: root} do
      assert {:error, msg} = FileMention.resolve_prompt("@design/nothing/ look", root)
      assert msg =~ "design/nothing/: file not found"
    end
  end
end
