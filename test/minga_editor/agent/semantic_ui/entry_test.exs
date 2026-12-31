defmodule MingaEditor.Agent.SemanticUI.EntryTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.AgentChat.{ApprovalView, ToolCallView, Usage}

  alias Minga.RenderModel.UI.ExtensionPanel.Content.{
    Separator,
    StyledRun,
    StyledText,
    Text,
    Unknown
  }

  alias Minga.RenderModel.UI.ExtensionPanel.Panel
  alias MingaEditor.Agent.SemanticUI.Entry

  @source {:extension, :fixture}

  test "panels and dashboard sections accept the same ordered content" do
    for surface <- [:panel, :dashboard_section],
        blocks <- [[], [%Unknown{}, %Separator{}, %Text{text: "note"}]] do
      payload = payload(surface, blocks)
      assert {:ok, %Entry{payload: ^payload}} = new(surface, payload)
    end
  end

  test "invalid nested content keeps the surface error ahead of action errors" do
    nested = %StyledRun{text: "note", fg: 0, attrs: %{bold?: :invalid}}

    for surface <- [:panel, :dashboard_section] do
      assert {:ok, entry} = new(surface, payload(surface, []))

      for blocks <- [%{}, [nested], [%StyledText{runs: [nested]}]] do
        invalid = payload(surface, blocks)
        assert {:error, {:invalid_payload, ^surface}} = new(surface, invalid)
        assert {:error, {:invalid_payload, ^surface}} = Entry.publish(entry, invalid, :invalid)
      end
    end
  end

  test "an invalid block short-circuits before the unvisited tail" do
    for surface <- [:panel, :dashboard_section] do
      assert {:error, {:invalid_payload, ^surface}} =
               new(surface, payload(surface, [:bad_block | :improper_tail]))

      assert {:error, {:invalid_payload, ^surface}} =
               new(surface, payload(surface, [%Unknown{} | :improper_tail]))
    end
  end

  test "panel metadata is checked before its content is traversed" do
    panel = payload(:panel, [%Unknown{} | :improper_tail])
    invalid_size = %{panel | size: {:percent, 0}}
    assert new(:panel, invalid_size) == {:error, {:invalid_payload, :panel}}

    missing_size = Map.delete(panel, :size)
    assert new(:panel, missing_size) == {:error, {:invalid_payload, :panel}}

    assert new(:panel, %{missing_size | extension: nil}) == {:error, {:invalid_payload, :panel}}
  end

  test "transcript notices keep atom levels but reject invalid text or non-atom levels" do
    warning = {:system, "Check this result", :warning}
    assert {:ok, %Entry{payload: ^warning} = note} = new(:transcript_enrichment, warning)

    for invalid <- [
          {:system, <<0xFF>>, :warning},
          {:system, "Invalid\0text", :warning},
          {:system, "Check this result", "warning"}
        ] do
      assert {:error, {:invalid_payload, :transcript_enrichment}} = Entry.publish(note, invalid)
    end
  end

  test "accepts bounded transcript views without changing their render data" do
    lines = [[{"line", 0xFF_FFFF, 0, 0xFF, "https://example.com"}]]
    attachment = %{label: "icon", media_type: "image/png", start_byte: 0, end_byte: 2}

    tool = %ToolCallView{
      name: "Read",
      state: :done,
      status: :complete,
      duration_ms: 0xFFFF_FFFF,
      diff_counts: {2, 3},
      preview_kind: :target,
      preview_lines: ["file"]
    }

    approval = %ApprovalView{
      tool_call_id: "tool",
      session_id: "session",
      request_id: "request",
      actions: [%{key: "y", label: "Approve", decision: :approve}],
      key_hint: {"esc esc", "answer with keys"}
    }

    for payload <- [
          {:user, "é", [attachment], :sent_now},
          {:assistant, "Ready"},
          {:styled_assistant, lines},
          {:thinking, "Thinking", true, 0xFFFF_FFFF},
          {:tool_call, tool},
          {:styled_tool_call, tool, lines},
          {:approval_tool_call, approval},
          {:system, "Finished", :info},
          {:usage, %Usage{input: 0xFFFF_FFFF, cost: 4294.967295}}
        ] do
      assert {:ok, %Entry{payload: ^payload}} = new(:transcript_enrichment, payload)
    end
  end

  defp new(surface, payload),
    do: Entry.new(@source, %{id: "fixture", surface: surface, payload: payload})

  defp payload(:dashboard_section, blocks), do: blocks

  defp payload(:panel, blocks) do
    %Panel{
      extension: "",
      panel_id: "",
      title: "",
      position: :float,
      size: {:lines, 1},
      visible?: false,
      content: blocks
    }
  end
end
