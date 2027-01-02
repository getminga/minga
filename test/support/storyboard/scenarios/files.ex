defmodule Minga.Test.Storyboard.Scenarios.Files do
  @moduledoc "Registry entries for the `files` journey: the switcher, the file tree and file lists."

  import ExUnit.Assertions, only: [assert: 1]
  import Minga.Test.Storyboard.Assertions

  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Buffer.EditSource
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Session

  @index_ready "Workspace index is ready."
  @snippets_reloaded "Snippet definitions reloaded."
  @git_warning "Could not refresh Git status. Try opening Git status again."
  @lsp_failure """
  elixir-ls failed to start
  ** (ErlangError) Erlang error: :enoent
      (elixir 1.20.5) lib/system.ex:1121: System.cmd/3
      (minga 0.1.0) lib/minga/lsp/client.ex:212: Minga.LSP.Client.start_server/1\
  """
  @index_ready_event %LogMessageEvent{
    level: :info,
    text: @index_ready,
    occurred_at: ~U[2026-01-01 09:41:02Z]
  }

  @doc "Every `files` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("files.switcher",
        start: [
          minga: {:thinking, :in_file},
          file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"],
          # Your unsaved edit in another open file, seeded so it does not race the file opening.
          review_neighbor:
            {"lib/ledger/workspace/root.ex",
             [Session.fixture_edit("lib/ledger/workspace/root.ex", 0, "Root", "RootKind", :user)]},
          review_task: [id: "limits", title: "Update the usage limit"],
          review_edits: [
            Session.fixture_edit(
              Session.default_file(),
              380,
              ~S'"#{label} timed out"',
              ~S'"#{label} timed out after #{div(@search_timeout_ms, 1000)} s"',
              EditSource.minga("limits", "guard")
            )
          ]
        ],
        # Two files visited; ⌃T pins one found by name, then backspace clears the query.
        # Pinning by name keeps the reach independent of how two visits in the same second are ordered.
        reach:
          "SPC SPC retry_one ↩ SPC SPC retry_two ↩ SPC , retry_two ⌃t" <>
            String.duplicate(" ⌫", 9),
        recognize: &switcher?/1,
        checks: [
          Check.new(
            "Pinned, Changed and Recent come in that order, Minga's changes inside Changed under their task",
            fn model ->
              assert switcher_sections(model) == [
                       {"Pinned", nil, "retry_two.ex", "SPC 1"},
                       {"Changed", nil, "root.ex", "unsaved"},
                       {"Changed", "Minga · Update the usage limit · Working",
                        "project_search.ex", "1 change · unsaved"},
                       {"Recent", nil, "retry_one.ex", "now"}
                     ]

              model
            end
          ),
          Check.new(
            "the prompt keeps the keyboard, so typing edits the query",
            &assert_focus(&1, :picker)
          )
        ]
      ),
      Entry.built("files.switcher.no_match",
        # A rooted project with several files and an ignored file that matches: the inventory leaves it out, so only the wider rescan finds it.
        start: [
          file_picker_inventory: [
            "lib/ledger/search/chrome_state.ex",
            "lib/ledger/search/query.ex",
            "test/ledger/search/query_test.exs"
          ],
          project_search_files: [{"generated/chrome_stat_test.ex", "# generated\n"}],
          project_search_result: %{
            :default =>
              {[%{file: "generated/chrome_stat_test.ex", line: 1, col: 0, text: "# generated"}],
               :with_ignored, 4}
          }
        ],
        reach: "1 SPC , chrome_stat_test",
        recognize: &switcher_no_match?/1,
        checks: [
          Check.new(
            "no match names the root, what was covered and a path-specific create, project search and ignored rescan",
            fn model ->
              assert_empty_state(model,
                title: "Nothing matches “chrome_stat_test”.",
                actions: [
                  {"new file", "Create lib/ledger/search/chrome_stat_test"},
                  {"SPC s p", "Search the project for chrome_stat_test"},
                  {"rescan", "Search ignored files too"}
                ]
              )

              assert [
                       "Searched 3 files in this project. Ignored files were skipped.",
                       "Root: /" <> _root
                     ] = String.split(model.ui.picker.empty.why, "\n")

              model
            end
          ),
          Check.new(
            "the prompt keeps the keyboard, so typing edits the query",
            &assert_focus(&1, :picker)
          )
        ]
      ),
      Entry.built("files.tree.empty",
        # A folder you just made beside the open file: dirs sort first, so it is the row above the file.
        start: [empty_dirs: ["lib/ledger/search/adapters"]],
        reach: "1 SPC o p k .",
        recognize: &(Model.open?(&1, :file_tree) and &1.ui.file_tree.status == :empty),
        checks: [
          Check.new(
            "an empty folder says so and offers a new file or folder in the tree's own keys",
            fn model ->
              assert_empty_state(model,
                title: "adapters/ is empty.",
                description: "Make the first file or folder here.",
                actions: [{"a", "New file"}, {"A", "New folder"}]
              )
            end
          ),
          Check.new(
            "the tree keeps the keyboard and the first creation step is selected",
            fn model ->
              assert model.ui.file_tree.empty.selected == 0

              assert model.ui.file_tree.close_hint == %Minga.RenderModel.UI.EmptyList.Action{
                       id: "tree_close:#{model.ui.file_tree.generation}",
                       key: "q",
                       label: "close"
                     }

              assert_focus(model, :file_tree)
            end
          )
        ]
      ),
      Entry.built("files.messages",
        start: [
          initial_file: true,
          log_messages: [
            @index_ready_event,
            %LogMessageEvent{
              level: :debug,
              text: "Reused the workspace index cache.",
              occurred_at: ~U[2026-01-01 09:41:03Z]
            },
            %LogMessageEvent{
              level: :info,
              text: @snippets_reloaded,
              occurred_at: ~U[2026-01-01 09:41:04Z]
            },
            %LogMessageEvent{
              level: :warning,
              text: @git_warning,
              occurred_at: ~U[2026-01-01 09:41:09Z]
            },
            %LogMessageEvent{
              level: :error,
              subsystem: :lsp,
              text: @lsp_failure,
              occurred_at: ~U[2026-01-01 09:41:12Z]
            }
          ]
        ],
        reach: "SPC b m",
        click_reach: output_click_path(?m),
        recognize: &output_title?(&1, "Messages"),
        checks: [
          Check.new(
            "opens one focused list, excludes debug, and follows its newest row",
            fn model ->
              assert_focus(model, :output)
              list = Model.output_drawer(model)
              {:output, source} = list.rows
              {level_mask, _sub_mask, query} = source.filter
              assert %{focused?: true} = list
              assert level_mask == 14
              assert query == ""
              assert Bitwise.band(list.flags, 0x08) != 0

              rows = Minga.RenderModel.UI.StructuredList.output_rows_since(source, 0)
              [lsp_title, lsp_subtitle] = :binary.split(@lsp_failure, "\n")

              assert [
                       %{title: @index_ready, meta: "09:41:02"},
                       %{title: @snippets_reloaded, meta: "09:41:04"},
                       %{title: @git_warning, meta: "09:41:09"},
                       %{
                         title: ^lsp_title,
                         subtitle: ^lsp_subtitle,
                         meta: "09:41:12",
                         badge: "LSP",
                         id: latest
                       }
                     ] = rows

              assert list.selected_id == latest
            end
          ),
          Check.new(
            "names its filters in words and offers no reset at the defaults",
            fn model ->
              list = Model.output_drawer(model)
              assert Bitwise.band(list.flags, 0x80) == 0
              assert Enum.any?(list.controls, &(&1.value == "Info and up"))
              assert Enum.any?(list.controls, &(&1.value == "All sources"))
            end
          )
        ]
      ),
      Entry.built("files.warnings",
        start: [initial_file: true, log_messages: [@index_ready_event]],
        reach: "SPC b W",
        click_reach: output_click_path(?W),
        recognize: &output_title?(&1, "Warnings"),
        checks: [
          Check.new(
            "keeps focus in the empty warnings list and hides informational output",
            fn model ->
              assert_focus(model, :output)
              list = Model.output_drawer(model)
              {:output, source} = list.rows
              {level_mask, _sub_mask, query} = source.filter
              assert list.focused?
              assert level_mask == 12
              assert query == ""
              assert list.selected_id == 0
              assert Bitwise.band(list.flags, 0x80) == 0
              assert Enum.any?(list.controls, &(&1.value == "Warnings and errors"))
              assert Minga.RenderModel.UI.StructuredList.output_rows_since(source, 0) == []
            end
          )
        ]
      ),
      Entry.built("files.file_list",
        start: [file_picker_inventory: for(index <- 1..12, do: "lib/retry_#{index}.ex")],
        reach: "1 SPC SPC retry ⌃. E",
        recognize: &file_list?/1,
        checks: [
          Check.new(
            "the export leaves the picker and teaches selection on the actual result list",
            fn model ->
              assert_focus(model, :editor)

              assert Enum.any?(Model.modeline_segments(model), fn segment ->
                       segment.id == :result_list_hint and
                         segment.text =~ "retry · 12 · Select rows: V then g."
                     end)

              model
            end
          )
        ]
      ),
      Entry.built("files.file_list.selection",
        start: [file_picker_inventory: for(index <- 1..12, do: "lib/retry_#{index}.ex")],
        reach: "1 SPC SPC retry ⌃. E g g V j j g .",
        recognize:
          &match?(%Model{ui: %{act_menu: %{title: "Selection · 3 of 12 in *file-list*"}}}, &1),
        checks: [
          Check.new("the three selected file rows offer only supported actions", fn model ->
            assert %{
                     title: "Selection · 3 of 12 in *file-list*",
                     lead: [%{label: "Open 3 files"}],
                     rows: rows
                   } =
                     model.ui.act_menu

            assert Enum.map(rows, & &1.label) == [
                     "Open 3 in splits",
                     "Ask Minga about 3 files",
                     "Send 3 to quickfix",
                     "Copy 3 paths"
                   ]

            assert_focus(model, :act_menu)
          end)
        ]
      ),
      Entry.built("files.project_find",
        start: [file_picker_inventory: ["lib/retry_one.ex", "lib/retry_two.ex"]],
        reach: "1 SPC SPC",
        # Mode pill, then the Find file in project row.
        click_reach: [
          {:gui_action, {:empty_state_activate, "recent-1"}},
          {:gui_action, {:execute_command, "which_key_open"}},
          {:gui_action, {:which_key_press, "SPC", ?\s, 0}}
        ],
        recognize:
          &(Model.open?(&1, :picker) and not Model.open?(&1, :act_menu) and
              &1.picker_title =~ ~r/find file/i)
      )
    ]
  end

  @spec output_click_path(non_neg_integer()) :: [Minga.Test.Storyboard.Session.click()]
  defp output_click_path(key) do
    [
      {:gui_action, {:execute_command, "which_key_open"}},
      {:gui_action, {:which_key_press, "SPC", ?b, 0}},
      {:gui_action, {:which_key_press, "SPC b", key, 0}}
    ]
  end

  @spec output_title?(Model.t(), String.t()) :: boolean()
  defp output_title?(%Model{} = model, title) do
    match?(%{offer: offer, title: ^title} when offer > 0, Model.output_drawer(model))
  end

  @sections ["Pinned", "Changed", "Recent"]

  @spec switcher?(Model.t()) :: boolean()
  # The switcher presents as `:switcher`; SPC SPC's Find file is a popup with the same title.
  # It stays recognized without rows (no project and nothing open), but not under its own act menu or its no-match state.
  defp switcher?(
         %Model{ui: %{picker: %{visible?: true, empty: nil, presentation: :switcher}}} = model
       ) do
    model.picker_title =~ ~r/find file/i and not Model.open?(model, :act_menu)
  end

  defp switcher?(%Model{}), do: false

  @spec section?(String.t()) :: boolean()
  defp section?(group), do: group in @sections

  # The switcher's no-match sits in the bottom drawer; Find file's (`SPC f f`) is a popup with the same title.
  @spec switcher_no_match?(Model.t()) :: boolean()
  defp switcher_no_match?(%Model{ui: %{picker: %{presentation: :switcher}}} = model),
    do: Model.empty_picker?(model, ~r/find file/i, ~r/^Nothing matches/)

  defp switcher_no_match?(%Model{}), do: false

  # The section rows, as {section, task sub-header or nil, file name, annotation}; a row's label leads with its file icon.
  @spec switcher_sections(Model.t()) :: [{String.t(), String.t() | nil, String.t(), String.t()}]
  defp switcher_sections(%Model{ui: %{picker: %{items: items}}}) do
    for %{group: group, subgroup: subgroup, label: label, annotation: annotation} <- items,
        section?(group) do
      {group, if(subgroup != "", do: subgroup),
       label |> String.split(" ", parts: 2) |> List.last(), annotation}
    end
  end

  @spec file_list?(Model.t()) :: boolean()
  defp file_list?(
         %Model{focus: %{surface: :editor}, ui: %{status_bar: %{data: %{file: %{name: name}}}}} =
           model
       ) do
    name == "*file-list* [RO]" and
      Enum.any?(Model.modeline_segments(model), &(&1.id == :result_list_hint))
  end

  defp file_list?(%Model{}), do: false
end
