defmodule Minga.Test.Storyboard.Scenarios.Settings do
  @moduledoc "Registry entries for the `settings` journey."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `settings` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.pending("settings.extensions", 5792, "the extensions list in config order"),
      Entry.pending(
        "settings.extensions.installing",
        5792,
        "the extensions list shows each install's live stage"
      ),
      Entry.pending(
        "settings.extensions.install_output",
        5792,
        "Show output opens the installer's output for one extension"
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
end
