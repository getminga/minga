defmodule MingaEditor.State.ModalOverlayTest do
  use ExUnit.Case, async: true

  alias Minga.Editing.Completion
  alias MingaEditor.CompletionTrigger
  alias MingaEditor.State.ModalOverlay
  alias MingaEditor.State.ModalOverlay.Completion, as: CompletionPayload
  alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.ModalOverlay.Prompt, as: PromptPayload
  alias MingaEditor.State.Picker
  alias MingaEditor.State.Prompt
  alias MingaEditor.UI.Picker, as: UIPicker

  defp picker_payload(label \\ "test") do
    PickerPayload.new(%Picker{picker: UIPicker.new([], title: label), source: nil},
      opened_at: 1_000
    )
  end

  defp prompt_payload(text \\ "search") do
    PromptPayload.new(
      %Prompt{handler: SomeHandler, text: text, cursor: byte_size(text), label: ":"},
      opened_at: 1_001
    )
  end

  defp completion_payload(owner \\ 1, generation \\ 1) do
    CompletionPayload.new(owner,
      completion: Completion.new([], {0, 0}),
      opened_at: 1_003,
      presentation_generation: generation
    )
  end

  defp conflict_payload(buffer \\ self()) do
    ConflictPayload.new(buffer, "buffer changed on disk", opened_at: 1_004)
  end

  test "queries distinguish the exclusive tagged variants" do
    assert ModalOverlay.none() == :none
    assert ModalOverlay.tag(:none) == :none
    refute ModalOverlay.active?(:none)

    for {tag, payload} <- [
          picker: picker_payload(),
          prompt: prompt_payload(),
          completion: completion_payload(),
          conflict: conflict_payload()
        ] do
      modal = {tag, payload}
      assert ModalOverlay.tag(modal) == tag
      assert ModalOverlay.active?(modal)
      assert ModalOverlay.match(modal, tag)
      refute ModalOverlay.match(modal, :none)
    end
  end

  test "open avoids silent overwrite over non-none overlays and preserves an active conflict" do
    picker = ModalOverlay.open(:none, {:picker, picker_payload()})
    prompt = prompt_payload("hello")
    assert ModalOverlay.open(picker, {:prompt, prompt}) == picker

    conflict = {:conflict, conflict_payload()}
    assert ModalOverlay.open(conflict, {:picker, picker_payload()}) == conflict

    next_conflict = conflict_payload(self())
    assert ModalOverlay.open(conflict, {:conflict, next_conflict}) == conflict
  end

  test "modal transitions reject mismatched payload and legacy split arguments" do
    assert_raise FunctionClauseError, fn ->
      invoke(ModalOverlay, :open, [:none, {:picker, prompt_payload()}])
    end

    assert_raise FunctionClauseError, fn ->
      invoke(ModalOverlay, :open, [{:conflict, conflict_payload()}, {:picker, prompt_payload()}])
    end

    assert_raise FunctionClauseError, fn ->
      invoke(ModalOverlay, :transition, [:none, {:prompt, picker_payload()}])
    end

    assert_raise UndefinedFunctionError, fn ->
      invoke(ModalOverlay, :open, [:none, :picker, picker_payload()])
    end

    malformed = {:picker, prompt_payload()}

    for function <- [
          :tag,
          :active?,
          :close,
          :dismiss,
          :completion,
          :completion_trigger,
          :command_completion
        ] do
      assert_raise FunctionClauseError, fn -> invoke(ModalOverlay, function, [malformed]) end
    end

    assert_raise FunctionClauseError, fn -> invoke(ModalOverlay, :match, [malformed, :picker]) end

    assert_raise FunctionClauseError, fn ->
      invoke(CompletionPayload, :new, [:legacy_owner, []])
    end
  end

  test "transition preserves conflict stickiness and close or dismiss returns none" do
    conflict = {:conflict, conflict_payload()}
    picker = picker_payload()
    assert ModalOverlay.transition(conflict, {:picker, picker}) == conflict
    assert ModalOverlay.close({:picker, picker}) == :none
    assert ModalOverlay.dismiss(conflict) == :none
    assert ModalOverlay.close(:none) == :none
  end

  test "completion access and updates stay inside the modal value" do
    payload = completion_payload(7)
    modal = {:completion, payload}
    assert ModalOverlay.completion(modal) == payload.completion

    updated = ModalOverlay.update_completion(modal, &%{&1 | selected: 3})
    assert %Completion{selected: 3} = ModalOverlay.completion(updated)
    assert ModalOverlay.completion({:picker, picker_payload()}) == nil
  end

  test "update_completion and navigate_completion skip pending modals with nil completion, while put_completion installs one" do
    pending = {:completion, CompletionPayload.new(7, presentation_generation: 5)}

    never_called = fn _ -> flunk("callback must not be invoked when completion is nil") end

    assert ModalOverlay.update_completion(pending, never_called) == pending
    assert ModalOverlay.navigate_completion(pending, never_called) == pending

    installed_completion = Completion.new([], {2, 4})
    installed = ModalOverlay.put_completion(pending, installed_completion)
    assert ModalOverlay.completion(installed) == installed_completion
    assert ModalOverlay.completion_generation(installed) == 5

    navigated = ModalOverlay.navigate_completion(installed, &%{&1 | selected: 1})
    assert %Completion{selected: 1} = ModalOverlay.completion(navigated)
  end

  test "completion generation is stable within one modal lifecycle and changes on replacement" do
    payload = completion_payload(7)
    generation = CompletionPayload.presentation_generation(payload)
    assert generation > 0

    updated = CompletionPayload.put_completion(payload, Completion.new([], {1, 2}))
    assert CompletionPayload.presentation_generation(updated) == generation

    replacement = completion_payload(7, generation + 1)
    refute CompletionPayload.presentation_generation(replacement) == generation
  end

  test "completion trigger bookkeeping receives its tab and buffer explicitly" do
    buffer = self()
    source = {42, buffer}

    assert ModalOverlay.put_completion_trigger(:none, CompletionTrigger.new(), source, 11) ==
             :none

    debounced = %CompletionTrigger{
      phase: {:debounced, make_ref(), [self()], self(), {nil, 0, 0}, {0, 0}}
    }

    assert {:completion, %CompletionPayload{owner: 42, buffer: ^buffer, trigger: ^debounced}} =
             ModalOverlay.put_completion_trigger(:none, debounced, source, 11)

    ref = make_ref()
    trigger = %CompletionTrigger{phase: {:pending, %{ref => :primary}, {0, 0}}}
    modal = ModalOverlay.put_completion_trigger(:none, trigger, source, 11)

    assert {:completion, %CompletionPayload{owner: 42, buffer: ^buffer, trigger: ^trigger}} =
             modal

    replacement = %CompletionTrigger{debounced | gen: 2}
    updated = ModalOverlay.put_completion_trigger(modal, replacement, source, 12)
    assert ModalOverlay.completion_trigger(updated) == replacement
    assert ModalOverlay.put_completion_trigger(updated, CompletionTrigger.new(), 42, 11) == :none

    assert ModalOverlay.put_completion_trigger({:picker, picker_payload()}, trigger, source, 11) ==
             {:picker, picker_payload()}
  end

  test "stale completion dismissal matches the explicit active tab identity" do
    modal = {:completion, completion_payload(7)}
    assert ModalOverlay.dismiss_if_stale(modal, 7) == modal
    assert ModalOverlay.dismiss_if_stale(modal, 8) == :none

    picker = {:picker, picker_payload()}
    assert ModalOverlay.dismiss_if_stale(picker, 8) == picker
  end

  test "open rejects completion over non-none overlays other than completion" do
    picker = {:picker, picker_payload()}
    prompt = {:prompt, prompt_payload("find")}
    comp = {:completion, completion_payload(1)}

    assert ModalOverlay.open(picker, comp) == picker
    assert ModalOverlay.open(prompt, comp) == prompt
    assert ModalOverlay.open(:none, comp) == comp
  end

  test "open preserves an existing new_project modal and its path" do
    alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload
    existing = {:new_project, NewProjectPayload.new(path_text: "~/code/keep-me")}
    fresh = {:new_project, NewProjectPayload.new()}

    assert ModalOverlay.open(existing, fresh) == existing
  end

  # The indirection lets runtime boundary tests pass intentionally invalid typed values.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp invoke(module, function, arguments), do: apply(module, function, arguments)
end
