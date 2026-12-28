defmodule MingaEditor.UI.Picker.AgentDraftAttachmentSourceTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.Agent.UIState
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{AgentDraftAttachmentSource, Context}

  defp make_image(number, name, bytes) do
    ref = %Reference{
      token: "tok-#{number}",
      sha256: String.duplicate(Integer.to_string(number), 64),
      media_type: "image/png",
      bytes: bytes
    }

    Image.new(number, ref, name)
  end

  test "lists live composer images in number order with Open and Remove actions" do
    m1 = DraftImages.marker(1)
    m2 = DraftImages.marker(2)
    {:ok, buffer} = Buffer.start_link(content: "Compare #{m2} and #{m1}")

    images =
      DraftImages.new()
      |> DraftImages.put(1, make_image(1, "/some/dir/first.png", 421_888))
      |> DraftImages.put(2, make_image(2, "/some/dir/second.png", 292_864))

    ui = %UIState{} |> put_in([Access.key!(:panel), Access.key!(:prompt_buffer)], buffer)
    ui = put_in(ui, [Access.key!(:panel), Access.key!(:draft_images)], images)

    state = %State{
      workspace: %MingaEditor.Session.State{
        keymap_scope: :agent,
        agent_ui: ui
      }
    }

    opened = AgentDraftAttachmentSource.open(state)
    ctx = Context.from_editor_state(opened)

    assert {:ok, items, _meta} = AgentDraftAttachmentSource.async_fetch(ctx)
    assert [first, second] = items
    assert first.id == {:image, 1}
    assert first.label == "Image 1 · first.png"
    assert first.description == "PNG · 412 KB"
    assert second.id == {:image, 2}
    assert second.label == "Image 2 · second.png"
    assert second.description == "PNG · 286 KB"

    assert [{"Open image", :open_image}, {"Remove image", :remove_image}] =
             AgentDraftAttachmentSource.actions(first)
  end

  test "removing the last image without a saved draft closes the picker without an error notice" do
    m1 = DraftImages.marker(1)
    {:ok, buffer} = Buffer.start_link(content: m1)
    images = DraftImages.new() |> DraftImages.put(1, make_image(1, "only.png", 1024))

    ui = %UIState{} |> put_in([Access.key!(:panel), Access.key!(:prompt_buffer)], buffer)
    ui = put_in(ui, [Access.key!(:panel), Access.key!(:draft_images)], images)

    state = %State{
      workspace: %MingaEditor.Session.State{
        keymap_scope: :agent,
        agent_ui: ui
      }
    }

    opened = AgentDraftAttachmentSource.open(state)
    item = %MingaEditor.UI.Picker.Item{id: {:image, 1}, label: "Image 1 · only.png"}

    updated = AgentDraftAttachmentSource.on_action(:remove_image, item, opened)
    assert updated.shell_runtime.state.modal == :none
    assert updated.shell_runtime.state.notice.message == nil
  end
end
