defmodule Minga.Test.Storyboard.Scenarios.Errors do
  @moduledoc "Registry entries for the `errors` journey: crash notices, error cards and persistent problems."

  import ExUnit.Assertions

  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model

  @doc "Every `errors` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("errors.extension_install_failed",
        start: [
          extensions: [minga_knowledge_graph: :hex],
          extension_installs: [
            pending: [:minga_knowledge_graph],
            script: Minga.Test.Storyboard.ExtensionFixtures.failed_install_script()
          ]
        ],
        reach: "1",
        recognize: &recovery_visible?(&1, "minga_knowledge_graph failed to install"),
        checks: [
          Check.new(
            "the card says why in one line and offers Retry and Show output on SPC ! keys, with no Messages button",
            fn model ->
              assert %{
                       level: :error,
                       body: "repo.hex.pm did not answer.",
                       style: :chips,
                       repeat_count: 1,
                       auto_dismiss_ms: nil
                     } = note = recovery_note(model, "minga_knowledge_graph failed to install")

              assert Enum.map(note.actions, &{&1.label, &1.key}) == [
                       {"Retry", "SPC ! r"},
                       {"Show output", "SPC ! o"}
                     ]

              assert match?(%{surface: :editor}, model.focus)
              model
            end
          ),
          Check.new(
            "a failed install is not counted as installing and leaves no lasting problem",
            fn model ->
              refute Enum.any?(
                       Model.modeline_segments(model),
                       &(&1.id in [:installing, :problem])
                     )

              model
            end
          )
        ]
      ),
      Entry.pending(
        "errors.crash_reconnect",
        4027,
        "no surface ticket names the crash notice yet; the epic owns it"
      ),
      Entry.built("errors.notice",
        start: [recovery_problem: :config_reload],
        reach: "1",
        recognize: &recovery_visible?(&1, "Config reload failed"),
        checks: [
          Check.new(
            "the card waits with its next steps and Messages last, and the editor keeps focus",
            fn model ->
              assert %{level: :error, body: "Nothing was applied. " <> _detail, actions: actions} =
                       note = recovery_note(model, "Config reload failed")

              assert note.auto_dismiss_ms == nil
              assert List.last(actions) == %{id: "messages", label: "Messages", key: "SPC b m"}
              assert match?(%{surface: :editor}, model.focus)
              model
            end
          )
        ]
      ),
      Entry.built("errors.lsp_failed",
        start: [recovery_problem: :lsp],
        reach: "1",
        recognize: &recovery_visible?(&1, "expert failed"),
        checks: [
          Check.new("the modeline names the failed server and offers recovery", fn model ->
            assert_recovery(model, "expert failed", "expert failed", [
              {"Restart", "SPC c l r"},
              {"Details", "SPC c l i"},
              {"Manage tools", "SPC c l I"},
              {"Messages", "SPC b m"}
            ])
          end)
        ]
      ),
      Entry.built("errors.config_error",
        start: [recovery_problem: :config],
        reach: "1",
        recognize: &recovery_visible?(&1, "Config failed to load"),
        checks: [
          Check.new("the card names the source and the modeline shows defaults", fn model ->
            assert %{body: "config.exs:3: Unexpected closing parenthesis"} =
                     recovery_note(model, "Config failed to load")

            assert_recovery(model, "Config failed to load", "config: defaults", [
              {"Open config", "SPC f p"},
              {"Reload", "SPC h r"},
              {"Messages", "SPC b m"}
            ])
          end)
        ]
      )
    ]
  end

  @spec recovery_visible?(Model.t(), String.t()) :: boolean()
  defp recovery_visible?(model, title) do
    match?(%{surface: :editor}, model.focus) and not Model.transient_open?(model) and
      recovery_note(model, title) != nil
  end

  @spec recovery_note(Model.t(), String.t()) :: map() | nil
  defp recovery_note(%Model{ui: %{notifications: %{items: items}}}, title),
    do: Enum.find(items, &(&1.title == title))

  defp recovery_note(%Model{}, _title), do: nil

  @spec assert_recovery(Model.t(), String.t(), String.t(), [{String.t(), String.t()}]) ::
          Model.t()
  defp assert_recovery(model, title, problem, actions_with_keys) do
    assert %{level: :error, actions: actions} = recovery_note(model, title)
    assert Enum.map(actions, &{&1.label, &1.key}) == actions_with_keys

    assert Enum.any?(Model.modeline_segments(model), fn segment ->
             segment.id == :problem and segment.text == problem and segment.drop == 0
           end)

    model
  end
end
