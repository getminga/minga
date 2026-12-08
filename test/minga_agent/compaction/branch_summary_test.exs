defmodule MingaAgent.Compaction.BranchSummaryTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.BranchSummary
  alias ReqLLM.Context

  test "prepare skips tool results and keeps the newest messages within the budget" do
    call = {"edit_file", %{"path" => "lib/new.ex"}, [id: "call-1"]}
    old = Context.user(String.duplicate("old ", 40_000))
    ask = Context.user("change lib/new.ex")
    edit = Context.assistant("", tool_calls: [call])
    result = Context.tool_result("call-1", "edit_file", "ok")

    assert {:ok, prep} = BranchSummary.prepare([old, ask, edit, result], 40_000)
    assert prep.messages == [ask, edit]
    assert prep.modified_files == ["lib/new.ex"]
    assert prep.read_files == []
  end

  test "an earlier branch summary at the budget's edge is kept, and its files carry over" do
    earlier =
      BranchSummary.message(String.duplicate("earlier ", 2_000), %BranchSummary.Preparation{
        messages: [],
        tokens: 0,
        read_files: ["README.md"],
        modified_files: ["lib/a.ex"]
      })

    recent = Context.user("recent work")

    # A budget of 20,000 tokens fits the recent message; the summary overflows it but is kept.
    assert {:ok, prep} = BranchSummary.prepare([earlier, recent], 16_384 + 20_000)
    assert prep.messages == [earlier, recent]
    assert prep.read_files == ["README.md"]
    assert prep.modified_files == ["lib/a.ex"]
  end

  test "a branch of system messages and tool results has nothing to summarize" do
    assert {:error, :nothing_to_summarize} =
             BranchSummary.prepare([Context.system("x"), Context.tool_result("c", "t", "r")], nil)
  end

  test "summarize sends pi's prompt and returns pi's preamble, the summary and the file lists" do
    {:ok, prep} =
      BranchSummary.prepare(
        [
          Context.user("look at mix.exs"),
          Context.assistant("", tool_calls: [{"read_file", %{"path" => "mix.exs"}, [id: "r1"]}])
        ],
        nil
      )

    summarize = fn [system, user], opts ->
      send(self(), {:request, system, user, opts})
      {:ok, "## Goal\nRead the project", %{"input_tokens" => 3}}
    end

    assert {:ok, summary, %{"input_tokens" => 3}} =
             BranchSummary.summarize(prep, summarize, "dependencies")

    assert_received {:request, _system, user, [max_tokens: _]}
    prompt = hd(user.content).text
    assert prompt =~ "<conversation>\n[User]: look at mix.exs"
    assert prompt =~ "Create a structured summary of this conversation branch"
    assert prompt =~ "Additional focus: dependencies"

    assert summary ==
             "The user explored a different conversation branch before returning here.\nSummary of that exploration:\n\n## Goal\nRead the project\n\n<read-files>\nmix.exs\n</read-files>"

    message = BranchSummary.message(summary, prep, usage: %{"input_tokens" => 3})

    assert hd(message.content).text ==
             "The following is a summary of a branch that this conversation came back from:\n\n<summary>\n#{summary}\n</summary>"

    assert %{"read_files" => ["mix.exs"], "from_hook" => false} = BranchSummary.entry(message)
    refute Compaction.entry(message)
  end
end
