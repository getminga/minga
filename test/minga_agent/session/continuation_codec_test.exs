defmodule MingaAgent.Session.ContinuationCodecTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias ReqLLM.Context

  # Captured using c12d9f2f1's v4 encoder. Stop interrupted the request after
  # checkpointing but before ToolStart, so both interruption and reconciliation
  # used user row 4. The saved variant then branched at the earlier row 2.
  @fixture Path.expand("../../fixtures/continuation_v4_early_stop.json", __DIR__)
  @external_resource @fixture
  @records @fixture |> File.read!() |> JSON.decode!()

  test "old v4 active history keeps its canonical messages and established branch targets" do
    encoded = @records["active"]
    assert {:ok, restored} = ContinuationCodec.decode(encoded)
    assert restored.messages == original_messages()
    assert restored.revision == encoded["revision"]
    assert restored.durable_revision == encoded["durable_revision"]
    assert Continuation.next_boundary_floor(restored) == 5

    assert {:ok, before_stop} = Continuation.branch_at(restored, "before stop", 2)
    assert before_stop.messages == Enum.take(restored.messages, 3)
    assert {:ok, at_stop} = Continuation.branch_at(restored, "at stop", 4)
    assert at_stop.messages == Enum.take(restored.messages, 4)
  end

  test "old v4 saved branches keep their full snapshots, revisions, and allocator floor" do
    encoded = @records["saved_branch"]
    assert {:ok, restored} = ContinuationCodec.decode(encoded)
    assert Continuation.next_boundary_floor(restored) == 5

    upgraded = ContinuationCodec.encode(restored)
    snapshot = upgraded["branches"]["original"]
    assert restored.messages == Enum.take(original_messages(), 3)
    assert snapshot["revision"] == 4
    assert {:ok, reopened} = ContinuationCodec.decode(upgraded)
    assert {:ok, original} = Continuation.switch_branch(reopened, "original")
    assert original.messages == original_messages()
    assert {:ok, before_stop} = Continuation.branch_at(original, "before stop", 2)
    assert before_stop.messages == restored.messages
    assert {:ok, at_stop} = Continuation.branch_at(original, "at stop", 4)
    assert at_stop.messages == Enum.take(original.messages, 4)
  end

  test "current active and saved records reject duplicate boundary IDs" do
    active = @records["active"]
    assert {:ok, restored} = ContinuationCodec.decode(active)
    current_active = ContinuationCodec.encode(restored)

    assert {:error, :invalid_continuation_boundaries} =
             current_active
             |> Map.put("boundaries", active["boundaries"])
             |> ContinuationCodec.decode()

    saved = @records["saved_branch"]
    assert {:ok, restored} = ContinuationCodec.decode(saved)

    current_saved =
      restored
      |> ContinuationCodec.encode()
      |> put_in(["branches", "original", "boundaries"], active["boundaries"])

    assert {:error, :invalid_continuation_branches} = ContinuationCodec.decode(current_saved)

    assert {:error, :invalid_continuation_branches} =
             current_saved |> Map.delete("next_boundary_id") |> ContinuationCodec.decode()
  end

  test "a repeated legacy boundary cannot hide an invalid canonical prefix" do
    encoded = @records["active"]
    [earlier, first_stop, reconciled] = encoded["boundaries"]
    impossible = Map.put(reconciled, "message_count", length(encoded["messages"]) + 1)
    invalid = Map.put(encoded, "boundaries", [earlier, first_stop, impossible])

    assert {:error, :invalid_continuation_boundaries} = ContinuationCodec.decode(invalid)
  end

  defp original_messages do
    [
      Context.system("test"),
      Context.user("Earlier question"),
      Context.assistant("Earlier answer"),
      Context.user("Inspect this"),
      Context.assistant("", tool_calls: [ReqLLM.ToolCall.new("call-1", "shell", "{}")]),
      Context.tool_result_message(
        "shell",
        "call-1",
        "Tool call was not executed because interruption occurred before durable effect admission.",
        %{minga_effect_status: :not_executed, tool_outcome: :error, is_error: true}
      )
    ]
  end
end
