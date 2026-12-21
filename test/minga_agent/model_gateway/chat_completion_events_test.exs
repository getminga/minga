defmodule MingaAgent.ModelGateway.ChatCompletionEventsTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ModelGateway.ChatCompletionEvents

  @token "demo-token"
  @done "data: [DONE]\n\n"

  test "streams ordinary content immediately and releases a disproven prefix in order" do
    assert {[{:text, "Résumé: "}], state} =
             ChatCompletionEvents.consume(
               choice(%{"content" => "Résumé: demo-"}),
               ChatCompletionEvents.new(@token)
             )

    assert {[{:text, "demo-day. "}, {:text, "No more."}], state} =
             ChatCompletionEvents.consume(
               choice(%{"content" => "day. ", "refusal" => "No more."}, "stop"),
               state
             )

    assert ChatCompletionEvents.consume(@done, state) == {[{:finish, :refusal}], :done}
  end

  test "rejects overlapping token fragments across content and refusal deltas" do
    assert {[{:text, "Safe. "}], state} =
             ChatCompletionEvents.consume(
               choice(%{"content" => "Safe. ababa"}),
               ChatCompletionEvents.new("ababac")
             )

    assert {[{:text, "ab"}], state} =
             ChatCompletionEvents.consume(choice(%{"content" => "ba"}), state)

    assert ChatCompletionEvents.consume(choice(%{"refusal" => "c"}) <> @done, state) ==
             {[{:finish, {:error, :secret_echo}}], :done}
  end

  test "rejects a one-byte token in a decoded refusal even at the end of the delta" do
    assert ChatCompletionEvents.consume(
             choice(%{"refusal" => "Sorry. Z"}, "stop"),
             ChatCompletionEvents.new("Z")
           ) == {[{:finish, {:error, :secret_echo}}], :done}
  end

  test "flushes an unmatched suffix before the terminal event at DONE or EOF" do
    assert {[], state} =
             ChatCompletionEvents.consume(
               choice(%{"content" => "demo-"}, "stop"),
               ChatCompletionEvents.new(@token)
             )

    expected = {[{:text, "demo-"}, {:finish, :stop}], :done}
    assert ChatCompletionEvents.consume(@done, state) == expected
    assert ChatCompletionEvents.eof(state) == expected
  end

  test "keeps a truncated stream invalid and preserves its safe text" do
    frame = choice(%{"content" => "demo-"}) |> String.trim_trailing("\n")
    assert {[], state} = ChatCompletionEvents.consume(frame, ChatCompletionEvents.new(@token))

    assert ChatCompletionEvents.eof(state) ==
             {[{:text, "demo-"}, {:finish, {:error, :invalid_stream}}], :done}
  end

  test "rejects an entire tool call group if a joined field or decoded argument echoes the token" do
    clean_call = fragment(0, "first", "read", ~S|{"path":"safe.ex"}|)

    for {token, first, last} <- [
          {@token, fragment(1, "second-demo-", "read", "{}"), fragment(1, "token", nil, nil)},
          {@token, fragment(1, "second", "demo-", "{}"), fragment(1, nil, "token", nil)},
          {@token, fragment(1, "second", "read", ~S|{"items":[{"path":"demo\u00|),
           fragment(1, nil, nil, ~S|2dtoken"}]}|)},
          {@token, fragment(1, "second", "read", ~S|{"demo\u002d|),
           fragment(1, nil, nil, ~S|token":"value"}|)},
          {"12345", fragment(1, "second", "read", ~S|{"count":12|), fragment(1, nil, nil, "345}")}
        ] do
      assert {[], state} =
               ChatCompletionEvents.consume(
                 choice(%{"tool_calls" => [clean_call, first]}),
                 ChatCompletionEvents.new(token)
               )

      assert {[], state} =
               ChatCompletionEvents.consume(
                 choice(%{"tool_calls" => [last]}, "tool_calls"),
                 state
               )

      assert ChatCompletionEvents.consume(@done, state) ==
               {[{:finish, {:error, :secret_echo}}], :done}
    end
  end

  defp choice(delta, finish \\ nil) do
    data = %{"choices" => [%{"index" => 0, "delta" => delta, "finish_reason" => finish}]}
    "data: #{JSON.encode!(data)}\n\n"
  end

  defp fragment(index, id, name, arguments) do
    %{"index" => index, "id" => id, "function" => %{"name" => name, "arguments" => arguments}}
  end
end
