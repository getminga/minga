defmodule MingaEditor.Agent.PendingQuestionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Question
  alias MingaAgent.Question.Target
  alias MingaEditor.Agent.PendingQuestion
  alias MingaEditor.Agent.QuestionResponse
  alias MingaEditor.Input.QuestionCard, as: CardInput
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Agent, as: AgentState
  alias Minga.Test.ScopedInputHelpers

  @target %Target{
    session_id: "fixture-agent",
    request_id: "turn",
    checkpoint_id: "checkpoint",
    tool_call_id: "call"
  }

  test "single choice highlights the recommendation but requires an intentional answer after arrival" do
    pending = pending([step("Language", [option("Rust"), option("Elixir", true)])])

    assert %{
             highlight: 0,
             options: [%{label: "Elixir", checked: false}, %{label: "Rust"}],
             steps: [{"Language", false}]
           } = PendingQuestion.card(pending, true)

    for key <- [?1, 13, ?n] do
      assert {:stay, ^pending} = PendingQuestion.key(pending, key, 0, 299)
    end

    assert {:submit, submitting, {:answers, [%{choices: [0], text: ""}]}} =
             PendingQuestion.key(pending, 13, 0, 300)

    assert {:stay, ^submitting} = PendingQuestion.action(submitting, 3, 0)
    assert %{focused: true} = submitting |> PendingQuestion.retry() |> PendingQuestion.card(true)
    assert {:submit, _, :cancel} = PendingQuestion.action(pending, 3, 0)
  end

  test "recommendations start checked in multi-select and send labels follow the actual picks" do
    pending =
      pending([
        step("Checks", [option("Docs"), option("Format", true), option("Tests", true)], true)
      ])

    assert %{
             submit_label: "Send recommended",
             options: [%{checked: true}, %{checked: true}, %{checked: false}]
           } = PendingQuestion.card(pending, true)

    assert {:stay, changed} = PendingQuestion.key(pending, ?1, 0, 300)
    assert %{submit_label: "Send 1"} = PendingQuestion.card(changed, true)
    assert {:stay, restored} = PendingQuestion.key(changed, ?\s, 0, 300)
    assert %{submit_label: "Send recommended"} = PendingQuestion.card(restored, true)
    assert {:stay, picked} = PendingQuestion.key(restored, ?3, 0, 300)
    assert %{submit_label: "Send 3"} = PendingQuestion.card(picked, true)

    assert {:submit, _, {:answers, [%{choices: [0, 1, 2], text: ""}]}} =
             PendingQuestion.key(picked, 13, 0, 300)
  end

  test "steps retain independent drafts, choosing advances to the next unanswered step, and Submit preserves unanswered steps" do
    pending = pending([step("One"), step("Two"), step("Three")])
    assert {:stay, pending} = PendingQuestion.action(pending, 1, 1)
    assert {:stay, pending} = PendingQuestion.key(pending, ?2, 0, 300)

    assert %{step: 2, steps: [{"One", false}, {"Two", true}, {"Three", false}]} =
             PendingQuestion.card(pending, true)

    assert {:stay, pending} = PendingQuestion.key(pending, ?1, 0, 300)

    assert %{step: 0, submit_label: "Submit · 2 of 3 answered"} =
             PendingQuestion.card(pending, true)

    assert {:stay, pending} = PendingQuestion.key(pending, 9, 1, 300)
    assert %{step: 3} = PendingQuestion.card(pending, true)

    assert {:submit, _, {:answers, [nil, %{choices: [1], text: ""}, %{choices: [0], text: ""}]}} =
             PendingQuestion.key(pending, 13, 0, 300)
  end

  test "typed answer edits graphemes, retains text across options and steps, and combines with ticks" do
    pending = pending([step("One", [option("A"), option("B")], true), step("Two")])
    assert {:stay, pending} = PendingQuestion.action(pending, 0, 0)
    assert {:stay, pending} = PendingQuestion.key(pending, ?i, 0, 300)
    pending = PendingQuestion.paste(pending, "éx")
    assert {:stay, pending} = PendingQuestion.key(pending, 57_350, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, ?h, 2, 300)
    assert %{editing: true, typed: "x", cursor: 0} = PendingQuestion.card(pending, true)
    assert {:stay, pending} = PendingQuestion.key(pending, ?n, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, 27, 0, 300)
    assert %{editing: false, typed: "nx"} = PendingQuestion.card(pending, true)
    assert {:later, ^pending} = PendingQuestion.key(pending, 27, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, 9, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, 9, 1, 300)
    assert %{typed: "nx", options: [%{checked: true}, _]} = PendingQuestion.card(pending, true)

    assert {:submit, _, {:answers, [%{choices: [0], text: "nx"}, nil]}} =
             PendingQuestion.key(pending, 13, 8, 300)
  end

  test "macOS forward Delete removes the next grapheme without moving the typed answer caret" do
    pending = pending([step("One")])
    assert {:stay, pending} = PendingQuestion.key(pending, ?i, 0, 300)
    pending = PendingQuestion.paste(pending, "aéx")
    assert {:stay, pending} = PendingQuestion.key(pending, 57_350, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, 57_350, 0, 300)
    assert {:stay, pending} = PendingQuestion.key(pending, 57_376, 0, 300)
    assert %{typed: "ax", cursor: 1, editing: true} = PendingQuestion.card(pending, true)
  end

  test "the ninth digit edits the typed row after eight model options" do
    pending = pending([step("One", Enum.map(1..8, &option(Integer.to_string(&1))))])
    assert {:stay, pending} = PendingQuestion.key(pending, ?9, 0, 300)
    assert %{highlight: 8, editing: true} = PendingQuestion.card(pending, true)
  end

  test "the card does not take composer keys and stale offers or steps cannot mutate the displayed request" do
    {:ok, question} = Question.from_arguments(%{"questions" => [step("One"), step("Two")]})

    state =
      ScopedInputHelpers.base_state(keymap_scope: :agent, input_focused: true)
      |> ScopedInputHelpers.mount_conversation(self())

    agent =
      TraditionalState.agent(state.shell_runtime.state)
      |> AgentState.project_question(self(), {@target, question})

    state = Workflow.install_agent_state(state, agent)
    pending = agent.pending_question

    assert {:passthrough, ^state} = CardInput.handle_key(state, ?1, 0)
    assert ^state = QuestionResponse.action(state, pending.offer + 1, 0, 0, 0)
    assert ^state = QuestionResponse.action(state, pending.offer, 1, 0, 0)

    focused = QuestionResponse.action(state, pending.offer, 0, 0, 0)
    assert %{step: 1, offer: offer} = QuestionResponse.focused(focused)
    assert offer == pending.offer
    assert ^focused = QuestionResponse.action(focused, pending.offer, 0, 0, 1)
    assert {:handled, later} = CardInput.handle_key(focused, 27, 0)
    assert later.workspace.agent_ui.panel.input_focused
    assert QuestionResponse.waiting?(later)
    refute QuestionResponse.focused(later)

    editing = QuestionResponse.action(later, pending.offer, 1, 7, 0)
    assert {:handled, editing} = CardInput.handle_paste(editing, "Keep this answer")
    composer = MingaEditor.Commands.Agent.scope_focus_input(editing)
    resumed = MingaEditor.Commands.Agent.scope_unfocus_input(composer)

    assert %{editing: false, typed: "Keep this answer", highlight: 2} =
             resumed |> QuestionResponse.focused() |> PendingQuestion.card(true)
  end

  defp pending(steps) do
    {:ok, question} = Question.from_arguments(%{"questions" => steps})
    PendingQuestion.new(self(), @target, question, 0)
  end

  defp step(header, options \\ [option("A"), option("B")], multi_select \\ false),
    do: %{
      "header" => header,
      "prompt" => "Choose #{header}",
      "options" => options,
      "multi_select" => multi_select
    }

  defp option(label, recommended \\ false), do: %{"label" => label, "recommended" => recommended}
end
