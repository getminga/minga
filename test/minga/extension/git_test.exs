defmodule Minga.Extension.GitTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Git, as: ExtGit

  describe "fetch_updates/3" do
    @tag :tmp_dir
    test "returns error when extension is not cloned", %{tmp_dir: tmp_dir} do
      name = :"uncached_ext_#{System.unique_integer([:positive])}"

      result =
        ExtGit.fetch_updates(
          name,
          %{
            url: "https://example.com/repo.git",
            branch: nil,
            ref: nil
          },
          data_dir: tmp_dir
        )

      assert {:error, msg} = result
      assert msg =~ "not cloned"
    end

    @tag :tmp_dir
    test "pinned ref extensions are always up to date", %{tmp_dir: tmp_dir} do
      ext_name = :"pinned_test_#{System.unique_integer([:positive])}"
      dest = ExtGit.extension_path(ext_name, data_dir: tmp_dir)
      File.mkdir_p!(Path.join(dest, ".git"))

      result =
        ExtGit.fetch_updates(
          ext_name,
          %{
            url: "https://example.com/repo.git",
            branch: nil,
            ref: "v1.0.0"
          },
          data_dir: tmp_dir
        )

      assert :up_to_date = result
    end
  end
end
