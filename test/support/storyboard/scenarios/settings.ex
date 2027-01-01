defmodule Minga.Test.Storyboard.Scenarios.Settings do
  @moduledoc "Registry entries for the `settings` journey."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.RenderModel.UI.StructuredList
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.ExtensionFixtures
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit

  @command_id "Minga.Config.command/3"
  @command_options_id "Minga.Config.command/4"
  @extension_command_id "Minga.Extension.Editor.command/3"
  @restart_prerequisite "Restart Minga to install or change extension code"

  @doc "Every `settings` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    describe_function_clicks = [
      {:gui_action, {:empty_state_activate, "recent-1"}},
      {:gui_action, {:execute_command, "which_key_open"}},
      {:gui_action, {:which_key_press, "SPC", ?h, 0}},
      {:gui_action, {:which_key_press, "SPC h", ?f, 0}}
    ]

    apropos_clicks =
      List.replace_at(
        describe_function_clicks,
        -1,
        {:gui_action, {:which_key_press, "SPC h", ?a, 0}}
      )

    [
      Entry.built("settings.describe_function",
        reach: "1 SPC h f Minga.Config.command",
        click_reach: describe_function_clicks,
        recognize: &(Model.open?(&1, :picker) and &1.picker_title == "Describe function"),
        checks: [
          Check.new(
            "the qualified name offers both supported macro arities and no fuzzy matches",
            fn model ->
              assert %{
                       items: [
                         %{
                           label: @command_id,
                           group: "Supported configuration",
                           annotation: "macro"
                         },
                         %{
                           label: @command_options_id,
                           group: "Supported configuration",
                           annotation: "macro"
                         }
                       ],
                       row_layout: :aligned_rail
                     } = model.ui.picker

              model
            end
          )
        ]
      ),
      Entry.built("settings.command_reference",
        reach: "1 SPC h f #{@command_id} ↩",
        click_reach:
          describe_function_clicks ++ [{:picker_query, @command_id}, {:picker_item, @command_id}],
        recognize: fn
          %Model{help_text: "# " <> @command_id <> "\n" <> _rest} -> true
          _model -> false
        end,
        checks: [
          Check.new("the read-only Help split shows the macro and complete example", fn model ->
            assert Enum.any?(
                     Model.modeline_segments(model),
                     &(&1.id == :filename and &1.text == "*Help* [RO]")
                   )

            assert model.help_text =~ "Supported macro for `config.exs`."
            assert model.help_text =~ "use Minga.Config"
            assert model.help_text =~ "command :count_nonblank"
            assert model.help_text =~ "Minga.API.message(\"No active buffer\")"
            model
          end)
        ]
      ),
      Entry.built("settings.command_help",
        reach: "1 SPC h a command",
        click_reach: apropos_clicks,
        recognize: &(Model.open?(&1, :picker) and &1.picker_title == "Apropos"),
        checks: [
          Check.new(
            "operation rows identify the different authoring contexts and restart prerequisite",
            fn model ->
              assert %{items: [config | _] = items, row_layout: :inline} = model.ui.picker

              assert Enum.any?(
                       items,
                       &match?(%{label: @command_options_id, status: "Config"}, &1)
                     )

              assert %{
                       label: @command_id,
                       group: "Help reference",
                       status: "Config",
                       description: ""
                     } =
                       config

              assert Enum.any?(items, fn item ->
                       item.label == @extension_command_id and item.group == "Help reference" and
                         item.status == "Extension" and item.description =~ @restart_prerequisite
                     end)

              model
            end
          )
        ]
      ),
      Entry.built("settings.live_command_help",
        reach: "1 SPC h c describe_bindings ↩",
        click_reach:
          List.replace_at(apropos_clicks, -1, {:gui_action, {:which_key_press, "SPC h", ?c, 0}}) ++
            [{:picker_query, "describe_bindings"}, {:picker_item, "Describe bindings"}],
        recognize: fn
          %Model{help_text: "# Command: describe_bindings\n" <> _rest} -> true
          _ -> false
        end,
        checks: [
          Check.new(
            "a registered command describes the effective shortcut and dispatch eligibility",
            fn model ->
              assert Enum.any?(
                       Model.modeline_segments(model),
                       &(&1.id == :filename and &1.text == "*Help* [RO]")
                     )

              assert model.help_text =~ "Origin:      Built-in"
              assert model.help_text =~ "Keybinding:  SPC h b"
              assert model.help_text =~ "Dispatch:    Eligible in this context"
              assert model.help_text =~ "Minga.Config.advise/3"
              model
            end
          )
        ]
      ),
      Entry.built("settings.extension_command_reference",
        reach: "1 SPC h a #{@extension_command_id} ↩",
        click_reach:
          apropos_clicks ++
            [{:picker_query, @extension_command_id}, {:picker_item, @extension_command_id}],
        recognize: fn
          %Model{help_text: "# " <> @extension_command_id <> "\n" <> _rest} -> true
          _model -> false
        end,
        checks: [
          Check.new(
            "Help describes the extension command and gives the restart prerequisite",
            fn model ->
              assert Enum.any?(
                       Model.modeline_segments(model),
                       &(&1.id == :filename and &1.text == "*Help* [RO]")
                     )

              assert model.help_text =~ @restart_prerequisite
              assert model.help_text =~ "execute:"
              model
            end
          )
        ]
      ),
      Entry.built("settings.extensions",
        start: [extensions: ExtensionFixtures.installed()],
        reach: "1 SPC h e l",
        recognize: &(extensions_list?(&1) and not installing_rows?(&1)),
        checks: [
          Check.new("every configured extension in config order, with its version", fn model ->
            drawer = Model.extensions_drawer(model)
            assert drawer.title == "Extensions"
            assert match?(%{surface: :snapshot_drawer}, model.focus)

            assert extension_rows(model) == [
                     {"minga_git_extended", "v0.9.1"},
                     {"minga_org", "v0.4.2"},
                     {"minga_hello", "v0.1.0"}
                   ]

            model
          end)
        ]
      ),
      Entry.built("settings.extensions.installing",
        start: [
          extensions: ExtensionFixtures.installing(),
          extension_installs: [
            pending: [:minga_org, :minga_tools, :minga_knowledge_graph, :minga_snippets],
            script: ExtensionFixtures.installing_script()
          ]
        ],
        # Dismiss the failure card, then select that install in the list for Output and Retry.
        reach: "1 esc SPC h e l j j",
        recognize: &(extensions_list?(&1) and installing_rows?(&1)),
        checks: [
          Check.new(
            "rows are grouped by installing, failed, and installed; the header counts installing and failed",
            fn model ->
              drawer = Model.extensions_drawer(model)

              assert extension_rows(model) == [
                       {"minga_org", "Compiling"},
                       {"minga_tools", "Waiting"},
                       {"minga_knowledge_graph", "Failed"},
                       {"minga_git_extended", "v0.9.1"},
                       {"minga_snippets", "Ready"},
                       {"minga_hello", "v0.1.0"}
                     ]

              item_rows =
                Enum.reject(drawer.rows, &(Bitwise.band(&1.flags, 0x80) != 0))

              header_titles =
                drawer.rows
                |> Enum.filter(&(Bitwise.band(&1.flags, 0x80) != 0))
                |> Enum.map(& &1.title)

              assert header_titles == ["Installing", "Failed", "Installed"]

              assert Enum.map(item_rows, &{&1.glyph, &1.tone}) == [
                       {:working, :muted},
                       {:waiting, :muted},
                       {:failed, :error},
                       {:done, :success},
                       {:done, :success},
                       {:done, :success}
                     ]

              assert drawer.subtitle == "◌ 2 installing · ◆ 1 failed"

              model
            end
          )
        ]
      ),
      Entry.built("settings.extensions.install_output",
        start: [
          extensions: [minga_knowledge_graph: :hex],
          extension_installs: [
            pending: [:minga_knowledge_graph],
            script: ExtensionFixtures.failed_install_script()
          ]
        ],
        # Show output on the failed install's card.
        reach: "1 SPC ! o",
        recognize: &install_output?/1,
        checks: [
          Check.new(
            "the header names the extension and its failed stage, and the footer offers r retry and q close",
            fn model ->
              drawer = Model.install_output_drawer(model)
              assert drawer.title == "minga_knowledge_graph"
              assert {drawer.status, drawer.status_label} == {:error, "Failed"}
              assert drawer.footer_caption == "install output"

              assert Enum.map(drawer.controls, &{&1.action_id, &1.key, &1.label}) == [
                       {"retry", "r", "retry"},
                       {"close", "q", "close"}
                     ]

              assert match?(%{surface: :install_output}, model.focus)
              model
            end
          ),
          Check.new(
            "the installer's own lines from id 1, with the failing line marked and selected",
            fn model ->
              drawer = Model.install_output_drawer(model)
              {:install_output, source} = drawer.rows
              lines = :queue.to_list(source.lines)
              assert source.first_id == 1
              assert hd(lines) == "Resolving Hex dependencies..."
              assert drawer.marked_id > 0
              assert Enum.at(lines, drawer.marked_id - 1) =~ "** (Mix) httpc request failed"
              assert drawer.selected_id == drawer.marked_id
              assert Bitwise.band(drawer.flags, 0x08) == 0
              model
            end
          )
        ]
      ),
      Entry.built("settings.extensions.install_output_with_card",
        start: [
          extensions: [minga_knowledge_graph: :hex, minga_org: :hex],
          extension_installs: [
            pending: [:minga_knowledge_graph, :minga_org],
            script: ExtensionFixtures.two_failed_installs_script()
          ]
        ],
        # Show output on the newest card, minga_org's; minga_knowledge_graph's card stays.
        reach: "1 SPC ! o",
        recognize: &(install_output_of?(&1, "minga_org") and failure_cards(&1) != []),
        checks: [
          Check.new(
            "the drawer shows minga_org's output while minga_knowledge_graph's card stays open with its own Retry and Show output",
            fn model ->
              drawer = Model.install_output_drawer(model)
              assert drawer.title == "minga_org"

              assert Enum.map(drawer.controls, &{&1.action_id, &1.key, &1.label}) == [
                       {"retry", "r", "retry"},
                       {"close", "q", "close"}
                     ]

              assert [card] = failure_cards(model)
              assert card.title == "minga_knowledge_graph failed to install"
              assert Enum.map(card.actions, & &1.label) == ["Retry", "Show output"]
              model
            end
          )
        ]
      ),
      Entry.built("settings.extensions.none",
        reach: "1 SPC h e l",
        recognize: &extensions_empty?/1,
        checks: [
          Check.new("no extensions offers documented discovery before the config", fn model ->
            assert_empty_state(model,
              title: "No extensions installed.",
              description: "Extensions add languages, tools and commands.",
              actions: [{"↩", "Browse documented extensions"}, {"e", "Open your config"}]
            )
          end)
        ]
      ),
      Entry.built("settings.extensions.discovery",
        reach: "1 SPC h e l ↩",
        recognize: fn
          %Model{help_text: <<"# Optional extensions\n", _::binary>>} -> true
          _model -> false
        end,
        checks: [
          Check.new(
            "the discovery page explains opt-in configuration in read-only Help",
            fn model ->
              assert Enum.any?(
                       Model.modeline_segments(model),
                       &(&1.id == :filename and &1.text == "*Help* [RO]")
                     )

              assert model.help_text =~
                       "not a list of your installed extensions or a live package catalogue"

              assert model.help_text =~
                       ~s(extension :minga_git_extended, hex: "minga_git_extended")

              assert model.help_text =~ "## Loading extensions"
              model |> assert_mode(:normal) |> assert_focus(:editor)
            end
          )
        ]
      )
    ]
  end

  @spec extensions_list?(Model.t()) :: boolean()
  defp extensions_list?(%Model{} = model) do
    case Model.extensions_drawer(model) do
      %{title: "Extensions", empty: nil, rows: [_ | _]} -> true
      _other -> false
    end
  end

  @spec extensions_empty?(Model.t()) :: boolean()
  defp extensions_empty?(%Model{} = model) do
    case Model.extensions_drawer(model) do
      %{title: "Extensions", empty: %{title: title}} -> title =~ ~r/^No extensions/
      _other -> false
    end
  end

  @doc "A real extension sidebar opened from the Sidebars picker, before and after reordering."
  @spec sidebar_entries() :: [Entry.t()]
  def sidebar_entries do
    start = [
      initial_file: true,
      extensions: [release_checks_storyboard: {:module, StoryboardReleaseChecks}],
      fixture_extension: StoryboardReleaseChecks
    ]

    reach = "SPC o s release ↩"

    click_reach = [
      {:gui_action, {:execute_command, "which_key_open"}},
      {:gui_action, {:which_key_press, "SPC", ?o, 0}},
      {:gui_action, {:which_key_press, "SPC o", ?s, 0}},
      {:picker_item, "Release checks"}
    ]

    for {id, keys, clicks, selected, row_order} <- [
          {"settings.extension_sidebar", reach, click_reach, "Package build",
           ["Unit tests", "Package build", "Release artifacts"]},
          {"settings.extension_sidebar.reordered", reach <> " j r",
           click_reach ++
             [
               {:extension_sidebar_action, "visit", "Release artifacts"},
               {:extension_sidebar_action, "sort_checks", nil}
             ], "Release artifacts", ["Package build", "Release artifacts", "Unit tests"]}
        ] do
      Entry.built(id,
        start: start,
        reach: keys,
        click_reach: clicks,
        recognize: &release_checks?(&1, selected, row_order),
        checks: [
          Check.new("selection and active row remain visually distinct", &check_release_checks/1)
        ]
      )
    end
  end

  @spec release_checks?(Model.t(), String.t(), [String.t()]) :: boolean()
  defp release_checks?(model, selected, row_order) do
    case Model.extension_sidebar(model) do
      %{title: "Release checks", focused?: true, selected_id: selected_id, rows: rows} ->
        Enum.map(rows, & &1.title) == ["Verification" | row_order] and
          match?(%{title: ^selected}, Enum.find(rows, &(&1.id == selected_id)))

      _other ->
        false
    end
  end

  @spec check_release_checks(Model.t()) :: Model.t()
  defp check_release_checks(model) do
    list = Model.extension_sidebar(model)
    assert list.placement == :sidebar
    assert list.subtitle == "Release candidate"
    assert list.footer_caption == "3 checks"

    assert [
             %{kind: :toolbar, action_id: "sort_checks", label: "Sort checks"},
             %{kind: :toolbar, action_id: "select_prev", label: "Previous check"},
             %{kind: :toolbar, action_id: "select_next", label: "Next check"}
           ] = list.controls

    assert [%{action_id: "close", key: "", accessibility_label: "Close Release checks"}] =
             list.hints

    assert [heading | rows] = list.rows
    assert heading.title == "Verification"
    assert heading.flags == StructuredList.row_section_header()
    assert list.selected_id != list.current_id

    assert %{title: "Unit tests", meta: "42 passed"} =
             Enum.find(rows, &(&1.id == list.current_id))

    assert %{subtitle: "Archives and checksums", meta: "3 files"} =
             Enum.find(rows, &(&1.title == "Release artifacts"))

    model
  end

  @doc "The panel pair is narrower than the resting editor or Home scene."
  @spec panel_entries() :: [Entry.t()]
  def panel_entries do
    for {id, variant, status, check} <- [
          {"settings.extension_panels", :initial, "Ready",
           "both cards offer Refresh and display an unavailable control"},
          {"settings.extension_panels.refreshed", :refreshed, "Refreshed",
           "the reopened build panel changes without changing the release panel"}
        ] do
      Entry.built(id,
        start: [
          initial_file: true,
          extensions: [build_health_storyboard: {:module, StoryboardBuildHealth}],
          panel_fixture: variant
        ],
        reach: "",
        recognize: &panels_show?(&1, status),
        checks: [Check.new(check, &check_panel_controls/1)]
      )
    end
  end

  @spec panels_show?(Model.t(), String.t()) :: boolean()
  defp panels_show?(%Model{ui: %{popover_cards: cards}} = model, status) do
    with true <- Edit.plain?(model),
         %{blocks: blocks} <- Enum.find(cards, &(&1.title == "Build health")),
         %{placement: :dock_right} <- Enum.find(cards, &(&1.title == "Release checklist")) do
      Enum.any?(blocks, &(&1.cells == ["Package", status]))
    else
      _ -> false
    end
  end

  @spec check_panel_controls(Model.t()) :: Model.t()
  defp check_panel_controls(%Model{ui: %{popover_cards: cards}} = model) do
    assert [build, release] =
             cards
             |> Enum.filter(&(&1.surface_id == :extension_panel))
             |> Enum.sort_by(& &1.title)

    assert build.offer != release.offer

    assert Enum.map(build.actions, &{&1.action_id, &1.label}) == [
             {"refresh", "Refresh build"},
             {"", "Run tests"}
           ]

    assert Enum.map(release.actions, &{&1.action_id, &1.label}) == [
             {"refresh", "Check release"},
             {"", "Deploy"}
           ]

    model
  end

  @spec install_output?(Model.t()) :: boolean()
  defp install_output?(%Model{} = model) do
    install_output_of?(model, "minga_knowledge_graph")
  end

  @spec install_output_of?(Model.t(), String.t()) :: boolean()
  defp install_output_of?(%Model{} = model, name) do
    match?(%{offer: offer, title: ^name} when offer > 0, Model.install_output_drawer(model))
  end

  @spec failure_cards(Model.t()) :: [map()]
  defp failure_cards(%Model{ui: %{notifications: %{items: items}}}),
    do: Enum.filter(items, &String.ends_with?(&1.title, "failed to install"))

  defp failure_cards(%Model{}), do: []

  @spec installing_rows?(Model.t()) :: boolean()
  defp installing_rows?(model) do
    case Model.extensions_drawer(model) do
      %{subtitle: subtitle} -> subtitle != ""
      nil -> false
    end
  end

  # Each row as its name and its right-hand meta label (version or install stage).
  @spec extension_rows(Model.t()) :: [{String.t(), String.t()}]
  defp extension_rows(%Model{} = model) do
    case Model.extensions_drawer(model) do
      %{rows: rows} when is_list(rows) ->
        rows
        |> Enum.reject(&(Bitwise.band(&1.flags, 0x80) != 0))
        |> Enum.map(&{&1.title, &1.meta})

      _other ->
        []
    end
  end
end
