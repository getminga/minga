defmodule MingaEditor.Agent.ChatSearchTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.ChatSearch

  test "returns matching stable IDs in display order, not the source or display position" do
    items = [
      {101, {:assistant, "pinned result"}, nil},
      {4_000_000_001, {:system, "── pinned ──", :info}, nil},
      {205, {:user, "result result"}, nil},
      {130, {:thinking, "Another RESULT", false, nil}, nil}
    ]

    assert ChatSearch.find_matches(items, "result") == [
             {101, 7, 13},
             {205, 0, 6},
             {205, 7, 13},
             {130, 8, 14}
           ]
  end

  test "handles an empty query, Unicode byte positions, and the case-sensitive suffix" do
    items = [{42, {:assistant, "é É"}, nil}]
    assert ChatSearch.find_matches(items, "") == []
    assert ChatSearch.find_matches(items, "absent") == []
    assert ChatSearch.find_matches(items, "É\\C") == [{42, 3, 5}]
    assert ChatSearch.find_matches(items, "É") == [{42, 0, 2}, {42, 3, 5}]
  end

  test "searches system messages and tool summaries and results" do
    call =
      MingaAgent.ToolCall.new("read", "read_file", %{"path" => "lib/app.ex"})
      |> MingaAgent.ToolCall.complete("file result")

    items = [{5, {:system, "Session started", :info}, nil}, {9, {:tool_call, call}, nil}]
    assert ChatSearch.find_matches(items, "started") == [{5, 8, 15}]
    assert [{9, _, _}] = ChatSearch.find_matches(items, "lib/app.ex")
    assert [{9, _, _}] = ChatSearch.find_matches(items, "file result")
  end

  test "skips usage entries and synthetic dividers" do
    usage = %MingaAgent.TurnUsage{input: 100, output: 50}

    items = [
      {4_000_000_001, {:system, "── pinned ──", :info}, nil},
      {4_000_000_002, {:system, "── 3 earlier messages hidden ──", :info}, nil},
      {12, {:usage, usage}, nil},
      {15, {:assistant, "pinned answer"}, nil}
    ]

    assert [{15, 0, 6}] = ChatSearch.find_matches(items, "pinned")
    assert ChatSearch.find_matches(items, "100") == []
  end

  test "resolve_target maps code blocks, rail members, and system notices accurately" do
    call1 =
      MingaAgent.ToolCall.new("t1", "read_file", %{"path" => "lib/one.ex"})
      |> MingaAgent.ToolCall.complete("alpha")

    call2 =
      MingaAgent.ToolCall.new("t2", "grep", %{"pattern" => "needle"})
      |> MingaAgent.ToolCall.complete("beta match")

    entries = [
      {1, {:user, "Find needle in code"}, nil},
      {2, {:thinking, "Thinking first", true, 100}, nil},
      {3, {:tool_call, call1}, nil},
      {4, {:tool_call, call2}, nil},
      {5,
       {:assistant,
        "Prose needle intro\n```elixir\ndef first, do: :ok\n```\nMiddle\n```elixir\ndef second, do: :needle\n```"},
       nil},
      {6, {:system, "Notice: needle logged", :info}, nil}
    ]

    nav_items = MingaEditor.Agent.TranscriptNav.items(entries)

    [user_match, rail_match, prose_match, code_match, sys_match] =
      ChatSearch.find_matches(entries, "needle")

    assert {1, -1} = ChatSearch.resolve_target(entries, nav_items, user_match)
    assert {2, -1} = ChatSearch.resolve_target(entries, nav_items, rail_match)
    assert {5, -1} = ChatSearch.resolve_target(entries, nav_items, prose_match)
    assert {5, 1} = ChatSearch.resolve_target(entries, nav_items, code_match)
    assert {6, -1} = ChatSearch.resolve_target(entries, nav_items, sys_match)
  end

  test "indented code block before fenced block preserves rendered card ordinals" do
    entries = [
      {7,
       {:assistant,
        "Example:\n\n    first_indented = :alpha\n\nNext:\n```elixir\ndef fenced_needle, do: :ok\n```"},
       nil}
    ]

    nav_items = MingaEditor.Agent.TranscriptNav.items(entries)
    assert [{7, -1, :reply}, {7, 0, :code_block}, {7, 1, :code_block}] = nav_items

    [indented_match] = ChatSearch.find_matches(entries, "first_indented")
    [fenced_match] = ChatSearch.find_matches(entries, "fenced_needle")

    assert {7, 0} = ChatSearch.resolve_target(entries, nav_items, indented_match)
    assert {7, 1} = ChatSearch.resolve_target(entries, nav_items, fenced_match)
  end

  test "case-sensitive search after length-changing Unicode characters like İ resolves the fenced code card" do
    entries = [
      {8, {:assistant, "Header İ İ İ\n```elixir\ndef needle, do: :ok\n```"}, nil}
    ]

    nav_items = MingaEditor.Agent.TranscriptNav.items(entries)
    [match] = ChatSearch.find_matches(entries, "needle\\C")

    assert {8, 0} = ChatSearch.resolve_target(entries, nav_items, match, "needle\\C")
  end

  test "background_job tool search matches visible summary and result without exposing hidden job metadata" do
    bg_tc =
      MingaAgent.ToolCall.new("tc-bg", "background_job", %{
        "job_id" => "hidden_job_987",
        "command" => "secret_raw_cmd",
        "summary" => "Tests · passed"
      })
      |> MingaAgent.ToolCall.complete("3 passed")

    entries = [{11, {:tool_call, bg_tc}, nil}]

    assert ChatSearch.find_matches(entries, "hidden_job_987") == []
    assert ChatSearch.find_matches(entries, "secret_raw_cmd") == []
    assert [{11, _, _}] = ChatSearch.find_matches(entries, "Tests · passed")
    assert [{11, _, _}] = ChatSearch.find_matches(entries, "3 passed")
  end
end
