defmodule Minga.Test.Storyboard.Scenarios.Search do
  @moduledoc "Registry entries for the `search` journey: buffer search, project search, quickfix."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `search` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("search.buffer.no_results",
        reach: "1 /limit_lable ↩",
        recognize: fn model ->
          model.mode == :normal and not Model.open?(model, :minibuffer) and
            is_binary(model.echo) and model.echo =~ ~r/^No matches for/
        end,
        checks: [
          Check.new("the echo line says nothing matched and names the wider search", fn model ->
            refute Model.open?(model, :minibuffer)

            model
            |> assert_focus(:editor)
            |> assert_mode(:normal)
            |> assert_notice("No matches for “limit_lable” in this buffer", [
              {"SPC s p", "search the project"}
            ])
          end)
        ]
      ),
      Entry.built("search.project.no_results",
        start: [
          directory_workspace: true,
          project_search_files: [
            {"ignored.txt", "limit_lable\n"},
            {".hidden.txt", "limit_lable\n"},
            {".gitignore", "ignored.txt\n"}
          ],
          project_search_result: %{
            :default => {[], :visible, 9},
            "limit_lable -- -u" =>
              {[%{file: "ignored.txt", line: 1, col: 0, text: "limit_lable"}], :with_ignored, 10},
            "limit_lable -- --hidden" =>
              {[%{file: ".hidden.txt", line: 1, col: 0, text: "limit_lable"}], :with_hidden, 10},
            "limit_lable -- -uu" =>
              {[
                 %{file: "ignored.txt", line: 1, col: 0, text: "limit_lable"},
                 %{file: ".hidden.txt", line: 1, col: 0, text: "limit_lable"}
               ], :all, 11}
          }
        ],
        reach: "1 SPC s p limit_lable",
        recognize: &Model.empty_picker?(&1, ~r/search project/i, ~r/^No results/),
        checks: [
          Check.new(
            "no results say what was skipped and offer wider searches as rows",
            fn model ->
              assert_empty_state(model,
                title: "No results in 9 files for “limit_lable”.",
                actions: [
                  {"-- -u", "Search ignored files too"},
                  {"--hidden", "Search hidden files too"},
                  {"-- -uu", "Search all files"}
                ]
              )
            end
          ),
          Check.new(
            "the prompt keeps the keyboard, so typing edits the query",
            &assert_focus(&1, :picker)
          ),
          Check.new("the editable query, scope and guidance are in the offered model", fn model ->
            assert model.ui.picker.query == "limit_lable"

            assert model.ui.picker.empty.why =~
                     "Ignored and hidden files were skipped.\nKeep typing to change the query."

            assert model.ui.picker.empty.why =~ "Root: /"
            refute model.ui.picker.list_keys?
            model
          end)
        ]
      ),
      Entry.built("search.project",
        start: [
          directory_workspace: true,
          project_search_result:
            {[
               %{
                 file: "lib/ledger/search/project_search.ex",
                 line: 244,
                 col: 6,
                 text: "  def parse_rg_json_line(line) do"
               }
             ], :visible, 9}
        ],
        reach: "1 SPC s p parse_rg_json_line",
        recognize: fn model ->
          picker = model.ui.picker
          picker.visible? and picker.title =~ ~r/search project/i
        end,
        checks: [
          Check.new("ordinary matches keep the editable project search query", fn model ->
            assert model.ui.picker.query == "parse_rg_json_line"
            assert model.ui.picker.filtered_count == 1
            assert_focus(model, :picker)
          end)
        ]
      ),
      Entry.built("search.quickfix",
        start: [file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"]],
        reach: "1 SPC SPC retry ⌃q",
        recognize: &quickfix_drawer?/1,
        checks: [
          Check.new(
            "the focused drawer names the count and source and offers its keys",
            fn model ->
              drawer = Enum.find(model.ui.structured_lists, &(&1.surface_id == :quickfix))
              assert drawer.focused?
              assert drawer.title =~ ~r/^Quickfix 2 · from /
              assert drawer.selected_id == 1

              assert drawer
                     |> Minga.RenderModel.UI.StructuredList.rows()
                     |> Enum.map(& &1.title)
                     |> Enum.sort() ==
                       ["lib/retry_one.ex:1", "lib/retry_two.ex:1"]

              assert_focus(model, :quickfix)
            end
          )
        ]
      ),
      Entry.built("search.buffer",
        reach: "1 /",
        recognize: &(&1.mode == :search and not Model.open?(&1, :which_key))
      )
    ]
  end

  @spec quickfix_drawer?(Model.t()) :: boolean()
  defp quickfix_drawer?(%Model{ui: %{structured_lists: lists}}) when is_list(lists) do
    match?(
      %{offer: offer, focused?: true} when offer > 0,
      Enum.find(lists, &(&1.surface_id == :quickfix))
    )
  end

  defp quickfix_drawer?(_model), do: false
end
