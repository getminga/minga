defmodule MingaEditor.UI.Picker.PickerNextStepsSourcesTest do
  @moduledoc """
  What each picker source says and offers when nothing matches: project search, the switcher and file finder, diagnostics and the extension list.
  """

  use ExUnit.Case, async: true

  alias Minga.Project.Root
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Empty
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.ExtensionsDrawer
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.ProjectSearchSource
  alias MingaEditor.UI.Picker.Sources.Diagnostics
  alias MingaEditor.UI.Picker.SwitcherNextSteps

  defp rows(%Empty{rows: rows}), do: Enum.map(rows, &{&1.annotation, &1.label})
  defp steps(%Empty{rows: rows}), do: Enum.map(rows, fn %{id: {:next_step, step}} -> step end)

  describe "project search" do
    @tag :tmp_dir
    test "offers each wider search that the query's flags do not already cover", %{tmp_dir: dir} do
      {:ok, root} = Root.directory(dir)

      for {query, coverage, why, offered} <- [
            {"limit_lable", :visible, "Ignored and hidden files were skipped.",
             [
               {"-- -u", "Search ignored files too"},
               {"--hidden", "Search hidden files too"},
               {"-- -uu", "Search all files"}
             ]},
            {"limit_lable -- -u", :with_ignored, "Hidden files were skipped.",
             [{"--hidden", "Search hidden files too"}]},
            {"limit_lable -- --hidden", :with_hidden, "Ignored files were skipped.",
             [{"-- -u", "Search ignored files too"}]}
          ] do
        empty =
          ProjectSearchSource.empty(%{
            query: "",
            total: 0,
            context: %{project_query: query, project_search: {root, coverage, 12}}
          })

        assert empty.title == "No results in 12 files for “limit_lable”.", query
        assert empty.why == "#{why}\nKeep typing to change the query.\nRoot: #{root.path}", query
        assert rows(empty) == offered, query
        assert empty.typing?
      end
    end

    @tag :tmp_dir
    test "widening preserves the pattern, filters and root and does not repeat -u", %{
      tmp_dir: dir
    } do
      {:ok, root} = Root.directory(dir)

      empty =
        ProjectSearchSource.empty(%{
          query: "",
          total: 0,
          context: %{
            project_query: "limit_lable -- -u -g *.ex",
            project_search: {root, :with_ignored, 14}
          }
        })

      assert steps(empty) == [
               {:search, "limit_lable -- -u -g *.ex --hidden", root}
             ]
    end

    @tag :tmp_dir
    test "a scan that already included ignored and hidden files offers only to edit the search",
         %{
           tmp_dir: dir
         } do
      {:ok, root} = Root.directory(dir)

      for query <- ["limit_lable", "limit_lable -- -u -u", "limit_lable -- -u --hidden"] do
        empty =
          ProjectSearchSource.empty(%{
            query: "",
            total: 0,
            context: %{project_query: query, project_search: {root, :all, 20}}
          })

        assert empty.why ==
                 "Ignored and hidden files were included.\nKeep typing to change the query.\nRoot: #{root.path}"

        assert rows(empty) == [{"SPC s p", "Change the search"}]
        assert steps(empty) == [{:edit, query, root}]
      end
    end

    @tag :tmp_dir
    test "an unavailable scan count is not claimed as zero files", %{tmp_dir: dir} do
      {:ok, root} = Root.directory(dir)

      empty =
        ProjectSearchSource.empty(%{
          query: "limit",
          total: 0,
          context: %{project_query: "limit", project_search: {root, :all, nil}}
        })

      assert empty.title == "No results (file count unavailable) for “limit”."
      assert empty.typing?
      assert steps(empty) == [{:edit, "limit", root}]
    end

    test "says nothing without the search it was opened for" do
      assert ProjectSearchSource.empty(%{query: "", total: 0, context: nil}) == nil
    end
  end

  describe "the switcher and file finder" do
    test "a query that matches nothing offers to create the file, then to search the project for it" do
      empty =
        SwitcherNextSteps.empty("chrome_stat_test", SwitcherNextSteps.count(1, "open buffer"))

      assert empty.title == "Nothing matches “chrome_stat_test”."
      assert empty.why == "Searched 1 open buffer."

      assert rows(empty) == [
               {"new file", "Create chrome_stat_test"},
               {"SPC s p", "Search the project for chrome_stat_test"}
             ]

      assert steps(empty) == [
               {:create, "chrome_stat_test"},
               {:search_project, "chrome_stat_test"}
             ]
    end

    test "an empty query offers nothing, and each source counts what it searched" do
      assert SwitcherNextSteps.empty("  ", "3 open buffers") == nil

      assert BufferSource.empty(%{query: "zz", total: 3, context: nil}).why ==
               "Searched 3 open buffers."

      assert FileSource.empty(%{query: "zz", total: 1, context: nil}).why ==
               "Searched 1 file in this project."
    end
  end

  describe "the switcher's scope" do
    setup do
      dir = Minga.Test.TempDir.create!()
      File.mkdir_p!(Path.join(dir, "lib"))
      {:ok, root} = Root.directory(dir)
      %{root: root}
    end

    test "a project scan names its count, what it skipped and its root", %{root: root} do
      coverage = %{root: root, files: 1204, ignored: :skipped}
      empty = SwitcherNextSteps.switcher_empty("chrome_stat_test", {:project, coverage}, "lib")

      assert empty.why ==
               "Searched 1,204 files in this project. Ignored files were skipped.\nRoot: #{root.path}"

      assert steps(empty) == [
               {:create, "lib/chrome_stat_test"},
               {:search_project, "chrome_stat_test"},
               {:search_ignored, "chrome_stat_test"}
             ]
    end

    test "a typed folder is kept, and a scan with nothing to ignore offers no retry", %{
      root: root
    } do
      coverage = %{root: root, files: 2, ignored: :all}
      empty = SwitcherNextSteps.switcher_empty("test/x_test.exs", {:project, coverage}, "lib")

      assert empty.why == "Searched 2 files in this project.\nRoot: #{root.path}"

      assert rows(empty) == [
               {"new file", "Create test/x_test.exs"},
               {"SPC s p", "Search the project for test/x_test.exs"}
             ]
    end

    test "before the project's file list is ready, only the listed files were searched", %{
      root: root
    } do
      empty = SwitcherNextSteps.switcher_empty("zz", {:listed, 2, root, :project}, "")

      assert empty.why ==
               "Searched 2 listed files only; the project's file list is not ready.\nRoot: #{root.path}"

      assert steps(empty) == [{:create, "zz"}, {:search_project, "zz"}]
    end

    test "a failed rescan says it could not search ignored files and why, and offers no retry", %{
      root: root
    } do
      scope = {:failed, 2, root, :with_ignored, "Directory not found: #{root.path}"}
      empty = SwitcherNextSteps.switcher_empty("zz", scope, "lib")

      assert empty.why ==
               "Could not search ignored files: Directory not found: #{root.path}\nSearched 2 listed files only.\nRoot: #{root.path}"

      assert steps(empty) == [{:create, "lib/zz"}, {:search_project, "zz"}]
    end

    test "a failed inventory says it could not list the project's files", %{root: root} do
      empty = SwitcherNextSteps.switcher_empty("zz", {:failed, 1, root, :inventory, "boom"}, "")

      assert empty.why ==
               "Could not list the project's files: boom\nSearched 1 listed file only.\nRoot: #{root.path}"
    end

    test "a path the project refuses gets no Create row", %{root: root} do
      coverage = %{root: root, files: 2, ignored: :all}

      for query <- ["/etc/passwd", "../outside.ex"] do
        assert steps(SwitcherNextSteps.switcher_empty(query, {:project, coverage}, "")) ==
                 [{:search_project, query}]
      end
    end

    test "without a project it says only open buffers were searched and never offers a project" do
      empty = SwitcherNextSteps.switcher_empty("zz", {:listed, 1, nil, :projectless})

      assert empty.why ==
               "Searched 1 open buffer only.\nNo directory workspace active. Open a folder or switch project."

      assert steps(empty) == [{:command, :project_add}, {:command, :project_switch}]
    end
  end

  describe "diagnostics" do
    test "an empty list says no language server checks the file and offers to install one" do
      empty = Diagnostics.empty(%{query: "", total: 0, context: %{buffer: nil}})

      assert empty.title == "No problems in this file."
      assert empty.why == "No language server checks this file."

      assert rows(empty) == [
               {"SPC c l I", "Install a language server"},
               {"SPC c l i", "Show what ran"}
             ]

      refute empty.typing?
    end

    test "a query that matches no diagnostic keeps the prompt" do
      empty = Diagnostics.empty(%{query: "warn", total: 2, context: %{buffer: nil}})

      assert empty.title == "No problem matches “warn”."
      assert empty.typing?
    end
  end

  describe "extensions" do
    test "with none installed, offers documented discovery before configuration" do
      drawer = %ExtensionsDrawer{offer: 1, all_rows: [], rows: []}
      list = StructuredListBuilder.build_extensions(drawer, true)

      assert list.empty.title == "No extensions installed."
      assert list.empty.why == "Extensions add languages, tools and commands."

      assert Enum.map(list.empty.actions, &{&1.key, &1.label}) == [
               {"↩", "Browse documented extensions"},
               {"e", "Open your config"}
             ]
    end

    test "filtering to none keeps a quick action to return to all extensions" do
      sample = %{
        id: 1,
        name: :sample,
        group: :installed,
        install_stage: nil,
        status: :running,
        version: "v0.1.0",
        source: "path · sample",
        glyph: :done,
        tone: :success,
        edge_mark?: false,
        title: "sample",
        subtitle: "running · path · sample",
        meta: "v0.1.0",
        actions: [{"Config", "config"}]
      }

      drawer =
        %ExtensionsDrawer{offer: 1, all_rows: [sample], rows: [sample]}
        |> ExtensionsDrawer.set_filter(2, :failed)

      list = StructuredListBuilder.build_extensions(drawer, true)
      assert list.empty.title == "No matching extensions."
      assert Enum.map(list.empty.actions, &{&1.key, &1.label}) == [{"a", "Show all extensions"}]
    end
  end
end
