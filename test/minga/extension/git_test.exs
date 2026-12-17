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

  describe "ensure_cloned/3 and cloned?/3 with a pinned revision" do
    @describetag :tmp_dir

    setup %{tmp_dir: tmp_dir} do
      repo = Path.join(tmp_dir, "origin")
      File.mkdir_p!(repo)

      git = fn args ->
        {_output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
      end

      identity = ~w(-c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false)

      git.(["init", "-q"])
      File.write!(Path.join(repo, "extension.ex"), "# first\n")
      git.(["add", "extension.ex"])
      git.(identity ++ ~w(commit -q --no-verify -m first))
      {first, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: repo)
      File.write!(Path.join(repo, "extension.ex"), "# second\n")
      git.(identity ++ ~w(commit -q --no-verify -am second))
      {second, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: repo)

      data_dir = Path.join(tmp_dir, "data")
      name = :"pinned_#{System.unique_integer([:positive])}"

      {:ok,
       repo: repo,
       data_dir: data_dir,
       name: name,
       first: String.trim(first),
       second: String.trim(second)}
    end

    defp head(dest) do
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dest)
      String.trim(head)
    end

    defp opts(ctx, ref), do: %{url: ctx.repo, branch: nil, ref: ref}

    test "a pin that does not resolve leaves nothing that counts as installed", ctx do
      pin = opts(ctx, "0000000000000000000000000000000000000000")

      assert {:error, reason} = ExtGit.ensure_cloned(ctx.name, pin, data_dir: ctx.data_dir)
      assert reason =~ "checkout ref"

      dest = ExtGit.extension_path(ctx.name, data_dir: ctx.data_dir)
      refute File.exists?(dest)
      refute ExtGit.cloned?(ctx.name, pin, data_dir: ctx.data_dir)
      assert File.ls!(Path.dirname(dest)) == []
    end

    test "a verified pin counts, and another pin does not until it is checked out", ctx do
      assert {:ok, dest} =
               ExtGit.ensure_cloned(ctx.name, opts(ctx, ctx.first), data_dir: ctx.data_dir)

      assert head(dest) == ctx.first
      assert ExtGit.cloned?(ctx.name, opts(ctx, ctx.first), data_dir: ctx.data_dir)
      refute ExtGit.cloned?(ctx.name, opts(ctx, ctx.second), data_dir: ctx.data_dir)

      assert {:ok, ^dest} =
               ExtGit.ensure_cloned(ctx.name, opts(ctx, ctx.second), data_dir: ctx.data_dir)

      assert head(dest) == ctx.second
      assert ExtGit.cloned?(ctx.name, opts(ctx, ctx.second), data_dir: ctx.data_dir)
    end

    test "a checkout left at another commit by a failed pin is not used", ctx do
      # What an interrupted or failed checkout used to leave: the default branch, with no verified pin.
      dest = ExtGit.extension_path(ctx.name, data_dir: ctx.data_dir)
      {_output, 0} = System.cmd("git", ["clone", "-q", ctx.repo, dest])
      assert head(dest) == ctx.second

      refute ExtGit.cloned?(ctx.name, opts(ctx, ctx.first), data_dir: ctx.data_dir)

      assert {:ok, ^dest} =
               ExtGit.ensure_cloned(ctx.name, opts(ctx, ctx.first), data_dir: ctx.data_dir)

      assert head(dest) == ctx.first
    end

    test "a checkout already at the pin is verified in place and recorded", ctx do
      dest = ExtGit.extension_path(ctx.name, data_dir: ctx.data_dir)
      {_output, 0} = System.cmd("git", ["clone", "-q", ctx.repo, dest])

      assert {:ok, ^dest} =
               ExtGit.ensure_cloned(ctx.name, opts(ctx, ctx.second), data_dir: ctx.data_dir)

      assert ExtGit.cloned?(ctx.name, opts(ctx, ctx.second), data_dir: ctx.data_dir)
    end
  end
end
