defmodule MingaEditor.Agent.UIState.TranscriptIndexTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Session.Transcript, as: Source
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.ToolGroup
  alias MingaEditor.Agent.UIState.TranscriptProjection.Index

  test "display matches full derivation through pins, empty lines, local fences and capacity growth" do
    source =
      Source.new(
        [
          {:user, "early\n"},
          {:assistant, "```elixir\nx = 1\n"},
          {:assistant, "plain\n```\ntext"},
          {:user, ""}
        ],
        ~U[2026-01-01 00:00:00Z],
        make_ref()
      )
      |> Source.toggle_pin(1)

    assert {:snapshot, seed} = Source.since(source, :snapshot)
    index = Index.new(seed.entries, seed.pinned_ids, 2)
    assert_display(index, source, 2)

    revised =
      source
      |> Source.update_at(1, fn _message -> {:assistant, "lead\n```\ncode\n```\ntrail\n"} end)
      |> Source.toggle_pin(1)
      |> Source.toggle_pin(2)
      |> Source.toggle_pin(3)
      |> Source.append({:assistant, "```\nlast"})

    assert {:changes, changes} = Source.since(revised, seed.cursor)
    style = fn _message, _id, _syntax -> nil end
    reading = Index.start_line(index, 3) + 1
    {updated, reading} = Index.apply_changes(index, changes, reading, %{}, style)
    assert Index.line_at(updated, reading) == {3, {:assistant, "plain\n```\ntext"}, 1, :code}

    assert_display(updated, revised, 2)
    assert_display(Index.set_cut(updated, 5), revised, 5)
    assert_display(Index.set_cut(updated, 0), revised, 0)
    assert_display(index, source, 2)

    assert Index.visible_pair(updated, 1) == nil
    assert Index.visible_pair(updated, 3) == {3, {:assistant, "plain\n```\ntext"}}

    shrunk = Source.update_at(revised, 2, fn _message -> {:assistant, "shorter"} end)
    assert {:changes, change} = Source.since(shrunk, changes.cursor)
    {updated, reading} = Index.apply_changes(updated, change, reading, %{}, style)
    assert Index.line_at(updated, reading) == {3, {:assistant, "shorter"}, 0, :text}
  end

  test "a collapsed entry reuses its content derivation while equal text under a new ID does not" do
    source =
      Source.new(
        [{:thinking, "reason", false, nil}, {:assistant, "identical"}],
        ~U[2026-01-01 00:00:00Z],
        make_ref()
      )

    assert {:snapshot, seed} = Source.since(source, :snapshot)
    parent = self()

    style = fn _message, id, syntax ->
      send(parent, {:styled, id, syntax})
      nil
    end

    syntax = %{foreground: :green}
    index = Index.new(seed.entries, seed.pinned_ids, 0) |> Index.restyle(syntax, style)
    assert_receive {:styled, 1, ^syntax}
    assert_receive {:styled, 2, ^syntax}

    next = source |> Source.toggle_message_collapse(1) |> Source.append({:assistant, "identical"})
    assert {:changes, changes} = Source.since(next, seed.cursor)
    {updated, :follow} = Index.apply_changes(index, changes, :follow, syntax, style)

    assert_receive {:styled, 3, ^syntax}
    refute_received {:styled, _unchanged, ^syntax}
    assert Index.visible_pair(updated, 1) == {1, {:thinking, "reason", true, nil}}
    assert_display(updated, next, 0)
  end

  test "matches full derivation across generated edits, collapsed tools, pins and page cuts" do
    tool = ToolCall.new("middle", "read_file") |> ToolCall.complete("first result\n")

    source =
      Source.new(
        [{:assistant, "opening"}, {:tool_call, tool}],
        ~U[2026-01-01 00:00:00Z],
        make_ref()
      )

    {:snapshot, snapshot} = Source.since(source, :snapshot)
    index = Index.new(snapshot.entries, snapshot.pinned_ids, 0)
    style = fn _message, _id, _syntax -> nil end

    Enum.reduce(1..64, {source, index, snapshot.cursor}, fn step, {source, index, cursor} ->
      source =
        source
        |> Source.append(generated_message(step))
        |> Source.update_at(0, fn _previous ->
          {:assistant, String.duplicate("row\n", rem(step, 5))}
        end)
        |> Source.update_at(1, fn {:tool_call, call} ->
          {:tool_call, %{call | collapsed: not call.collapsed}}
        end)
        |> Source.toggle_pin(1 + rem(step * 19, step + 2))

      assert {:changes, changes} = Source.since(source, cursor)
      {index, :follow} = Index.apply_changes(index, changes, :follow, %{}, style)
      cut = rem(step * 11, changes.count + 1)
      index = Index.set_cut(index, cut)
      assert_display(index, source, cut)

      {source, index, changes.cursor}
    end)
  end

  test "adjacent reads in finished history group, and a pin or a running call splits the run" do
    read = fn id ->
      {:tool_call, ToolCall.new(id, "read_file", %{"path" => id}) |> ToolCall.complete("ok")}
    end

    source = Source.new([{:user, "look"}, read.("a")], ~U[2026-01-01 00:00:00Z], make_ref())
    {:snapshot, seed} = Source.since(source, :snapshot)
    index = Index.new(seed.entries, seed.pinned_ids, 0)
    style = fn _message, _id, _syntax -> nil end

    step = fn {source, index, cursor}, change ->
      source = change.(source)
      {:changes, changes} = Source.since(source, cursor)
      {next, :follow} = Index.apply_changes(index, changes, :follow, %{}, style)
      assert_display(next, source, 0)

      # The keyed changes carry the old display to the new one: folded rows are deleted, the run's row is put.
      patched =
        index
        |> Index.presentation_changes(next)
        |> Enum.reduce(Map.new(Index.presentation_entries(index)), fn
          {:put, key, item}, display -> Map.put(display, key, item)
          {:delete, key}, display -> Map.delete(display, key)
        end)

      assert Enum.sort(patched) == Enum.sort(Index.presentation_entries(next))
      {source, next, changes.cursor}
    end

    shown = fn index ->
      Enum.map(Index.presentation(index), fn {id, _message, _style} -> id end)
    end

    {source, index, cursor} =
      step.({source, index, seed.cursor}, &Source.append_many(&1, [read.("b"), read.("c")]))

    assert shown.(index) == [1, 2]

    {source, index, cursor} = step.({source, index, cursor}, &Source.toggle_pin(&1, 3))
    assert shown.(index) == [1, 2, 3, 4]

    {source, index, cursor} = step.({source, index, cursor}, &Source.toggle_pin(&1, 3))
    running = {:tool_call, ToolCall.new("d", "read_file", %{"path" => "d"})}
    {_source, index, _cursor} = step.({source, index, cursor}, &Source.append(&1, running))
    assert shown.(index) == [1, 2, 5]
  end

  test "only the finished turn is grouped as parallel reads complete out of order" do
    read = fn id -> {:tool_call, ToolCall.new(id, "read_file", %{"path" => id})} end
    complete = fn {:tool_call, call} -> {:tool_call, ToolCall.complete(call, "ok")} end

    source =
      Source.new(
        [{:user, "earlier"}, complete.(read.("a")), complete.(read.("b")), {:user, "now"}],
        ~U[2026-01-01 00:00:00Z],
        make_ref()
      )

    {:snapshot, seed} = Source.since(source, :snapshot)
    index = Index.new(seed.entries, seed.pinned_ids, 0)
    style = fn _message, _id, _syntax -> nil end
    waiting = Source.append_many(source, [read.("c"), read.("d"), read.("e")])
    {:changes, starts} = Source.since(waiting, seed.cursor)
    {active, :follow} = Index.apply_changes(index, starts, :follow, %{}, style, 4)

    assert displayed_tools(active) == [
             {2, ToolGroup.name()},
             {5, "read_file"},
             {6, "read_file"},
             {7, "read_file"}
           ]

    {completed, active, _cursor} =
      Enum.reduce([5, 6, 4], {waiting, active, starts.cursor}, fn ordinal,
                                                                  {source, previous, cursor} ->
        revised = Source.update_at(source, ordinal, complete)
        {:changes, changes} = Source.since(revised, cursor)
        {active, :follow} = Index.apply_changes(previous, changes, :follow, %{}, style, 4)
        assert [{:put, {3, ^ordinal}, _}] = Index.presentation_changes(previous, active)
        {revised, active, changes.cursor}
      end)

    {:snapshot, snapshot} = Source.since(completed, :snapshot)
    reopened = Index.new(snapshot.entries, snapshot.pinned_ids, 0, 4)
    assert displayed_tools(reopened) == displayed_tools(active)
    assert displayed_tools(Index.set_cut(reopened, 5)) == [{6, "read_file"}, {7, "read_file"}]

    {settled, :follow} = Index.set_live_from(active, :follow, nil, %{}, style)
    assert displayed_tools(settled) == [{2, ToolGroup.name()}, {5, ToolGroup.name()}]

    assert [
             {:put, {3, 4}, {5, {:tool_call, %{args: %{"sentence" => "Read 3 files"}}}, _}},
             {:delete, {3, 5}},
             {:delete, {3, 6}}
           ] = Index.presentation_changes(active, settled)
  end

  test "one arrival can settle a previous turn and preserve the new turn's distinct reads" do
    read = fn id ->
      {:tool_call, ToolCall.new(id, "read_file", %{"path" => id}) |> ToolCall.complete("ok")}
    end

    source =
      Source.new(
        [{:user, "earlier"}, read.("a"), read.("b")],
        ~U[2026-01-01 00:00:00Z],
        make_ref()
      )

    {:snapshot, seed} = Source.since(source, :snapshot)
    index = Index.new(seed.entries, seed.pinned_ids, 0, 1)

    next =
      Source.append_many(source, [
        {:user, "a note", [], :sent_now},
        read.("c"),
        {:user, "next turn"},
        read.("d"),
        read.("e")
      ])

    {:changes, changes} = Source.since(next, seed.cursor)
    reading = Index.start_line(index, 1)

    {updated, ^reading} =
      Index.apply_changes(index, changes, reading, %{}, fn _, _, _ -> nil end, 6)

    assert displayed_tools(updated) == [
             {2, ToolGroup.name()},
             {5, "read_file"},
             {7, "read_file"},
             {8, "read_file"}
           ]
  end

  defp displayed_tools(index) do
    for {id, {:tool_call, call}, _style} <- Index.presentation(index), do: {id, call.name}
  end

  defp generated_message(step) do
    case rem(step, 10) do
      7 ->
        {:tool_call,
         ToolCall.new("read-#{step}", "read_file", %{"path" => "a#{step}.ex"})
         |> ToolCall.complete("ok")}

      8 ->
        {:tool_call,
         ToolCall.new("grep-#{step}", "grep", %{"pattern" => "p#{step}"})
         |> ToolCall.complete("ok")}

      9 ->
        {:tool_call,
         ToolCall.new("find-#{step}", "find", %{"name" => "*.ex"}) |> ToolCall.complete("ok")}

      0 ->
        {:user, "é界 #{step}"}

      1 ->
        {:assistant, "prose\n  ```elixir\ncode #{step}"}

      2 ->
        {:assistant, "plain following an unclosed fence\n"}

      3 ->
        {:thinking, "hmm\nmore", true, nil}

      4 ->
        {:usage, MingaAgent.TurnUsage.new()}

      5 ->
        {:system, "notice\n\nsecond paragraph", :warning}

      6 ->
        {:assistant, ""}
    end
  end

  defp assert_display(index, source, cut) do
    pairs = Source.messages_with_ids(source)
    pins = Source.pinned_ids(source)
    {hidden, suffix} = Enum.split(pairs, cut)
    prefix = Enum.filter(hidden, fn {id, _} -> MapSet.member?(pins, id) end)

    pinned_separator =
      if prefix == [], do: [], else: [{4_000_000_001, {:system, "── pinned ──", :info}}]

    hidden_separator =
      if hidden == [],
        do: [],
        else: [
          {4_000_000_002, {:system, "── #{length(hidden)} earlier messages hidden ──", :info}}
        ]

    expected = prefix ++ pinned_separator ++ hidden_separator ++ group_reads(suffix, pins)

    assert Enum.map(Index.presentation(index), fn {id, message, _style} -> {id, message} end) ==
             expected

    {lines, separators} =
      Enum.reduce(expected, {0, 0}, fn {id, message}, {start, separators} ->
        assert Index.start_line(index, id) == start
        types = reference_types(message)

        for {type, offset} <- Enum.with_index(types ++ [:empty]),
            start + offset < Index.line_count(index) do
          assert Index.line_at(index, start + offset) == {id, message, offset, type}
        end

        {start + length(types) + 1, separators + 1}
      end)

    assert Index.line_count(index) == if(separators == 0, do: 0, else: lines - 1)
    assert Index.line_at(index, Index.line_count(index)) == nil
  end

  # The reference grouping: adjacent finished reads and searches that are not pinned show as their first call's row.
  defp group_reads(pairs, pins) do
    groupable? = fn {id, message} ->
      not MapSet.member?(pins, id) and ToolGroup.groupable?(message)
    end

    pairs
    |> Enum.chunk_by(fn pair -> if groupable?.(pair), do: :read, else: make_ref() end)
    |> Enum.map(fn
      [pair] ->
        pair

      [{id, _} | _] = run ->
        {id, ToolGroup.message(Enum.map(run, fn {_id, {:tool_call, call}} -> call end))}
    end)
  end

  defp reference_types({:assistant, text}) do
    {types, _open?} =
      text
      |> String.split("\n")
      |> Enum.map_reduce(false, fn line, open? ->
        fence? = String.starts_with?(String.trim_leading(line), "```")
        {if(open? or fence?, do: :code, else: :text), open? != fence?}
      end)

    types
  end

  defp reference_types({:user, text}), do: Enum.map(String.split(text, "\n"), fn _ -> :text end)

  defp reference_types({:thinking, text, _, _}),
    do: Enum.map(String.split(text, "\n"), fn _ -> :thinking end)

  defp reference_types({:system, text, _}),
    do: Enum.map(String.split(text, "\n"), fn _ -> :system end)

  defp reference_types({:tool_call, call}),
    do: Enum.map(String.split(String.slice(call.result, 0, 500), "\n"), fn _ -> :tool end)

  defp reference_types({:usage, _}), do: [:usage]
end
