defmodule MingaAgent.Providers.Native.ServerCompactionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.Providers.Native.ServerCompaction
  alias MingaAgent.Test.ModelSelectionFixture
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  @item %{"type" => "compaction", "encrypted_content" => "opaque"}

  test "only OpenAI, Azure and Codex Responses routes compact on the server" do
    assert ServerCompaction.supported?(
             ModelSelectionFixture.selection(request_provider: :openai_codex)
           )

    refute ServerCompaction.supported?(
             ModelSelectionFixture.selection(request_provider: :anthropic)
           )
  end

  test "the request ends with the trigger item and the replacement replays as the provider returned it" do
    messages = [Context.system("instructions"), Context.user("fix it"), Context.assistant("done")]
    request = ServerCompaction.request_messages(messages, :openai_codex)

    assert %{"type" => "compaction_trigger"} =
             request |> encode(:openai_codex) |> List.last()

    response = %ReqLLM.Response{
      id: "r",
      model: "gpt",
      context: Context.new(),
      message: %Message{
        role: :assistant,
        content: [ContentPart.provider_block(:openai_codex, @item)]
      }
    }

    assert {:ok, replacement, tokens} =
             ServerCompaction.replacement(response, messages, :openai_codex)

    assert tokens == 2

    next = [Context.system("instructions"), replacement, Context.user("next")]

    assert [
             %{"role" => "system"},
             %{"role" => "user", "content" => [%{"text" => "fix it"}]},
             @item,
             %{"role" => "user", "content" => [%{"text" => "next"}]}
           ] = encode(next, :openai_codex)
  end

  test "retained user messages skip Minga's summaries, carry a previous compaction's, and fit 64,000 tokens" do
    previous = %Message{
      role: :assistant,
      content: [ContentPart.provider_block(:openai, @item)],
      metadata: %{
        responses_replay: %{
          provider: :openai,
          items: [
            %{
              "type" => "message",
              "role" => "user",
              "content" => [%{"type" => "input_text", "text" => "first ask"}]
            },
            @item
          ]
        }
      }
    }

    summary = BranchSummary.message("explored", nil)
    long = Context.user(String.duplicate("x", 300_000))

    response = %ReqLLM.Response{
      id: "r",
      model: "gpt",
      context: Context.new(),
      message: %Message{role: :assistant, content: [ContentPart.provider_block(:openai, @item)]}
    }

    assert {:ok, replacement, tokens} =
             ServerCompaction.replacement(response, [previous, summary, long], :openai)

    assert tokens == 64_000
    # The newest message fills the budget, cut in the middle, so the oldest is dropped.
    assert [%{"content" => [%{"text" => text}]}, @item] =
             replacement.metadata.responses_replay.items

    assert text =~ "tokens truncated"
    assert String.length(text) <= 256_000
  end

  test "a response with no compaction item is a failure" do
    response = %ReqLLM.Response{
      id: "r",
      model: "gpt",
      context: Context.new(),
      message: Context.assistant("hi")
    }

    assert {:error, {:server_compaction, {:compaction_items, 0}}} =
             ServerCompaction.replacement(response, [], :openai)
  end

  defp encode(messages, provider) do
    {:ok, context} = Context.normalize(messages, [])
    ResponsesAPI.encode_input_items(context, "gpt", provider, true)
  end
end
