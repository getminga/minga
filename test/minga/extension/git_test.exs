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

  describe "a checkout of another repository" do
    @describetag :tmp_dir

    # Two repositories that each tag a different commit `v1`, named `extension` and `extension.git` side by side, so
    # their locators differ only by the `.git` suffix, plus a third named `extension ` whose locator differs from the
    # first only by a trailing space.
    setup %{tmp_dir: tmp_dir} do
      identity = ~w(-c user.email=test@example.com -c user.name=Test -c commit.gpgsign=false)

      repos =
        for label <- ["first", "second", "spaced"], into: %{} do
          repo =
            Path.join(
              tmp_dir,
              %{"first" => "extension", "second" => "extension.git", "spaced" => "extension "}[
                label
              ]
            )

          File.mkdir_p!(repo)

          git = fn args ->
            {_output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
          end

          git.(["init", "-q"])
          File.write!(Path.join(repo, "extension.ex"), "# #{label}\n")
          git.(["add", "extension.ex"])
          git.(identity ++ ["commit", "-q", "--no-verify", "-m", label])
          git.(["tag", "v1"])
          {commit, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: repo)
          {label, %{url: repo, commit: String.trim(commit)}}
        end

      {:ok,
       repos: repos,
       data_dir: Path.join(tmp_dir, "data"),
       name: :"moved_#{System.unique_integer([:positive])}"}
    end

    defp source(ctx, label, ref), do: %{url: ctx.repos[label].url, branch: nil, ref: ref}

    defp checkout_head(dest) do
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dest)
      String.trim(head)
    end

    test "a pin of the same tag in another repository is not installed until it is cloned from that repository",
         ctx do
      first = source(ctx, "first", "v1")
      second = source(ctx, "second", "v1")

      assert {:ok, dest} = ExtGit.ensure_cloned(ctx.name, first, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["first"].commit
      assert ExtGit.cloned?(ctx.name, first, data_dir: ctx.data_dir)

      refute ExtGit.cloned?(ctx.name, second, data_dir: ctx.data_dir)

      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, second, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["second"].commit
      assert ExtGit.cloned?(ctx.name, second, data_dir: ctx.data_dir)
      refute ExtGit.cloned?(ctx.name, first, data_dir: ctx.data_dir)

      # Switching back to `extension` from `extension.git` checks out the first repository's commit again.
      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, first, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["first"].commit
    end

    test "a locator that differs only by trailing whitespace names another repository", ctx do
      first = source(ctx, "first", "v1")
      spaced = source(ctx, "spaced", "v1")

      assert {:ok, dest} = ExtGit.ensure_cloned(ctx.name, first, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["first"].commit
      refute ExtGit.cloned?(ctx.name, spaced, data_dir: ctx.data_dir)

      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, spaced, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["spaced"].commit
      refute ExtGit.cloned?(ctx.name, first, data_dir: ctx.data_dir)
    end

    test "an older checkout that recorded only its pin is checked against the configured repository",
         ctx do
      # What a checkout verified before the source was recorded holds: the pin alone.
      dest = ExtGit.extension_path(ctx.name, data_dir: ctx.data_dir)
      {_output, 0} = System.cmd("git", ["clone", "-q", ctx.repos["first"].url, dest])
      File.write!(Path.join([dest, ".git", "minga-verified-ref"]), "v1")

      second = source(ctx, "second", "v1")
      refute ExtGit.cloned?(ctx.name, second, data_dir: ctx.data_dir)

      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, second, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["second"].commit
    end

    test "an unpinned checkout of another repository is cloned again from the configured one",
         ctx do
      dest = ExtGit.extension_path(ctx.name, data_dir: ctx.data_dir)
      {_output, 0} = System.cmd("git", ["clone", "-q", ctx.repos["first"].url, dest])

      first = source(ctx, "first", nil)
      second = source(ctx, "second", nil)

      # The checkout of the configured repository is verified in place, with no clone.
      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, first, data_dir: ctx.data_dir)
      assert ExtGit.cloned?(ctx.name, first, data_dir: ctx.data_dir)
      refute ExtGit.cloned?(ctx.name, second, data_dir: ctx.data_dir)

      assert {:ok, ^dest} = ExtGit.ensure_cloned(ctx.name, second, data_dir: ctx.data_dir)
      assert checkout_head(dest) == ctx.repos["second"].commit
    end
  end
end
