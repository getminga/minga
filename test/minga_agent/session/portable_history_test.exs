defmodule MingaAgent.Session.PortableHistoryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.PortableHistory
  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolCall

  test "handoff preserves text, attachment bytes, and paired tool results without native signatures" do
    call = ToolCall.new("call|source-item", "read_file", ~s({"path":"雪.txt"}))
    signed_call = ToolCall.put_metadata(call, %{thought_signature: "private"})
    file = ContentPart.file(<<0, 255>>, "notes.pdf", "application/pdf", %{signature: "private"})
    image = ContentPart.image(<<137, 80, 78, 71>>, "image/png")

    tool_metadata = %{
      is_error: true,
      tool_outcome: :error,
      tool_outcome_reason: :approval_timeout,
      minga_effect_status: :not_executed,
      tool_output: %{error: "denied"},
      response_id: "private"
    }

    messages = [
      Context.system("instructions"),
      Context.user([ContentPart.text("inspect 雪"), file, image]),
      %Message{
        role: :assistant,
        content: [ContentPart.thinking("private", %{signature: "private"})],
        reasoning_details: [%{signature: "private"}]
      },
      %Message{
        role: :assistant,
        tool_calls: [signed_call],
        metadata: %{responses_replay: %{private: true}}
      },
      %Message{
        role: :tool,
        tool_call_id: call.id,
        content: [ContentPart.text("denied")],
        metadata: tool_metadata
      },
      Context.assistant("No file was changed")
    ]

    assert {:ok, converted, counts} = PortableHistory.convert(messages)
    assert [system, user, assistant, tool, answer] = converted
    assert system == hd(messages)
    assert user.content == [ContentPart.text("inspect 雪"), %{file | metadata: %{}}, image]
    assert assistant.tool_calls == [call]
    assert assistant.metadata == %{}
    assert assistant.reasoning_details == nil
    assert tool.tool_call_id == call.id
    assert tool.content == [ContentPart.text("denied")]
    assert tool.metadata == Map.delete(tool_metadata, :response_id)
    assert answer == Enum.at(messages, -1)
    assert counts == %{0 => 0, 1 => 1, 2 => 2, 3 => 2, 4 => 3, 5 => 4, 6 => 5}
  end

  test "file references require the same authenticated namespace or inline bytes" do
    reference = ContentPart.owned_file_id("source-file", :openai)
    messages = [Context.user([reference])]
    assert {:error, :unportable_attachment} = PortableHistory.convert(messages)
    assert {:ok, [user], _counts} = PortableHistory.convert(messages, :retain)

    assert ContentPart.provider_file_reference(hd(user.content)) ==
             ContentPart.provider_file_reference(reference)

    inline = %{reference | data: "pdf bytes", filename: "notes.pdf"}
    assert {:ok, [user], _counts} = PortableHistory.convert([Context.user([inline])])
    assert [%ContentPart{data: "pdf bytes", file_id: nil, metadata: %{}}] = user.content
  end

  test "handoff rejects opaque compaction rather than losing substantive context" do
    for type <- ["compaction", :compaction] do
      data = if is_atom(type), do: %{type: "compaction"}, else: %{"type" => type}
      block = ContentPart.provider_block(:openai, data)

      assert {:error, :unportable_compaction} =
               PortableHistory.convert([Context.assistant([block])])
    end
  end

  test "completed exchanges can reuse an ID but incomplete or ambiguous exchanges cannot migrate" do
    call = ToolCall.new("call", "read_file", "{}")
    assistant = %Message{role: :assistant, tool_calls: [call]}
    result = %Message{role: :tool, tool_call_id: call.id, content: [ContentPart.text("found")]}
    assert {:ok, _, _} = PortableHistory.convert([assistant, result, assistant, result])

    for messages <- [
          [assistant],
          [result],
          [assistant, Context.user("next")],
          [%{assistant | tool_calls: [call, call]}, result]
        ] do
      assert {:error, :incomplete_tool_exchange} = PortableHistory.convert(messages)
    end
  end

  describe "for_model/2, the per-request conversion" do
    setup do
      %{
        codex:
          ModelSelectionFixture.selection(
            request_provider: :openai_codex,
            model_id: "gpt-6.1-sol"
          ),
        anthropic:
          ModelSelectionFixture.selection(request_provider: :anthropic, model_id: "claude")
      }
    end

    test "a response from another model loses its thinking, signatures and provider blocks",
         ctx do
      call = ToolCall.new("call|fc_item/+=", "read_file", ~s({"path":"a.txt"}))
      signed_call = ToolCall.put_metadata(call, %{thought_signature: "private"})

      response =
        %Message{
          role: :assistant,
          content: [
            ContentPart.thinking("private reasoning", %{signature: "private"}),
            %ContentPart{type: :provider_block, data: %{"type" => "reasoning"}},
            ContentPart.text("I will read it.", %{response_item: "private"})
          ],
          tool_calls: [signed_call],
          reasoning_details: [%{signature: "private"}],
          metadata: %{response_id: "private"}
        }
        |> PortableHistory.stamp(ctx.codex)

      result = Context.tool_result_message("read_file", call.id, "contents", %{is_error: false})
      history = [Context.system("instructions"), Context.user("read a.txt"), response, result]

      # The model that wrote the response gets it back exactly as stored.
      assert PortableHistory.for_model(history, ctx.codex) == history

      assert [system, user, converted, converted_result] =
               PortableHistory.for_model(history, ctx.anthropic)

      assert {system, user} == {Context.system("instructions"), Context.user("read a.txt")}
      assert converted.content == [ContentPart.text("I will read it.")]
      assert converted.reasoning_details == nil
      assert converted.metadata == %{}
      refute inspect(converted) =~ "private"

      assert [%ToolCall{id: id} = normalized] = converted.tool_calls
      assert id == "call_fc_item___"
      assert ToolCall.name(normalized) == "read_file"
      assert converted_result.tool_call_id == id
      assert converted_result.content == result.content
    end

    test "a response saved before responses were stamped is treated as another model's", ctx do
      legacy = %Message{
        role: :assistant,
        content: [ContentPart.thinking("old", %{signature: "old"}), ContentPart.text("done")]
      }

      assert [%Message{content: [%ContentPart{type: :text, text: "done"}]}] =
               PortableHistory.for_model([legacy], ctx.codex)
    end

    test "a tool call with no result gets a synthetic error result before the conversation goes on",
         ctx do
      call = ToolCall.new("orphan", "shell", ~s({"command":"ls"}))
      answered = ToolCall.new("answered", "shell", ~s({"command":"pwd"}))

      response =
        PortableHistory.stamp(
          %Message{role: :assistant, content: [], tool_calls: [call, answered]},
          ctx.anthropic
        )

      result = Context.tool_result_message("shell", "answered", "/tmp", %{is_error: false})
      notice = Context.system("held while the calls are open")

      converted =
        PortableHistory.for_model([response, notice, result, Context.user("next")], ctx.anthropic)

      assert [^response, ^result, synthetic, ^notice, user] = converted
      assert synthetic.role == :tool
      assert synthetic.tool_call_id == "orphan"
      assert synthetic.metadata == %{is_error: true}
      assert [%ContentPart{text: "No result provided"}] = synthetic.content
      assert user == Context.user("next")

      # Calls still open at the end of the history are closed too.
      assert [^response, closed_orphan, closed_answered] =
               PortableHistory.for_model([response], ctx.anthropic)

      assert {closed_orphan.tool_call_id, closed_answered.tool_call_id} == {"orphan", "answered"}
    end

    test "a call the provider ran itself gets no synthetic result", ctx do
      native =
        "web"
        |> ToolCall.new("web_search", ~s({"query":"minga"}))
        |> ToolCall.put_metadata(%{provider_native: :anthropic})

      response =
        PortableHistory.stamp(
          %Message{
            role: :assistant,
            content: [ContentPart.text("found it")],
            tool_calls: [native]
          },
          ctx.anthropic
        )

      history = [response, Context.user("next")]
      assert PortableHistory.for_model(history, ctx.anthropic) == history
    end

    test "a model without image input sees one placeholder for each run of images" do
      text_only =
        ModelSelectionFixture.selection(
          model_id: "text-only",
          capabilities: %{tools: true, images: false, streaming: true}
        )

      image = ContentPart.image(<<137, 80, 78, 71>>, "image/png")

      user = Context.user([ContentPart.text("look"), image, image, ContentPart.text("and")])

      assert [%Message{content: content}] = PortableHistory.for_model([user], text_only)

      assert Enum.map(content, & &1.text) == [
               "look",
               "(image omitted: model does not support images)",
               "and"
             ]
    end

    test "a model that reads a provider compaction stands on it; any other reads the history behind it",
         ctx do
      summary =
        Context.user("summary", %{"minga_compaction" => %{"summary" => "earlier work"}})

      ask = Context.user("fix the parser")
      answer = PortableHistory.stamp(Context.assistant("fixed"), ctx.codex)
      compacted = provider_compaction(ctx.codex)
      later = Context.user("now the tests")
      system = Context.system("instructions")
      history = [system, summary, ask, answer, compacted, later]

      assert PortableHistory.view(history, ctx.codex) == [system, compacted, later]
      assert PortableHistory.view(history, ctx.anthropic) == [system, summary, ask, answer, later]
      assert PortableHistory.view(history, nil) == [system, summary, ask, answer, later]

      # Another model on the same provider and wire protocol replays the payload as stored.
      sibling =
        ModelSelectionFixture.selection(request_provider: :openai_codex, model_id: "gpt-6.1-luna")

      assert [^system, ^compacted, ^later] = PortableHistory.for_model(history, sibling)

      assert [^system, ^summary, ^ask, converted, ^later] =
               PortableHistory.for_model(history, ctx.anthropic)

      assert converted.content == answer.content
    end

    test "the newest readable compaction wins and later unreadable ones are dropped", ctx do
      first = provider_compaction(ctx.codex)
      between = Context.user("between")

      other =
        provider_compaction(
          ModelSelectionFixture.selection(request_provider: :openai, model_id: "gpt-6.1-sol")
        )

      last = Context.user("last")
      history = [Context.user("start"), first, between, other, last]

      assert PortableHistory.view(history, ctx.codex) == [first, between, last]
      assert PortableHistory.view(history, ctx.anthropic) == [hd(history), between, last]
    end

    test "a route without exact replay converts what it reads and replays a compaction it can read",
         ctx do
      ask = Context.user("fix the parser")
      answer = PortableHistory.stamp(Context.assistant("fixed"), ctx.codex)
      compacted = provider_compaction(ctx.codex)
      later = Context.user("now the tests")
      history = [ask, answer, compacted, later]

      # The same route keeps the payload and its replay items exactly as stored.
      assert {:ok, [^compacted, ^later]} =
               PortableHistory.convert_for_reader(history, ctx.codex, :retain)

      # Another provider is not refused: it reads the raw history without the payload.
      assert {:ok, [^ask, converted, ^later]} =
               PortableHistory.convert_for_reader(history, ctx.anthropic, :retain)

      assert converted.content == answer.content
      refute PortableHistory.native_compaction?(converted)
    end

    test "a tool loop continued on a new model cannot keep thinking on", ctx do
      call = ToolCall.new("call-1", "read_file", ~s({"path":"a.txt"}))
      result = Context.tool_result_message("read_file", call.id, "contents", %{is_error: false})

      response =
        PortableHistory.stamp(
          %Message{
            role: :assistant,
            content: [ContentPart.thinking("plan", %{signature: "signed"})],
            tool_calls: [call]
          },
          ctx.codex
        )

      history = [Context.user("read a.txt"), response, result]

      # The model that started the loop keeps its thinking block, so it can continue with thinking.
      assert PortableHistory.thinking_continuable?(PortableHistory.for_model(history, ctx.codex))

      # Another model gets the loop without that block, so its next request runs without thinking.
      refute PortableHistory.thinking_continuable?(
               PortableHistory.for_model(history, ctx.anthropic)
             )

      # Once a new prompt follows the finished loop, thinking is allowed again.
      assert PortableHistory.thinking_continuable?(
               PortableHistory.for_model(
                 List.insert_at(history, -1, Context.user("next")),
                 ctx.anthropic
               )
             )
    end
  end

  defp provider_compaction(selection) do
    PortableHistory.stamp(
      %Message{
        role: :assistant,
        content: [ContentPart.provider_block(:openai_codex, %{"type" => "compaction"})],
        metadata: %{responses_replay: %{provider: :openai_codex, items: []}}
      },
      selection
    )
  end
end
