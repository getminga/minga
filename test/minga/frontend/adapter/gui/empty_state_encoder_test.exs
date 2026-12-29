defmodule Minga.Frontend.Adapter.GUI.EmptyStateEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.Frontend.Adapter.GUI.EncodingError
  alias Minga.Frontend.Adapter.GUI.NewProjectModalEncoder
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.RenderModel.UI.EmptyState.Item
  alias Minga.RenderModel.UI.EmptyState.Section
  alias Minga.RenderModel.UI.NewProjectModal

  @op_gui_empty_state Minga.Protocol.Opcodes.gui_empty_state()
  @op_gui_new_project_modal Minga.Protocol.Opcodes.gui_new_project_modal()

  defp model do
    %EmptyState{
      visible?: true,
      place: :project,
      focused_id: "recent-1",
      title: "minga",
      path: "~/code/minga",
      project_icon: "minga",
      git_branch: "main",
      git_changed_count: 2,
      last_commit_age: "2 h ago",
      folder_note: "",
      needs_you_count: 1,
      working_count: 0,
      review_label: "Review 2 files",
      review_shortcut: "SPC a r",
      status: "main · 2 changed",
      note: "",
      composer_focused?: true,
      composer_text: "Refactor parser",
      composer_target_label: "minga",
      composer_is_scratch?: false,
      composer_placeholder: "Ask Minga about minga…",
      composer_focus_hint: "",
      model_label: "Sonnet 5",
      thinking_label: "Low",
      provider_status: :connected,
      installing_label: "",
      sections: [
        %Section{
          id: :recent,
          title: "Recent files",
          empty: "None.",
          active_count: 0,
          items: [
            %Item{
              id: "recent-1",
              kind: :recent_file,
              label: "a.ex",
              detail: "lib",
              meta: "2 h ago",
              jump_key: "1",
              icon: "x",
              icon_color: 0x61AFEF,
              icon_kind: :file,
              git_status: "M",
              line_hint: "Ln 12",
              dir_path: "lib",
              filename: "a.ex",
              error_count: 1,
              recency_label: "2h",
              pinned?: true,
              minga_edit?: true
            }
          ]
        },
        %Section{
          id: :recent_chats,
          title: "Recent chats",
          empty: "No chats.",
          active_count: 1,
          items: [
            %Item{
              id: "task-3",
              kind: :recent_chat,
              label: "Fix",
              detail: "Needs you",
              icon_kind: :chat,
              live_state: :needs_you,
              group: :active,
              is_scratch?: true,
              target_label: "Scratch",
              recency_label: "2m",
              snippet: "Approval pending"
            }
          ]
        }
      ]
    }
  end

  test "encodes the version 3 Home Hub payload layout including focused composer and text" do
    {cmd, _caches} = EmptyStateEncoder.encode(model(), Caches.new())

    assert <<@op_gui_empty_state, len::16, payload::binary-size(len)>> = cmd

    assert <<3::8, 1::8, 5::16, "minga", 12::16, "~/code/minga", 5::8, "minga", 4::16, "main",
             2::32, 7::8, "2 h ago", 0::16, 1::16, 0::16, 14::16, "Review 2 files", 7::8,
             "SPC a r", 17::16, "main · 2 changed", 0::16, 8::8, "recent-1", 1::8, 15::16,
             "Refactor parser", 5::8, "minga", 0::8, 24::16, "Ask Minga about minga…", 0::8,
             8::16, "Sonnet 5", 3::8, "Low", 1::8, 0::16, 2::8, rest::binary>> = payload

    # Recent files section (id 1) with flags 0x06 (pinned | minga_edit).
    assert <<1::8, 12::8, "Recent files", 5::16, "None.", 0::16, 1::8, 1::8, 8::8, "recent-1",
             4::16, "a.ex", 3::16, "lib", 7::16, "2 h ago", 1::8, "1", 0::8, 1::8, "x",
             0x61AFEF::32, 1::8, 0::8, 0::8, 0x06::8, 0::16, 0::16, 0::8, 0::32, 0::16, 1::8, "M",
             5::8, "Ln 12", 3::16, "lib", 4::16, "a.ex", 1::16, 2::8, "2h", 0::8, 0::16,
             rest::binary>> = rest

    # Recent chats section (id 7) with active_count 1, state needs_you (1), group active (1), flags 0x08 (is_scratch).
    assert <<7::8, 12::8, "Recent chats", 9::16, "No chats.", 1::16, 1::8, 6::8, 6::8, "task-3",
             3::16, "Fix", 9::16, "Needs you", 0::16, 0::8, 0::8, 0::8, 0::32, 4::8, 1::8, 1::8,
             0x08::8, 0::16, 0::16, 0::8, 0::32, 0::16, 0::8, 0::8, 0::16, 0::16, 0::16, 2::8,
             "2m", 7::8, "Scratch", 16::16, "Approval pending">> = rest
  end

  test "hidden state encodes a single visible=0 byte" do
    {cmd, _caches} = EmptyStateEncoder.encode(%EmptyState{visible?: false}, Caches.new())

    assert cmd == <<@op_gui_empty_state, 1::16, 0::8>>
  end

  test "nil model encodes as hidden" do
    {cmd, _caches} = EmptyStateEncoder.encode(nil, Caches.new())

    assert <<@op_gui_empty_state, 1::16, 0::8>> = cmd
  end

  test "fingerprint caching suppresses identical frames and re-emits on change" do
    {cmd1, caches} = EmptyStateEncoder.encode(model(), Caches.new())
    {cmd2, caches} = EmptyStateEncoder.encode(model(), caches)
    {cmd3, _caches} = EmptyStateEncoder.encode(%EmptyState{visible?: false}, caches)

    assert cmd1 != nil
    assert cmd2 == nil
    assert cmd3 == <<@op_gui_empty_state, 1::16, 0::8>>
  end

  test "NewProjectModalEncoder encodes opcode 0xBD with len32 framing" do
    modal = %NewProjectModal{
      visible?: true,
      is_existing_git?: false,
      submitting?: false,
      can_submit?: true,
      title: "New project",
      path_text: "~/code/pulse",
      resolved_path: "~/code/pulse",
      error: "",
      status_text: "Creates ~/code/pulse",
      create_hint: "",
      submit_label: "Create project",
      submit_key: "↩",
      cancel_label: "Cancel",
      cancel_key: "Esc",
      steps: ["1. mkdir -p", "2. git init"]
    }

    {cmd, caches} = NewProjectModalEncoder.encode(modal, Caches.new())
    assert <<@op_gui_new_project_modal, len::32, payload::binary-size(len)>> = cmd
    assert <<1::8, 0::8, 0::8, 1::8, 11::16, "New project", _rest::binary>> = payload
    assert {nil, _caches} = NewProjectModalEncoder.encode(modal, caches)
  end

  test "production v3 encoder rejects a 65,535-byte draft whose full Home payload exceeds 65,535 bytes" do
    oversized = %{model() | composer_text: String.duplicate("a", 65_535)}

    error =
      assert_raise EncodingError, fn ->
        EmptyStateEncoder.encode(oversized, Caches.new())
      end

    assert error.command == :gui_empty_state
    assert error.field == :payload
    assert error.max == EmptyStateEncoder.max_payload_bytes()
    assert error.actual > EmptyStateEncoder.max_payload_bytes()
  end

  test "production v3 encoder rejects sections with more than 255 items" do
    too_many_items =
      for i <- 1..256 do
        %Item{id: "task-#{i}", kind: :recent_chat, label: "Chat #{i}", icon_kind: :chat}
      end

    oversized = %{
      model()
      | sections: [%Section{id: :recent_chats, title: "Recent chats", items: too_many_items}]
    }

    error =
      assert_raise EncodingError, fn ->
        EmptyStateEncoder.encode(oversized, Caches.new())
      end

    assert error.command == :gui_empty_state
    assert error.field == :section_item_count
    assert error.actual == 256
    assert error.max == EmptyStateEncoder.max_section_items()
  end

  test "production v3 encoder encodes the largest supported snapshot inside 65,535 bytes" do
    next_items =
      for i <- 1..4 do
        %Item{
          id: "action-next-#{i}",
          kind: :action,
          label: "Action #{i}",
          chord: "SPC p #{i}",
          icon_kind: :action
        }
      end

    recent_items =
      for i <- 1..EmptyState.max_primary_rows() do
        %Item{
          id: "recent-#{i}",
          kind: :recent_file,
          label: "file_#{i}.ex",
          detail: "lib/nested/path",
          meta: "2 h ago",
          jump_key: Integer.to_string(i),
          icon_kind: :file,
          dir_path: "lib/nested/path",
          filename: "file_#{i}.ex",
          recency_label: "2h"
        }
      end

    chat_items =
      for i <- 1..EmptyState.max_recent_chats() do
        %Item{
          id: "task-session-#{i}",
          kind: :recent_chat,
          label: "Refactor subsystem #{i}",
          detail: "Working · step 2",
          meta: "just now",
          jump_key: if(i <= 9 - length(recent_items), do: Integer.to_string(i), else: nil),
          icon_kind: :chat,
          live_state: if(i == 1, do: :working, else: :done),
          group: if(i == 1, do: :active, else: :earlier),
          target_label: "minga",
          recency_label: "now",
          snippet: "Checking encoder frame budgets for row #{i}"
        }
      end

    all_sessions = %Item{
      id: "action-agent_session_history",
      kind: :action,
      label: "All sessions",
      chord: "SPC '",
      icon_kind: :sessions
    }

    max_snapshot = %{
      model()
      | composer_text: String.duplicate("a", EmptyStateEncoder.max_composer_bytes()),
        sections: [
          %Section{id: :next, title: "Next", items: next_items},
          %Section{id: :recent, title: "Recent files", items: recent_items},
          %Section{
            id: :recent_chats,
            title: "Recent chats",
            active_count: 1,
            items: chat_items ++ [all_sessions]
          }
        ]
    }

    {cmd, _caches} = EmptyStateEncoder.encode(max_snapshot, Caches.new())
    assert <<@op_gui_empty_state, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyStateEncoder.max_payload_bytes()
    assert EmptyStateEncoder.payload_bytes(max_snapshot) == len
  end

  test "EmptyStateEncoder omits zero reconciliation fields and appends non-zero u32 pair" do
    base = %{model() | composer_generation: 0, composer_acknowledged_edit_seq: 0}
    {base_cmd, _} = EmptyStateEncoder.encode(base, Caches.new())
    <<@op_gui_empty_state, base_len::16, base_payload::binary-size(base_len)>> = base_cmd

    tagged = %{model() | composer_generation: 4, composer_acknowledged_edit_seq: 9}
    {tagged_cmd, _} = EmptyStateEncoder.encode(tagged, Caches.new())
    <<@op_gui_empty_state, tagged_len::16, tagged_payload::binary-size(tagged_len)>> = tagged_cmd

    assert tagged_len == base_len + 8
    assert tagged_payload == <<base_payload::binary, 4::32, 9::32>>
  end

  test "Home image metadata follows reconciliation and contains only the attachment ID and name" do
    {without, _} = EmptyStateEncoder.encode(model(), Caches.new())
    <<@op_gui_empty_state, len::16, base::binary-size(len)>> = without
    attached = %{model() | composer_image_offer: 29, composer_images: [{42, "Screenshot.png"}]}
    {wire, _} = EmptyStateEncoder.encode(attached, Caches.new())

    assert <<@op_gui_empty_state, _::16, ^base::binary-size(^len), 0::32, 0::32, 29::64, 1,
             42::64, 14, "Screenshot.png">> = wire
  end

  test "NewProjectModalEncoder appends generation and acknowledged_edit_seq u32 fields" do
    modal = %NewProjectModal{
      visible?: true,
      title: "New project",
      steps: ["1. mkdir -p"],
      generation: 7,
      acknowledged_edit_seq: 12
    }

    {cmd, _} = NewProjectModalEncoder.encode(modal, Caches.new())
    assert <<@op_gui_new_project_modal, len::32, payload::binary-size(len)>> = cmd
    assert binary_part(payload, len - 8, 8) == <<7::32, 12::32>>
  end
end
