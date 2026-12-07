defmodule MingaAgent.CompactionTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.Settings
  alias ReqLLM.Context

  # About 100 estimated tokens per message.
  @padding String.duplicate("context ", 45)

  defp settings(keep), do: %{Settings.default() | keep_recent_tokens: keep}

  defp call(id, name, args), do: {name, args, id: id}

  defp tool_round(id, name, args, result) do
    [
      Context.assistant("", tool_calls: [call(id, name, args)]),
      Context.tool_result_message(name, id, result)
    ]
  end

  defp summarizer(test_pid, replies \\ ["## Goal\nShip"]) do
    {:ok, agent} = Agent.start_link(fn -> replies end)

    fn messages, opts ->
      send(test_pid, {:summary_request, messages, opts})

      reply =
        Agent.get_and_update(agent, fn
          [only] -> {only, [only]}
          [next | rest] -> {next, rest}
        end)

      case reply do
        {:error, _reason} = error -> error
        text -> {:ok, text, %{"input_tokens" => 7, "output_tokens" => 3}}
      end
    end
  end

  defp prompt([_system, user]), do: text(user)

  defp text(%ReqLLM.Message{content: parts}),
    do: Enum.map_join(parts, "", fn part -> part.text || "" end)

  defp turns(range),
    do:
      Enum.flat_map(range, fn n ->
        [Context.user("task #{n} #{@padding}"), Context.assistant("done #{n} #{@padding}")]
      end)

  describe "trigger" do
    test "compacts when the estimate exceeds the window minus the reserve" do
      settings = %{Settings.default() | reserve_tokens: 1_000}

      refute Compaction.should_compact?(9_000, 10_000, settings)
      assert Compaction.should_compact?(9_001, 10_000, settings)
      refute Compaction.should_compact?(9_001, 10_000, %{settings | enabled: false})
      refute Compaction.should_compact?(9_001, nil, settings)
    end

    test "the estimate counts the instructions as well as the messages" do
      messages = [Context.user("hello")]

      assert Compaction.estimate_context_tokens(messages, [@padding]) >
               Compaction.estimate_context_tokens(messages)
    end

    test "provider overflow errors, admission refusals and length stops are overflows" do
      assert Compaction.overflow?({:request_admission_refused, {:history_exceeded, %{}}})
      assert Compaction.overflow?({:incomplete_response, :length})
      assert Compaction.overflow?({:http_streaming_failed, "prompt is too long: 210000 tokens"})

      assert Compaction.overflow?(%{
               status: 400,
               response_body: %{
                 "error" => %{"message" => "This model's maximum context length is 128000 tokens"}
               }
             })

      refute Compaction.overflow?(%{status: 429, response_body: "rate limited"})
      refute Compaction.overflow?(:timeout)
    end
  end

  describe "cut point" do
    test "keeps the newest messages up to the budget and summarizes the rest" do
      messages = [Context.system("You are helpful.") | turns(1..2)]

      assert {:ok, prep} = Compaction.prepare(messages, settings(150))
      assert prep.system == [Context.system("You are helpful.")]
      assert prep.to_summarize == Enum.slice(messages, 1, 2)
      assert prep.kept == Enum.slice(messages, 3, 2)
      assert prep.turn_prefix == []
      assert prep.tokens_before == Compaction.estimate_context_tokens(messages)
    end

    test "never cuts at a tool result, so a call and its result stay together" do
      messages =
        [Context.user("start #{@padding}")] ++
          tool_round("c1", "read_file", %{"path" => "a.ex"}, @padding) ++
          tool_round("c2", "read_file", %{"path" => "b.ex"}, @padding) ++
          [Context.assistant("done")]

      for keep <- [1, 50, 120, 200] do
        assert {:ok, prep} = Compaction.prepare(messages, settings(keep))
        assert [%ReqLLM.Message{role: role} | _] = prep.kept
        assert role in [:user, :assistant]

        kept_calls = for %{tool_calls: [_ | _] = calls} <- prep.kept, c <- calls, do: c.id
        kept_results = for %{role: :tool, tool_call_id: id} <- prep.kept, do: id
        assert Enum.sort(kept_calls) == Enum.sort(kept_results)
      end
    end

    test "a cut inside one user message's span summarizes that span's start separately" do
      messages =
        [Context.user("old #{@padding}"), Context.assistant("old answer #{@padding}")] ++
          [Context.user("current request #{@padding}")] ++
          tool_round("c1", "edit_file", %{"path" => "lib/x.ex"}, @padding) ++
          [Context.assistant("final #{@padding}")]

      assert {:ok, prep} = Compaction.prepare(messages, settings(50))
      assert prep.to_summarize == Enum.take(messages, 2)
      assert prep.turn_prefix == Enum.slice(messages, 2, 3)
      assert prep.kept == [List.last(messages)]

      assert {:ok, summary, usage} = Compaction.summarize(prep, summarizer(self(), ["H", "P"]))
      assert summary =~ "H\n\n---\n\n**Turn Context (split turn):**\n\nP"
      assert usage == %{"input_tokens" => 14, "output_tokens" => 6}

      assert_received {:summary_request, history, _opts}
      assert prompt(history) =~ "[User]: old"
      refute prompt(history) =~ "current request"
      assert_received {:summary_request, prefix, _opts}
      assert prompt(prefix) =~ "[User]: current request"
      assert prompt(prefix) =~ "## Original Request"
    end

    test "a history within the budget has nothing to compact" do
      messages = [Context.user("hi"), Context.assistant("hello")]
      assert {:error, :nothing_to_compact} = Compaction.prepare(messages, settings(20_000))
      assert {:error, :nothing_to_compact} = Compaction.prepare([], settings(10))
    end
  end

  describe "serialization" do
    test "labels messages, omits thinking, and truncates tool results" do
      long_result = String.duplicate("x", 2_500)

      assistant =
        Context.assistant("", tool_calls: [call("c1", "read_file", %{"path" => "a.ex"})])

      assistant = %{
        assistant
        | content: [
            ReqLLM.Message.ContentPart.thinking("secret reasoning"),
            ReqLLM.Message.ContentPart.text("I will read it.")
          ]
      }

      messages = [
        Context.user("fix the bug"),
        assistant,
        Context.tool_result_message("read_file", "c1", long_result)
      ]

      serialized = Compaction.serialize(messages)

      assert serialized =~ "[User]: fix the bug"
      assert serialized =~ "[Assistant]: I will read it."
      assert serialized =~ ~s{[Assistant tool calls]: read_file(path="a.ex")}

      assert serialized =~
               "[Tool result]: " <>
                 String.duplicate("x", 2_000) <> "\n\n[... 500 more characters truncated]"

      refute serialized =~ "secret reasoning"
    end
  end

  describe "summary" do
    test "uses pi's format, adds focus, and lists read and modified files" do
      messages =
        [Context.user("change things #{@padding}")] ++
          tool_round("c1", "read_file", %{"path" => "lib/a.ex"}, "a") ++
          tool_round("c2", "read_file", %{"path" => "lib/b.ex"}, "b") ++
          tool_round("c3", "edit_file", %{"path" => "lib/b.ex"}, "ok") ++
          [Context.assistant("done #{@padding}"), Context.user("next #{@padding}")]

      assert {:ok, prep} = Compaction.prepare(messages, settings(50))

      assert {:ok, summary, _usage} =
               Compaction.summarize(prep, summarizer(self()), "the migration")

      assert summary ==
               "## Goal\nShip\n\n<read-files>\nlib/a.ex\n</read-files>\n\n<modified-files>\nlib/b.ex\n</modified-files>"

      assert_received {:summary_request, [system, _user] = request, opts}
      assert text(system) =~ "Do NOT continue the conversation"
      assert prompt(request) =~ "<conversation>\n[User]: change things"
      assert prompt(request) =~ "## Constraints & Preferences"
      assert prompt(request) =~ "### In Progress"
      assert prompt(request) =~ "Additional focus: the migration"
      assert opts[:max_tokens]
    end

    test "is iterative: a second compaction updates the previous summary from the previous boundary" do
      messages = [Context.system("sys") | turns(1..3)]

      assert {:ok, prep} = Compaction.prepare(messages, settings(150))
      assert {:ok, summary, usage} = Compaction.summarize(prep, summarizer(self(), ["FIRST"]))
      compacted = Compaction.install(prep, summary, usage)

      assert [%{role: :system}, summary_message | kept] = compacted

      assert %{"summary" => "FIRST", "kept_messages" => 2, "usage" => ^usage} =
               Compaction.entry(summary_message)

      assert text(summary_message) =~ "<summary>\nFIRST\n</summary>"
      assert kept == Enum.take(messages, -2)

      grown = compacted ++ turns(4..5)

      assert {:ok, next} = Compaction.prepare(grown, settings(150))
      assert next.previous["summary"] == "FIRST"
      refute Enum.any?(next.to_summarize, &Compaction.entry/1)
      assert hd(next.to_summarize) == hd(kept)

      assert {:ok, "SECOND", _usage} = Compaction.summarize(next, summarizer(self(), ["SECOND"]))
      assert_received {:summary_request, first_request, _opts}
      refute prompt(first_request) =~ "<previous-summary>"
      assert_received {:summary_request, second_request, _opts}
      assert prompt(second_request) =~ "<previous-summary>\nFIRST\n</previous-summary>"
      assert prompt(second_request) =~ "PRESERVE all existing information"
      refute prompt(second_request) =~ "task 1"
    end

    test "file lists accumulate across compactions and a modified file is not listed as read" do
      first =
        [Context.user("one #{@padding}")] ++
          tool_round("c1", "read_file", %{"path" => "a.ex"}, "a") ++
          [Context.assistant("ok #{@padding}"), Context.user("two #{@padding}")]

      {:ok, prep} = Compaction.prepare(first, settings(50))
      assert prep.read_files == ["a.ex"]
      {:ok, summary, usage} = Compaction.summarize(prep, summarizer(self()))
      compacted = Compaction.install(prep, summary, usage)

      second =
        compacted ++
          tool_round("c2", "write_file", %{"path" => "a.ex"}, "ok") ++
          [Context.assistant("written #{@padding}"), Context.user("three #{@padding}")]

      {:ok, next} = Compaction.prepare(second, settings(50))
      assert next.read_files == []
      assert next.modified_files == ["a.ex"]
    end

    test "a failed or empty summary request is an error" do
      messages = [
        Context.user("a #{@padding}"),
        Context.assistant("b #{@padding}"),
        Context.user("c #{@padding}")
      ]

      {:ok, prep} = Compaction.prepare(messages, settings(50))

      assert {:error, :boom} = Compaction.summarize(prep, summarizer(self(), [{:error, :boom}]))
      assert {:error, :empty_summary} = Compaction.summarize(prep, summarizer(self(), ["  "]))
    end
  end

  describe "settings" do
    test "per-model overrides fall back to the ordinary options one value at a time" do
      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, _} = Minga.Config.Options.set(options, :agent_compaction_reserve_tokens, 4_000)

      {:ok, _} =
        Minga.Config.Options.set(options, :agent_compaction_model_overrides, %{
          "anthropic/claude" => %{"keep_recent_tokens" => 8_000}
        })

      assert %Settings{enabled: true, reserve_tokens: 4_000, keep_recent_tokens: 8_000} =
               Settings.resolve(options, "anthropic/claude")

      assert %Settings{reserve_tokens: 4_000, keep_recent_tokens: 20_000} =
               Settings.resolve(options, "openai/gpt")

      {:ok, false} = Minga.Config.Options.set(options, :agent_compaction, false)
      assert %Settings{enabled: false} = Settings.resolve(options, nil)
    end
  end
end
