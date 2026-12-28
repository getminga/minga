defmodule MingaEditor.RenderModel.UI.MessageImagesTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.{
    AgentQueueImagesEncoder,
    AgentTranscriptImagesEncoder,
    Caches
  }

  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.{AgentChat, Queue}
  alias MingaAgent.Session.QueuedInputSummary
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.QueueBuilder
  alias MingaEditor.RenderPipeline.{Intent, TestHelpers}
  alias MingaEditor.UI.FontRegistry

  @op_message_images Opcodes.gui_message_images()

  test "AgentTranscriptImagesEncoder emits on change, skips identical frames, and clears on hide" do
    sha = String.duplicate("a", 64)

    img = %{
      start_byte: 4,
      end_byte: 13,
      label: "[Image 1]",
      filename: "shot.png",
      media_type: "image/png",
      byte_size: 1024,
      sha256: sha,
      available?: true
    }

    gone = %{img | start_byte: 14, end_byte: 23, label: "[Image 2]", available?: false}

    # Initial empty state emits nothing.
    assert {nil, caches} = AgentTranscriptImagesEncoder.encode(%AgentChat{}, Caches.new())

    chat = %AgentChat{visible?: true, message_images: [{10, [img, gone]}]}
    assert {cmd, caches} = AgentTranscriptImagesEncoder.encode(chat, caches)
    assert <<@op_message_images, _len::32, 0::8, 1::32, 10::64, 2::8, _rest::binary>> = cmd
    assert cmd =~ sha

    # Identical state emits nothing.
    assert {nil, caches} = AgentTranscriptImagesEncoder.encode(chat, caches)

    # Hiding emits an empty snapshot to clear frontend state.
    assert {clear_cmd, caches} = AgentTranscriptImagesEncoder.encode(%AgentChat{}, caches)
    assert <<@op_message_images, 5::32, 0::8, 0::32>> = clear_cmd

    # Subsequent hidden state emits nothing.
    assert {nil, _caches} = AgentTranscriptImagesEncoder.encode(%AgentChat{}, caches)
  end

  test "QueueBuilder locates image spans against final preview text and strips references" do
    sha = String.duplicate("b", 64)

    ref = %Reference{
      token: "artifact:1:#{String.duplicate("1", 64)}:#{String.duplicate("2", 32)}",
      media_type: "image/png",
      bytes: 2048,
      sha256: sha
    }

    entry = %QueuedInputSummary{
      identity: {5, 1},
      kind: :follow_up,
      preview: "\n\tsee [Image 1]",
      attachment_count: 1,
      attachments: ["Image"],
      images: [
        %{
          start_byte: 6,
          end_byte: 15,
          label: "[Image 1]",
          filename: "/Users/me/before.png",
          media_type: "image/png",
          byte_size: 2048,
          sha256: sha,
          available?: true,
          reference: ref
        }
      ]
    }

    queue =
      %QueueSurface{}
      |> QueueSurface.bind({"saved", :c.pid(0, 0, 0), "saved"})
      |> QueueSurface.open(:composer)
      |> QueueSurface.refresh({"saved", :c.pid(0, 0, 0), "saved"}, %{
        pending: [entry],
        removed: []
      })

    state = TestHelpers.base_state()
    intent = Intent.from_editor_state(state)
    workspace = %{intent.workspace | agent_ui: %{intent.workspace.agent_ui | queue: queue}}

    ctx = %Context{
      intent: %{intent | frame: %{intent.frame | shell_state: :not_traditional}},
      workspace: workspace,
      windows: state.workspace.windows,
      layout: MingaEditor.Layout.compute(state),
      font_registry: FontRegistry.new(),
      title: "Minga"
    }

    model = QueueBuilder.build(ctx, true)
    assert [row] = model.pending
    assert row.label == "1"
    assert row.preview == "    see [Image 1]"
    assert [{5, [img]}] = model.message_images
    assert img.filename == "before.png"
    refute Map.has_key?(img, :reference)
    assert binary_part(row.preview, img.start_byte, img.end_byte - img.start_byte) == "[Image 1]"

    assert {cmd, caches} = AgentQueueImagesEncoder.encode(model, Caches.new())
    assert <<@op_message_images, _len::32, 1::8, 1::32, 5::64, 1::8, _rest::binary>> = cmd
    assert {nil, _caches} = AgentQueueImagesEncoder.encode(model, caches)
    assert {clear_cmd, _caches} = AgentQueueImagesEncoder.encode(%Queue{}, caches)
    assert <<@op_message_images, 5::32, 1::8, 0::32>> = clear_cmd
  end

  test "QueueBuilder preserves real attachment spans after literal [Image 1] and keeps clipped spans at {0, 0}" do
    sha1 = String.duplicate("c", 64)
    sha2 = String.duplicate("d", 64)

    literal_entry =
      QueuedInputSummary.new(
        {6, 1,
         [
           ReqLLM.Message.ContentPart.text("\tPlease compare [Image 1] with this: [Image 1]"),
           ReqLLM.Message.ContentPart.image(<<0, 1>>, "image/png", %{
             label: "[Image 1]",
             filename: "real.png",
             media_type: "image/png",
             byte_size: 512,
             sha256: sha1
           })
         ], [], "\tPlease compare [Image 1] with this: [Image 1]"},
        :follow_up
      )

    clipped_text = "Literal [Image 1] on line 1\nline 2\nline 3\nline 4\nreal [Image 1]"

    clipped_entry =
      QueuedInputSummary.new(
        {7, 1,
         [
           ReqLLM.Message.ContentPart.text(clipped_text),
           ReqLLM.Message.ContentPart.image(<<0, 1>>, "image/png", %{
             label: "[Image 1]",
             filename: "below.png",
             media_type: "image/png",
             byte_size: 600,
             sha256: sha2
           })
         ], [], clipped_text},
        :follow_up
      )

    queue =
      %QueueSurface{}
      |> QueueSurface.bind({"saved", :c.pid(0, 0, 0), "saved"})
      |> QueueSurface.open(:composer)
      |> QueueSurface.refresh({"saved", :c.pid(0, 0, 0), "saved"}, %{
        pending: [literal_entry, clipped_entry],
        removed: []
      })

    state = TestHelpers.base_state()
    intent = Intent.from_editor_state(state)
    workspace = %{intent.workspace | agent_ui: %{intent.workspace.agent_ui | queue: queue}}

    ctx = %Context{
      intent: %{intent | frame: %{intent.frame | shell_state: :not_traditional}},
      workspace: workspace,
      windows: state.workspace.windows,
      layout: MingaEditor.Layout.compute(state),
      font_registry: FontRegistry.new(),
      title: "Minga"
    }

    model = QueueBuilder.build(ctx, true)
    assert [row1, _row2] = model.pending
    assert row1.preview == "    Please compare [Image 1] with this: [Image 1]"
    assert [{6, [img1]}, {7, [img2]}] = model.message_images
    assert img1.start_byte == byte_size("    Please compare [Image 1] with this: ")
    assert img1.end_byte == byte_size(row1.preview)

    assert binary_part(row1.preview, img1.start_byte, img1.end_byte - img1.start_byte) ==
             "[Image 1]"

    assert {img2.start_byte, img2.end_byte} == {0, 0}
  end
end
