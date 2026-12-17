defmodule Minga.Test.Storyboard.Scenarios.Settings do
  @moduledoc "Registry entries for the `settings` journey."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.ExtensionFixtures
  alias Minga.Test.Storyboard.Model

  @doc "Every `settings` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("settings.extensions",
        start: [extensions: ExtensionFixtures.installed()],
        reach: "1 SPC h e l",
        recognize: &(extensions_list?(&1) and not installing_rows?(&1)),
        checks: [
          Check.new("every configured extension in config order, with its version", fn model ->
            assert model.picker_title == "Extensions"

            assert extension_rows(model) == [
                     {"minga_git_extended", "v0.9.1", ""},
                     {"minga_org", "v0.4.2", ""},
                     {"minga_hello", "v0.1.0", ""}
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
        # The failure's card was dismissed (esc), as the list is where you see each install's stage.
        reach: "1 esc SPC h e l",
        recognize: &(extensions_list?(&1) and installing_rows?(&1)),
        checks: [
          Check.new(
            "rows keep config order and show each install's stage; the title counts installing and failed",
            fn model ->
              assert extension_rows(model) == [
                       {"minga_git_extended", "v0.9.1", ""},
                       {"minga_org", "", "Compiling"},
                       {"minga_tools", "", "Waiting"},
                       {"minga_knowledge_graph", "", "Failed"},
                       {"minga_snippets", "", "Ready"},
                       {"minga_hello", "v0.1.0", ""}
                     ]

              assert Enum.map(model.ui.picker.items, & &1.status_tone) ==
                       [:none, :checking, :neutral, :error, :ready, :none]

              assert model.picker_title == "Extensions   ◌ 2 installing   ◆ 1 failed"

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
              drawer = model.ui.install_output_drawer
              assert drawer.name == "minga_knowledge_graph"
              assert {drawer.stage, drawer.stage_label} == {:failed, "Failed"}
              assert drawer.caption == "install output"
              assert drawer.hints == [{:retry, "r", "retry"}, {:close, "q", "close"}]
              assert match?(%{surface: :install_output}, model.focus)
              model
            end
          ),
          Check.new(
            "the installer's own lines from id 1, with the failing line marked and selected",
            fn model ->
              drawer = model.ui.install_output_drawer
              lines = :queue.to_list(drawer.lines)
              assert drawer.first_id == 1
              assert hd(lines) == "Resolving Hex dependencies..."
              assert drawer.marked != nil
              assert Enum.at(lines, drawer.marked - 1) =~ "** (Mix) httpc request failed"
              assert drawer.selected == drawer.marked
              refute drawer.follow?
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
              drawer = model.ui.install_output_drawer
              assert drawer.name == "minga_org"
              assert drawer.hints == [{:retry, "r", "retry"}, {:close, "q", "close"}]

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
        recognize: &Model.empty_picker?(&1, ~r/extensions/i, ~r/^No extensions/),
        checks: [
          Check.new("no extensions offers documented discovery before the config", fn model ->
            assert_empty_state(model,
              title: "No extensions installed.",
              description: "Extensions add languages, tools and commands.",
              actions: [{"↩", "Browse documented extensions"}, {"SPC f p", "Open your config"}]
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

              assert model.help_text =~ "extension :minga_git_extended, git:"
              assert model.help_text =~ "## Loading extensions"
              model |> assert_mode(:normal) |> assert_focus(:editor)
            end
          )
        ]
      )
    ]
  end

  @spec extensions_list?(Model.t()) :: boolean()
  defp extensions_list?(%Model{picker_title: "Extensions" <> _counts} = model),
    do: Model.picker_empty_title(model) == nil and match?([_ | _], extension_rows(model))

  defp extensions_list?(%Model{}), do: false

  @spec install_output?(Model.t()) :: boolean()
  defp install_output?(%Model{ui: %{install_output_drawer: %{offer: offer, name: title}}})
       when offer > 0,
       do: title == "minga_knowledge_graph"

  defp install_output?(%Model{}), do: false

  @spec install_output_of?(Model.t(), String.t()) :: boolean()
  defp install_output_of?(
         %Model{ui: %{install_output_drawer: %{offer: offer, name: title}}},
         name
       )
       when offer > 0,
       do: title == name

  defp install_output_of?(%Model{}, _name), do: false

  @spec failure_cards(Model.t()) :: [map()]
  defp failure_cards(%Model{ui: %{notifications: %{items: items}}}),
    do: Enum.filter(items, &String.ends_with?(&1.title, "failed to install"))

  defp failure_cards(%Model{}), do: []

  @spec installing_rows?(Model.t()) :: boolean()
  defp installing_rows?(model), do: Enum.any?(extension_rows(model), &(elem(&1, 2) != ""))

  # Each row as its name, its quiet value and its status chip.
  @spec extension_rows(Model.t()) :: [{String.t(), String.t(), String.t()}]
  defp extension_rows(%Model{ui: %{picker: %{visible?: true, items: items}}}),
    do: Enum.map(items, &{&1.label, &1.description, &1.status})

  defp extension_rows(%Model{}), do: []
end
