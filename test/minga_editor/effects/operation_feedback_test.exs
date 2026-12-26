defmodule MingaEditor.Effects.OperationFeedbackTest do
  @moduledoc "Structured feedback translation tests for effect handlers."

  use ExUnit.Case, async: true

  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effects.ExternalFormat
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.OperationFeedback

  test "ExternalFormat translates queued and running lifecycle feedback" do
    {state, operation} = start_operation(:external_format, "Format")
    request = ExternalFormat.request(self(), {nil, 0, 0}, "cat", operation.id)

    {state, _outcome} = ExternalFormat.apply(state, Outcome.queued(request, 1, 2))
    operation = feedback(state, operation.id)
    assert operation.status == :queued
    assert operation.message == "Format queued"
    assert operation.queue.position == 1
    assert operation.queue.total == 2

    {state, _outcome} = ExternalFormat.apply(state, Outcome.running(request))
    operation = feedback(state, operation.id)
    assert operation.status == :running
    assert operation.message == "Formatting…"
    assert operation.queue == nil
  end

  @spec start_operation(MingaEditor.State.Operation.kind(), String.t()) ::
          {MingaEditor.State.t(), MingaEditor.State.Operation.t()}
  defp start_operation(kind, message) do
    state = TestHelpers.base_state()

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        kind,
        Atom.to_string(kind),
        message
      )

    {%{state | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)},
     operation}
  end

  @spec feedback(MingaEditor.State.t(), pos_integer()) :: MingaEditor.State.Operation.t()
  defp feedback(state, operation_id) do
    {:ok, operation} = OperationFeedback.fetch(state.feedback.operation_feedback, operation_id)
    operation
  end
end
