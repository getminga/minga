defmodule MingaEditor.Renderer.SearchHighlightTest do
  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers, only: [start_buffer: 1]

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias Minga.Editing.Search.Match
  alias Minga.Mode.CommandState
  alias Minga.Mode.SubstituteConfirmState
  alias MingaEditor.RenderPipeline.ContentHelpers
  alias MingaEditor.Renderer.SearchHighlight
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Theme

  test "global substitute preview returns output-byte spans in buffer order" do
    workspace =
      SessionState.transition_mode(%SessionState{}, :command, CommandState.new("%s/x/é/g"))

    editor = %EditorState{workspace: workspace}
    buffer = start_buffer(String.duplicate("\n", 10) <> "αx x\nunchanged\nxx!")
    {:ok, snapshot} = Buffer.render_lines(buffer, Buffer.sync_revision(buffer), 10, 3)

    assert {["αé é", "unchanged", "éé!"],
            [
              %Match{line: 10, col: 2, length: 2},
              %Match{line: 10, col: 5, length: 2},
              %Match{line: 12, col: 0, length: 2},
              %Match{line: 12, col: 2, length: 2}
            ]} =
             SearchHighlight.maybe_substitute_preview(editor, snapshot.lines, 10, snapshot)
  end

  test "current-line and explicit range previews leave other lines unchanged" do
    buffer = start_buffer("x\nx\nx\nx")
    :ok = Buffer.move_to(buffer, {1, 0})
    {:ok, snapshot} = Buffer.render_lines(buffer, Buffer.sync_revision(buffer), 0, 4)

    for {command, expected, matches} <- [
          {"s/x/é/g", ["x", "é", "x", "x"], [Match.new(1, 0, 2)]},
          {"2,3s/x/é/g", ["x", "é", "é", "x"], [Match.new(1, 0, 2), Match.new(2, 0, 2)]}
        ] do
      workspace =
        SessionState.transition_mode(%SessionState{}, :command, CommandState.new(command))

      editor = %EditorState{workspace: workspace}

      assert SearchHighlight.maybe_substitute_preview(editor, snapshot.lines, 0, snapshot) ==
               {expected, matches}
    end
  end

  test "advancing confirmation repaints the current match without changing visible matches" do
    lines = ["x", " x"]
    first = Match.new(0, 0, 1)
    second = Match.new(1, 1, 1)
    matches = [first, second]
    mode_state = SubstituteConfirmState.new(matches, "x", "y", Enum.join(lines, "\n"), self(), 0)
    workspace = SessionState.transition_mode(%SessionState{}, :substitute_confirm, mode_state)
    editor = %EditorState{workspace: workspace}

    base = Decorations.new()
    colors = %Theme.Search{current_bg: 0xFF6C6B, highlight_bg: 0xECBE7B, highlight_fg: 0x282C34}
    assert SearchHighlight.search_matches_for_lines(editor, lines, 0) == matches
    current = SearchHighlight.current_confirm_match(editor)
    assert current == first
    key = SearchHighlight.composition_key(editor, 0, 0)

    {before_decorations, cache} =
      ContentHelpers.merge_search_decorations(base, matches, current, colors, nil)

    assert background(before_decorations, 0) == colors.current_bg
    assert background(before_decorations, 1) == colors.highlight_bg

    next = SubstituteConfirmState.skip(mode_state)
    workspace = SessionState.transition_mode(workspace, :substitute_confirm, next)
    editor = %{editor | workspace: workspace}

    assert SearchHighlight.search_matches_for_lines(editor, lines, 0) == matches
    current = SearchHighlight.current_confirm_match(editor)
    assert current == second
    refute SearchHighlight.composition_key(editor, 0, 0) == key

    {after_decorations, _cache} =
      ContentHelpers.merge_search_decorations(base, matches, current, colors, cache)

    assert background(after_decorations, 0) == colors.highlight_bg
    assert background(after_decorations, 1) == colors.current_bg

    editor = %{editor | workspace: SessionState.transition_mode(workspace, :normal)}
    assert SearchHighlight.current_confirm_match(editor) == nil
  end

  test "word search highlights complete matches and changing to a substring query repaints them" do
    alias MingaEditor.RenderPipeline.WorkspaceIntent
    alias MingaEditor.State.Search

    lines = ["éclair xéclair éclair", "éclairx"]
    search = Search.record(%Search{}, "éclair", :forward, cursor_word: true)
    workspace = SessionState.set_search(%SessionState{}, search)
    projection = Search.render_snapshot(search, nil, {0, 0})
    state = %{workspace: WorkspaceIntent.from_workspace(workspace, projection)}

    assert SearchHighlight.search_matches_for_lines(state, lines, 0) ==
             [Match.new(0, 0, 7), Match.new(0, 17, 7)]

    substring = Search.record(search, "éclair", :forward)
    workspace = SessionState.set_search(workspace, substring)
    next = %{workspace: WorkspaceIntent.from_workspace(workspace, projection)}

    refute SearchHighlight.composition_key(state, 0, 0) ==
             SearchHighlight.composition_key(next, 0, 0)

    assert SearchHighlight.search_matches_for_lines(next, lines, 0) ==
             [Match.new(0, 0, 7), Match.new(0, 9, 7), Match.new(0, 17, 7), Match.new(1, 0, 7)]
  end

  test "agent transcript incremental search does not highlight matches in a split file buffer" do
    alias Minga.Mode.SearchState
    alias MingaEditor.RenderPipeline.WorkspaceIntent
    alias MingaEditor.State.Search

    lines = ["needle in file buffer"]

    agent_workspace =
      %SessionState{keymap_scope: :agent}
      |> SessionState.transition_mode(:search, %SearchState{direction: :forward, input: "needle"})

    intent_state = %{
      workspace:
        WorkspaceIntent.from_workspace(
          agent_workspace,
          Search.render_snapshot(%Search{}, nil, {0, 0})
        )
    }

    assert SearchHighlight.search_matches_for_lines(intent_state, lines, 0) == []

    # If the file buffer already had its own prior search, it stays intact instead of picking up "needle".
    prior_search = Search.record(%Search{}, "buffer", :forward)
    with_prior_file_search = SessionState.set_search(agent_workspace, prior_search)

    with_prior_state = %{
      workspace:
        WorkspaceIntent.from_workspace(
          with_prior_file_search,
          Search.render_snapshot(prior_search, nil, {0, 0})
        )
    }

    assert SearchHighlight.search_matches_for_lines(with_prior_state, lines, 0) == [
             Match.new(0, 15, 6)
           ]

    # When searching a normal file buffer (:editor scope), :search input highlights as usual.
    editor_workspace =
      %SessionState{keymap_scope: :editor}
      |> SessionState.transition_mode(:search, %SearchState{direction: :forward, input: "needle"})

    editor_state = %{
      workspace:
        WorkspaceIntent.from_workspace(
          editor_workspace,
          Search.render_snapshot(%Search{}, nil, {0, 0})
        )
    }

    assert SearchHighlight.search_matches_for_lines(editor_state, lines, 0) == [
             Match.new(0, 0, 6)
           ]
  end

  defp background(decorations, line) do
    [highlight] = Decorations.highlights_for_line(decorations, line)
    highlight.style.bg
  end
end
