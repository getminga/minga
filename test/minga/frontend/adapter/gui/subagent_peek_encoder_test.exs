defmodule Minga.Frontend.Adapter.GUI.SubagentPeekEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{AgentTranscriptEncoder, Caches, SubagentPeekEncoder}
  alias Minga.Frontend.Adapter.GUI.SubagentPeekTranscriptEncoder
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.{AgentChat, SubagentPeek}

  test "the same message ID in a sibling cannot reuse the previous child's wire base" do
    first = model("child-a", [{1, {:user, "first"}}])
    second = model("child-b", [{1, {:user, "second"}}])

    parent = %AgentChat{
      visible?: true,
      transcript_epoch: 9,
      resident_messages: [{1, {:user, "parent"}}]
    }

    {_, caches} = AgentTranscriptEncoder.encode(parent, Caches.new())
    parent_base = caches.last_agent_transcript
    opcode = Opcodes.gui_subagent_peek_transcript()

    {initial, caches} = SubagentPeekTranscriptEncoder.encode(first, caches)
    assert <<^opcode, _bytes::32, 1, 0, 9::32, _::binary>> = initial
    assert {nil, ^caches} = SubagentPeekTranscriptEncoder.encode(first, caches)

    running = model("child-a", [{1, {:user, "first"}}, {2, {:assistant, "partial"}}])
    {delta, caches} = SubagentPeekTranscriptEncoder.encode(running, caches)
    assert <<^opcode, _bytes::32, 1, 1, 9::32, _::binary>> = delta

    {replacement, caches} = SubagentPeekTranscriptEncoder.encode(second, caches)
    assert <<^opcode, _bytes::32, 1, 0, 9::32, _::binary>> = replacement
    assert caches.last_agent_transcript == parent_base
  end

  test "a closed peek retains parent steps but emits no child transcript" do
    model = %SubagentPeek{
      parent_window_id: 7,
      steps: [{42, "token", "Started Audit", "1 of 2 reports in"}]
    }

    opcode = Opcodes.gui_subagent_peek()
    {frame, caches} = SubagentPeekEncoder.encode(model, Caches.new())
    assert <<^opcode, _size::32, 7::16, 1::16, 42::32, 5::16, "token", _::binary>> = frame
    assert {nil, ^caches} = SubagentPeekEncoder.encode(model, caches)
    assert {nil, ^caches} = SubagentPeekTranscriptEncoder.encode(model, caches)
  end

  test "peek metadata and its child transcript encode as separate scoped commands" do
    model = %SubagentPeek{
      parent_window_id: 12,
      steps: [{77, "child-one", "Started Citation Audit", "1 of 2 reports in"}],
      parent_rect: {0, 0, 40, 30},
      peek_rect: {0, 41, 40, 30},
      pane: %{
        window_id: 13,
        token: "child-one",
        parent: "Find sources",
        title: "Citation Audit",
        state: :done,
        elapsed: "3m",
        index: 1,
        siblings: [{"child-one", "Citation Audit", :done}, {"child-two", "Review", :working}],
        brief: "Check citations",
        brief_open?: false,
        result: "Vérifié",
        prompt: "",
        cursor: {0, 0},
        focused?: true,
        editing?: false,
        sending?: false,
        notice: nil
      },
      transcript: {7, [{77, {:assistant, "First child only"}}], false}
    }

    {metadata, caches} = SubagentPeekEncoder.encode(model, Caches.new())
    {child, _caches} = SubagentPeekTranscriptEncoder.encode(model, caches)

    peek_op = Opcodes.gui_subagent_peek()
    result = "Vérifié"
    result_size = byte_size(result)

    assert <<^peek_op, size::32, payload::binary-size(size)>> = metadata

    assert <<12::16, 1::16, 77::32, 9::16, "child-one", 22::16, "Started Citation Audit", 17::16,
             "1 of 2 reports in", 1, 13::16, 0::16, 0::16, 40::16, 30::16, 0::16, 41::16, 40::16,
             30::16, 9::16, "child-one", 12::16, "Find sources", 14::16, "Citation Audit", _state,
             2, "3m", 1::16, 2::16, 9::16, "child-one", 14::16, "Citation Audit", _done, 9::16,
             "child-two", 6::16, "Review", _working, 15::32, "Check citations", ^result_size::32,
             "Vérifié", 0::32, 0::32, 0::32, flags, 0::16>> = payload

    assert Bitwise.band(flags, 0x01) == 0x01
    assert Bitwise.band(flags, 0x10) == 0x10

    transcript_op = Opcodes.gui_subagent_peek_transcript()
    text = "First child only"

    assert <<^transcript_op, size::32, payload::binary-size(size)>> = child

    assert <<1, 0, 7::32, 0, 1::32, 77::32, _body_size::32, 0x02, 16::32, ^text::binary>> =
             payload
  end

  test "peek child transcript encodes markdown table blocks identically to main transcript" do
    alias Minga.RenderModel.UI.AgentChat.MarkdownBlock

    table =
      MarkdownBlock.table(
        99,
        [:left, :right],
        [[{"Col", 0, 0, 0x01}], [{"Val", 0, 0, 0x01}]],
        [[[{"ok", 0, 0, 0}], [{"1", 0, 0, 0x10}]]]
      )

    peek = model("child-table", [{10, {:assistant_markdown, [table]}}])
    {child, _caches} = SubagentPeekTranscriptEncoder.encode(peek, Caches.new())
    peek_op = Opcodes.gui_subagent_peek_transcript()

    assert <<^peek_op, size::32, payload::binary-size(size)>> = child
    assert <<1, 0, 9::32, 0, 1::32, 10::32, body_len::32, body::binary-size(body_len)>> = payload

    assert body ==
             Minga.Frontend.Adapter.GUI.AgentChatMessageCodec.encode_message_body(
               {:assistant_markdown, [table]}
             )
  end

  test "details (0xC4) encodes assignment, provenance, and formatted brief markdown blocks with tables" do
    alias Minga.Frontend.Adapter.GUI.SubagentPeekDetailsEncoder
    alias Minga.RenderModel.UI.AgentChat.MarkdownBlock

    table =
      MarkdownBlock.table(
        2,
        [:left, :right],
        [[{"Area", 0, 0, 0x01}], [{"Count", 0, 0, 0x01}]],
        [[[{"UI", 0, 0, 0}], [{"3", 0, 0, 0x10}]]]
      )

    details = %{
      window_id: 13,
      token: "child-one",
      assignment: "Audit the Peek layout",
      model: "claude-sonnet-4-5",
      model_source: :explicit,
      thinking_level: "High",
      thinking_source: :inherited,
      brief_blocks: [
        MarkdownBlock.heading(0, 2, [[{"Task", 0, 0, 0}]]),
        MarkdownBlock.paragraph(1, [[{"Check tables", 0, 0, 0}]]),
        table
      ]
    }

    model = %SubagentPeek{details: details}
    opcode = Opcodes.gui_subagent_peek_details()

    {frame, caches} = SubagentPeekDetailsEncoder.encode(model, Caches.new())
    assert <<^opcode, size::32, payload::binary-size(size)>> = frame
    assert byte_size(payload) > 0
    assert {nil, ^caches} = SubagentPeekDetailsEncoder.encode(model, caches)

    assert <<13::16, 9::16, "child-one", 21::32, "Audit the Peek layout", 17::16,
             "claude-sonnet-4-5", 3, 4::16, "High", 2, 3::16, _blocks::binary>> = payload
  end

  test "details (0xC4) forces empty model/thinking strings when unavailable or unsupported" do
    alias Minga.Frontend.Adapter.GUI.SubagentPeekDetailsEncoder

    details = %{
      window_id: 5,
      token: "child-x",
      assignment: "Inspect",
      model: "should-be-cleared",
      model_source: :unavailable,
      thinking_level: "should-be-cleared",
      thinking_source: :unsupported,
      brief_blocks: []
    }

    opcode = Opcodes.gui_subagent_peek_details()
    frame = SubagentPeekDetailsEncoder.encode_command(details)
    assert <<^opcode, size::32, payload::binary-size(size)>> = frame

    assert <<5::16, 7::16, "child-x", 7::32, "Inspect", 0::16, 0, 0::16, 1, 0::16>> = payload
  end

  test "SubagentPeek orders Task/Objective/Goal before role setup and shared context" do
    raw = """
    You are a careful reviewer. Do not edit files.

    ## Context

    Shared notes about the repo.

    ## Task

    Verify the Peek Markdown renderer and partial search labels.

    ## Constraints

    Keep the capture bound intact.
    """

    assert SubagentPeek.extract_assignment(raw) ==
             "Verify the Peek Markdown renderer and partial search labels."

    ordered = SubagentPeek.order_brief_assignment_first(raw)
    assert String.starts_with?(ordered, "## Task\n\nVerify the Peek Markdown renderer")
    assert ordered =~ "You are a careful reviewer."
    assert ordered =~ "## Context"
    assert ordered =~ "## Constraints"
  end

  test "SubagentPeek ignores headings inside fenced code blocks and preserves empty assignment headings" do
    fenced = """
    ## Setup

    ```markdown
    ## Task

    Fake task inside a fence.
    ```

    ### Objective

    Real assignment text.

    ```sh
    # Not a heading boundary
    echo ok
    ```

    More real assignment text.

    ### After

    Trailing notes.
    """

    assert SubagentPeek.extract_assignment(fenced) ==
             "Real assignment text.\n\n```sh\n# Not a heading boundary\necho ok\n```\n\nMore real assignment text."

    ordered = SubagentPeek.order_brief_assignment_first(fenced)
    assert String.starts_with?(ordered, "### Objective\n\nReal assignment text.")
    assert ordered =~ "# Not a heading boundary"
    assert ordered =~ "Fake task inside a fence."
    assert ordered =~ "### After"

    empty_heading = """
    ## Context

    Shared context before empty heading.

    ## Goal

    ## Notes

    Follow-up notes.
    """

    reordered_empty = SubagentPeek.order_brief_assignment_first(empty_heading)
    assert String.starts_with?(reordered_empty, "## Goal\n\n## Context")
    assert reordered_empty =~ "## Notes"
  end

  test "SubagentPeek orders real AgentType.prompt/3 output with inner ## Objective ahead of role and context" do
    task = """
    ## Objective

    Audit the remote-host indicator in narrow splits.

    ## Details

    Check macOS and GTK.
    """

    kickoff =
      MingaAgent.Subagent.AgentType.prompt(:scout, "Shared context across siblings.", task)

    ordered = SubagentPeek.order_brief_assignment_first(kickoff, task)

    assert String.starts_with?(
             ordered,
             "## Task\n\n## Objective\n\nAudit the remote-host indicator in narrow splits."
           )

    {objective_pos, _} = :binary.match(ordered, "## Objective")
    {role_pos, _} = :binary.match(ordered, "You are a scout child agent")
    {context_pos, _} = :binary.match(ordered, "## Context")
    assert objective_pos < role_pos
    assert objective_pos < context_pos
  end

  defp model(token, messages) do
    %SubagentPeek{pane: %{token: token}, transcript: {9, messages, false}}
  end
end
