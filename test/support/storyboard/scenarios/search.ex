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
        recognize: fn model -> quickfix_drawer?(model) and is_nil(findings_drawer(model)) end,
        checks: [
          Check.new(
            "the focused drawer names the count and source and offers its keys",
            fn model ->
              drawer = Enum.find(model.ui.structured_lists, &(&1.surface_id == :quickfix))
              assert drawer.focused?
              assert drawer.title == "Quickfix"
              assert drawer.subtitle =~ ~r/^2 · from /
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

  @doc "Findings entries include echo notices that can appear in an otherwise resting editor."
  @spec findings_entries() :: [Entry.t()]
  def findings_entries do
    [
      Entry.built("search.command_findings",
        start: findings_start(),
        reach: "O note esc SPC z u",
        recognize: fn model ->
          quickfix_drawer?(model) and findings_drawer(model) != nil and
            not obsolete_findings?(model)
        end,
        checks: [
          Check.new(
            "Quickfix names the check and unsaved revision above the shifted rows",
            fn model ->
              drawer = findings_drawer(model)

              assert drawer.title == "Quickfix"

              assert drawer.subtitle =~
                       ~r/^2 · from Unfinished comments · review\.ex · revision [1-9]\d*$/

              assert drawer.selected_id == 1

              assert Enum.map(
                       Minga.RenderModel.UI.StructuredList.rows(drawer),
                       &{&1.title, &1.subtitle}
                     ) ==
                       [{"review.ex:4", "TODO"}, {"review.ex:7", "TODO"}]

              assert_focus(model, :quickfix)
            end
          )
        ]
      ),
      Entry.built("search.command_findings.obsolete",
        start: findings_start(),
        reach: "O note esc SPC z u ↩ rF SPC w j ↩",
        recognize: &obsolete_findings?/1,
        checks: [
          Check.new("an obsolete row explains why beside the prior revision", fn model ->
            assert findings_drawer(model) != nil
            assert_focus(model, :quickfix)

            assert_notice(
              model,
              "This Quickfix finding is obsolete. The buffer changed or closed",
              []
            )
          end)
        ]
      ),
      Entry.built("search.command_findings.empty",
        start: Keyword.put(findings_start(), :content, "# All notes are resolved\n"),
        reach: "SPC z u",
        recognize: fn model ->
          is_binary(model.echo) and
            String.contains?(model.echo, "Unfinished comments: 0 findings")
        end,
        checks: [
          Check.new(
            "the zero count names the check and file while the editor keeps focus",
            fn model ->
              refute Model.open?(model, :quickfix_drawer)
              assert_focus(model, :editor)

              assert_notice(
                model,
                "Unfinished comments: 0 findings in review.ex (revision 0)",
                []
              )
            end
          )
        ]
      ),
      Entry.built("search.command_findings.failed",
        start: findings_start(),
        reach: "O note esc SPC z u ↩ g g O failure esc SPC z u",
        recognize: fn model ->
          is_binary(model.echo) and
            String.contains?(model.echo, "failed: could not read the notes")
        end,
        checks: [
          Check.new(
            "the error keeps the title and revision of the last successful check",
            fn model ->
              assert findings_drawer(model).title == "Quickfix"

              assert findings_drawer(model).subtitle =~
                       ~r/^2 · from Unfinished comments · review\.ex · revision [1-9]\d*$/

              assert_focus(model, :editor)

              assert_notice(
                model,
                "Command storyboard_findings failed: could not read the notes",
                []
              )
            end
          )
        ]
      )
    ]
  end

  @spec findings_start() :: keyword()
  defp findings_start do
    [
      open: true,
      file_name: "review.ex",
      content: "# Intro\n# Notes\n# 雪 TODO\n# More notes\n# Last section\n# 雪 TODO\n",
      input_command: {:storyboard_findings, "SPC z u", &findings/1}
    ]
  end

  @spec findings(Minga.Config.CommandInput.t()) :: term()
  defp findings(input) do
    case Minga.API.content(input) do
      {:ok, text} ->
        lines = String.split(text, "\n")

        if String.contains?(hd(lines), "failure") do
          {:error, "could not read the notes"}
        else
          rows =
            for {line, index} <- Enum.with_index(lines),
                [{column, _}] <- Regex.scan(~r/\bTODO\b/u, line, return: :index) do
              %{line: index, column: column, message: "TODO"}
            end

          Minga.API.findings(input, "Unfinished comments", rows)
        end

      {:error, _reason} = error ->
        error
    end
  end

  @spec findings_drawer(Model.t()) :: Minga.RenderModel.UI.StructuredList.t() | nil
  defp findings_drawer(model) do
    Enum.find(model.ui.structured_lists, fn drawer ->
      drawer.surface_id == :quickfix and drawer.subtitle =~ "Unfinished comments"
    end)
  end

  @spec obsolete_findings?(Model.t()) :: boolean()
  defp obsolete_findings?(model),
    do:
      is_binary(model.echo) and String.contains?(model.echo, "This Quickfix finding is obsolete")

  @spec quickfix_drawer?(Model.t()) :: boolean()
  defp quickfix_drawer?(%Model{ui: %{structured_lists: lists}}) when is_list(lists) do
    match?(
      %{offer: offer, focused?: true} when offer > 0,
      Enum.find(lists, &(&1.surface_id == :quickfix))
    )
  end

  defp quickfix_drawer?(_model), do: false
end
