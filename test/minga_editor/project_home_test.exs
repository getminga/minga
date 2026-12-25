defmodule MingaEditor.ProjectHomeTest do
  @moduledoc """
  The project home, `*home*`, in the running editor: a resting view where `q` does nothing, number keys open recent files, `SPC p h` brings it back over open buffers without letting keys reach a hidden buffer, and `SPC q n` starts fresh into it.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.EmptyStateEncoder
  alias Minga.RenderModel.UI.EmptyState
  alias Minga.Test.Call
  alias MingaEditor.Input.EmptyState, as: HomeInput
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Launchpad

  setup do
    root = Path.join(Minga.Test.TempDir.create!(), "project")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/a.ex"), "alpha\nbeta\n")
    File.write!(Path.join(root, "lib/b.ex"), "bravo\n")
    %{root: root}
  end

  defp open_home(ctx, opts \\ []) do
    start_editor(
      "",
      Keyword.merge(
        [
          empty: true,
          project_root: ctx.root,
          home: [place: :project, recents: ["lib/a.ex"], git: nil],
          agent_provider_module: Minga.Test.ScriptedProvider,
          rendering: :disabled
        ],
        opts
      )
    )
  end

  defp showing_home?(editor), do: editor |> editor_state() |> HomeInput.showing_home?()

  defp send_ex_command(editor, command) do
    send_keys_async(editor, ":#{command}<CR>")
    editor_state(editor)
  end

  for {keys, direction} <- [{"<Space>ws", :horizontal}, {"<Space>wv", :vertical}] do
    test "#{keys} from Home splits into visible buffer panes without an opaque Home overlay",
         ctx do
      editor = open_home(ctx)
      assert showing_home?(editor)

      before_model =
        editor
        |> editor_state()
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      assert before_model.visible?

      send_keys_sync(editor, unquote(keys))

      state = editor_state(editor)
      refute showing_home?(editor)
      assert state.workspace.launchpad == nil
      assert MingaEditor.State.Windows.split?(state.workspace.windows)

      assert {:split, unquote(direction), {:leaf, first}, {:leaf, second}, _ratio} =
               state.workspace.windows.tree

      assert %{content: {:buffer, buf}} = state.workspace.windows.map[first]
      assert %{content: {:buffer, ^buf}} = state.workspace.windows.map[second]
      assert state.workspace.buffers.active == buf
      assert Minga.Buffer.buffer_name(buf) == "Untitled-1"

      after_model =
        state
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      refute after_model.visible?
    end
  end

  test "a project opens on its home, and q does nothing there", ctx do
    editor = open_home(ctx)
    assert showing_home?(editor)

    send_keys_sync(editor, "q")

    assert showing_home?(editor)
    assert editor_state(editor).workspace.buffers.list == []
  end

  test "Vim i focuses the Home composer instead of creating an Untitled buffer, and CUA launches focused",
       ctx do
    editor = open_home(ctx)
    refute editor_state(editor).workspace.launchpad.composer_focused?

    send_keys_sync(editor, "i")
    assert showing_home?(editor)
    assert editor_state(editor).workspace.buffers.list == []
    assert editor_state(editor).workspace.launchpad.composer_focused?

    send_keys_sync(editor, "Hello 123 jk")
    assert editor_state(editor).workspace.launchpad.composer_text == "Hello 123 jk"

    send_keys_sync(editor, "<Esc>")
    refute editor_state(editor).workspace.launchpad.composer_focused?

    cua_editor = open_home(ctx, editing_model: :cua)
    assert editor_state(cua_editor).workspace.launchpad.composer_focused?
  end

  test "composer submit ignores empty text, preserves draft on :none provider, and starts chat when connected",
       ctx do
    no_prov =
      open_home(ctx, agent_provider_module: nil, home: [place: :outside, provider_status: :none])

    send_keys_sync(no_prov, "i   <CR>")
    assert showing_home?(no_prov)

    send(
      no_prov.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep me"}}}
    )

    send(
      no_prov.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    assert editor_state(no_prov).workspace.launchpad.composer_text == "Keep me"
    assert showing_home?(no_prov)

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
             editor_state(no_prov).shell_runtime.state.modal

    send_keys_sync(no_prov, "<Esc>")
    assert editor_state(no_prov).shell_runtime.state.modal == :none

    send(
      no_prov.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
    )

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
             editor_state(no_prov).shell_runtime.state.modal

    assert editor_state(no_prov).workspace.launchpad.composer_text == "Keep me"

    connected =
      open_home(ctx,
        agent_provider_opts:
          Minga.Test.ScriptedProvider.script([
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ])
      )

    send(
      connected.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Draft prompt"}}}
    )

    send(
      connected.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_insert_newline", 0}}}
    )

    assert editor_state(connected).workspace.launchpad.composer_text == "Draft prompt\n"

    send(
      connected.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
    )

    refute showing_home?(connected)
    state = editor_state(connected)
    id = Conversations.focused_id(state)
    assert is_binary(id)
    assert map_size(state.conversations) == 1
    assert editor_state(connected).workspace.launchpad.composer_text == ""
    assert_receive {:scripted_provider_prompt, _provider, "Draft prompt\n"}
    refute_receive {:scripted_provider_prompt, _provider, _duplicate}
  end

  test "a supported long paste remains visible, encodes in v3, and can be sent", ctx do
    editor =
      open_home(ctx,
        editing_model: :cua,
        agent_provider_opts:
          Minga.Test.ScriptedProvider.script([
            {:event, %MingaAgent.Event.AgentStart{}},
            {:event, %MingaAgent.Event.TextDelta{delta: "Reply"}},
            {:event, %MingaAgent.Event.AgentEnd{}}
          ])
      )

    max_draft = String.duplicate("λ", div(Launchpad.max_composer_bytes(), 2))
    assert byte_size(max_draft) == Launchpad.max_composer_bytes()

    send(editor.editor, {:minga_input, {:paste_event, max_draft}})
    state = editor_state(editor)

    assert showing_home?(editor)
    assert state.workspace.launchpad.composer_text == max_draft

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    assert model.composer_text == max_draft
    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    assert <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()

    send_keys_sync(editor, "<CR>")
    refute showing_home?(editor)

    assert_receive {:scripted_provider_prompt, _provider, ^max_draft}
    refute_receive {:scripted_provider_prompt, _provider, _duplicate}
  end

  test "input beyond the composer draft limit is handled visibly without losing the existing draft",
       ctx do
    editor = open_home(ctx, editing_model: :cua)
    existing = "Keep this existing draft"
    send(editor.editor, {:minga_input, {:paste_event, existing}})
    assert editor_state(editor).workspace.launchpad.composer_text == existing

    too_big = String.duplicate("x", Launchpad.max_composer_bytes())
    send(editor.editor, {:minga_input, {:paste_event, too_big}})

    assert editor_state(editor).workspace.launchpad.composer_text == existing
    assert notice_message(editor) == Launchpad.composer_limit_notice()

    # Over-limit GUI composer change also preserves existing draft and notifies visibly.
    send(
      editor.editor,
      {:minga_input,
       {:gui_action,
        {:surface_action_payload, 192, 1, "composer_change", 0, 0, existing <> too_big}}}
    )

    assert editor_state(editor).workspace.launchpad.composer_text == existing
    assert notice_message(editor) == Launchpad.composer_limit_notice()

    # Typing or inserting a newline when already at the exact limit preserves the draft and notifies visibly.
    at_limit_editor = open_home(ctx, editing_model: :cua)
    full_draft = String.duplicate("a", Launchpad.max_composer_bytes())
    send(at_limit_editor.editor, {:minga_input, {:paste_event, full_draft}})
    assert editor_state(at_limit_editor).workspace.launchpad.composer_text == full_draft

    send_keys_sync(at_limit_editor, "z")
    assert editor_state(at_limit_editor).workspace.launchpad.composer_text == full_draft
    assert notice_message(at_limit_editor) == Launchpad.composer_limit_notice()

    send(
      at_limit_editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_insert_newline", 0}}}
    )

    assert editor_state(at_limit_editor).workspace.launchpad.composer_text == full_draft
    assert notice_message(at_limit_editor) == Launchpad.composer_limit_notice()
  end

  test "workspace with a long list of recent chats renders a bounded view and keeps All sessions clickable",
       ctx do
    many_chats =
      for i <- 1..300 do
        %{id: "c-#{i}", label: "Chat #{i}", live_state: :done, group: :earlier}
      end

    editor =
      open_home(ctx, home: [place: :project, recents: ["lib/a.ex"], recent_chats: many_chats])

    state = editor_state(editor)

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    chats = Enum.find(model.sections, &(&1.id == :recent_chats))
    assert length(chats.items) == EmptyState.max_recent_chats() + 1
    assert List.last(chats.items).id == "action-agent_session_history"
    assert List.last(chats.items).label == "All sessions"

    {cmd, _caches} = EmptyStateEncoder.encode(model, Caches.new())
    assert <<_op::8, len::16, _payload::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:empty_state_activate, "action-agent_session_history"}}}
    )

    assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentSessionSource}}} =
             editor_state(editor).shell_runtime.state.modal
  end

  test "keyboard navigation and Return stay within the byte-budgeted recent chat rows", ctx do
    long_recents =
      for i <- 1..EmptyState.max_primary_rows() do
        "lib/#{String.duplicate("dir_", 30)}file_#{i}.ex"
      end

    # Use long ids, labels, snippets, and tags so the 32,767-byte non-composer budget trims below max_recent_chats (50).
    long_chats =
      for i <- 1..EmptyState.max_recent_chats() do
        %{
          id: "#{String.duplicate("c", 180)}-#{i}",
          label: "Chat #{i} #{String.duplicate("l", 120)}",
          live_state: :done,
          group: :earlier,
          target_label: String.duplicate("p", 64),
          recency_label: String.duplicate("r", 32),
          snippet: String.duplicate("s", 160)
        }
      end

    editor =
      open_home(ctx,
        home: [place: :project, recents: long_recents, recent_chats: long_chats]
      )

    state = editor_state(editor)

    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    retained_chats =
      model.sections
      |> Enum.find(&(&1.id == :recent_chats))
      |> Map.fetch!(:items)
      |> Enum.filter(&(&1.kind == :recent_chat))

    assert retained_chats != []
    assert length(retained_chats) < EmptyState.max_recent_chats()

    retained_chat_ids = Enum.map(retained_chats, & &1.id)
    trimmed_chat_id = Launchpad.task_id(List.last(long_chats).id)
    refute trimmed_chat_id in retained_chat_ids

    visible_item_ids = Launchpad.item_ids(state.workspace.launchpad, retained_chat_ids)
    expected_last_chat_id = List.last(retained_chat_ids)
    first_action_id = Launchpad.action_id(:project_find_file)

    # Walk Down through every row on Home and verify focus never lands on an omitted chat row.
    visited =
      Enum.reduce(1..(length(visible_item_ids) + 3), [state.workspace.launchpad.focused_id], fn _,
                                                                                                acc ->
        send_key_sync(editor, 0xF701, 0)
        [editor_state(editor).workspace.launchpad.focused_id | acc]
      end)
      |> Enum.reverse()
      |> Enum.uniq()

    assert visited == visible_item_ids
    assert Enum.all?(visited, &(&1 in visible_item_ids))
    refute trimmed_chat_id in visited

    # Verify Down steps directly from the last retained chat to the first Next action.
    home = editor_state(editor).workspace.launchpad

    moved_from_last_chat =
      Launchpad.move_focus(%{home | focused_id: expected_last_chat_id}, :next, retained_chat_ids)

    assert moved_from_last_chat.focused_id == first_action_id

    # Return on a stale/omitted chat id does not activate or leave Home.
    stale_home = %{home | focused_id: trimmed_chat_id}

    :sys.replace_state(editor.editor, fn s ->
      %{s | workspace: MingaEditor.Session.State.set_launchpad(s.workspace, stale_home)}
    end)

    send_key_sync(editor, 13, 0)
    assert showing_home?(editor)
    assert editor_state(editor).workspace.launchpad.focused_id == trimmed_chat_id
  end

  test "moving Up from Find a file onto the last retained max-ID chat at the byte boundary keeps it visible and Return opens it",
       ctx do
    long_recents =
      for i <- 1..EmptyState.max_primary_rows(),
          do: "lib/#{String.duplicate("dir_", 35)}file_#{i}.ex"

    editor =
      open_home(ctx,
        home: [
          place: :project,
          git: %{branch: String.duplicate("b", 120), changed: 12},
          recents: long_recents
        ]
      )

    state = editor_state(editor)
    canonical_root = state.workspace.launchpad.canonical_root
    now = System.os_time(:second)

    max_raw_id = fn i -> "#{String.duplicate("c", 247)}-#{String.pad_leading("#{i}", 2, "0")}" end

    task_specs =
      for i <- 1..EmptyState.max_recent_chats() do
        pid =
          start_supervised!({Task, fn -> receive do: (:stop -> :ok) end}, id: {:boundary_task, i})

        {i, max_raw_id.(i), pid}
      end

    # First register all 50 tasks with 128-byte titles and 255-byte wire IDs.
    populate_tasks = fn base_state, error_len_for ->
      {tasks, conversations} =
        Enum.reduce(task_specs, {MingaEditor.Agent.Tasks.new(), %{}}, fn {i, id, pid},
                                                                         {tasks_acc, convos_acc} ->
          title = "Chat #{String.pad_leading("#{i}", 2, "0")} " <> String.duplicate("t", 120)

          tasks_acc =
            MingaEditor.Agent.Tasks.follow(tasks_acc, pid, now, session_id: id, title: title)

          tasks_acc =
            case error_len_for.(i) do
              0 ->
                tasks_acc

              len ->
                MingaEditor.Agent.Tasks.observe(
                  tasks_acc,
                  pid,
                  {:error, String.duplicate("e", len)},
                  now
                )
            end

          convo =
            id
            |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new(), canonical_root)
            |> MingaEditor.State.Conversation.attach(pid)

          {tasks_acc, Map.put(convos_acc, id, convo)}
        end)

      %{
        base_state
        | agent_connection: %{base_state.agent_connection | tasks: tasks},
          conversations: conversations
      }
    end

    last_item_id = Launchpad.task_id(max_raw_id.(50))
    assert byte_size(last_item_id) == 255

    # Measure slack when all 50 `:failed` tasks fit with `focused_id` set to the 255-byte ID.
    probe_state =
      state
      |> populate_tasks.(fn _i -> 1 end)
      |> then(fn s ->
        lp = %{s.workspace.launchpad | focused_id: last_item_id}
        %{s | workspace: MingaEditor.Session.State.set_launchpad(s.workspace, lp)}
      end)

    probe_model =
      probe_state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    {probe_cmd, _} = EmptyStateEncoder.encode(probe_model, Caches.new())
    <<_op::8, probe_len::16, _::binary-size(probe_len)>> = probe_cmd
    probe_slack = EmptyState.max_non_composer_bytes() - probe_len
    assert probe_slack > 0

    # All 50 tasks already carry `"Failed · e"` (11 bytes each in detail + snippet).
    # Each extra byte in `failure` adds 2 bytes on the wire (detail + snippet), up to 150 bytes (`10 + 150 = 160`).
    # Place chat 50 ~100 bytes over the fixed 255-byte focus budget (well inside an unreserved 24-byte focus budget).
    {error_lens, remaining} =
      Enum.reduce(50..1//-1, {%{}, probe_slack + 100}, fn i, {acc, rem} ->
        add = min(max(div(rem + 1, 2), 0), 149)
        {Map.put(acc, i, 1 + add), rem - 2 * add}
      end)

    assert remaining <= 0

    :sys.replace_state(editor.editor, fn s ->
      s = populate_tasks.(s, &Map.get(error_lens, &1, 0))
      lp = %{s.workspace.launchpad | focused_id: Launchpad.action_id(:project_find_file)}
      %{s | workspace: MingaEditor.Session.State.set_launchpad(s.workspace, lp)}
    end)

    before_state = editor_state(editor)
    retained_before = MingaEditor.RenderModel.UI.EmptyStateBuilder.retained_chat_ids(before_state)
    assert length(retained_before) == 49
    expected_last_id = List.last(retained_before)
    assert byte_size(expected_last_id) == 255

    # Up from Find a file lands on the last retained max-ID chat without evicting it.
    send_key_sync(editor, 0xF700, 0)

    after_up = editor_state(editor)

    assert MingaEditor.RenderModel.UI.EmptyStateBuilder.retained_chat_ids(after_up) ==
             retained_before

    after_up_model =
      after_up
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    assert after_up_model.focused_id == expected_last_id
    assert {_, _} = EmptyStateEncoder.encode(after_up_model, Caches.new())

    # Return activates that very row and leaves Home.
    send_key_sync(editor, 13, 0)
    refute showing_home?(editor)

    assert Conversations.focused_id(editor_state(editor)) ==
             String.replace_prefix(expected_last_id, "task-", "")
  end

  test "a long Vim leader remap bounds the displayed chord, keeps Home navigation working, and still invokes the binding",
       ctx do
    keymap = start_supervised!({Minga.Keymap.Active, name: nil})
    :ok = Minga.Keymap.Active.unbind(keymap, :normal, "SPC p n")
    long_keys = List.duplicate("z", 145)
    long_binding = "SPC " <> Enum.join(long_keys, " ")
    assert byte_size(long_binding) > 255

    :ok =
      Minga.Keymap.Active.bind(keymap, :normal, long_binding, :project_new, "Long new project")

    editor =
      open_home(ctx,
        keymap_server: keymap,
        home: [place: :outside, projects: [], recents: [], git: nil]
      )

    model =
      editor
      |> editor_state()
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    new_project_item =
      model.sections
      |> Enum.find(&(&1.id == :next))
      |> Map.fetch!(:items)
      |> Enum.find(&(&1.id == "action-project_new"))

    assert String.valid?(new_project_item.chord)
    assert byte_size(new_project_item.chord) <= 64
    assert String.ends_with?(new_project_item.chord, "…")

    {cmd, _} = EmptyStateEncoder.encode(model, Caches.new())
    assert <<_op::8, len::16, _::binary-size(len)>> = cmd
    assert len <= EmptyState.max_payload_bytes()

    # Home keyboard navigation computes retained chat rows through the builder without raising EncodingError.
    send_key_sync(editor, 0xF701, 0)
    send_key_sync(editor, 0xF700, 0)
    assert showing_home?(editor)

    # The underlying long leader binding remains active on Home.
    send_keys_sync(editor, "<Space>" <> Enum.join(long_keys))
    assert {:new_project, _payload} = editor_state(editor).shell_runtime.state.modal
  end

  test "SPC p n opens the window-level New project modal and Esc cancels it", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "<Space>pn")

    assert {:new_project, payload} = editor_state(editor).shell_runtime.state.modal
    assert payload.path_text == ""

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 0, "~"}}}
    )

    assert {:new_project, broad} = editor_state(editor).shell_runtime.state.modal
    assert broad.error != ""
    refute broad.can_submit?

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 1, "cancel", 0}}})
    assert editor_state(editor).shell_runtime.state.modal == :none
  end

  test "new_project_modal_submit validates empty, invalid, unchanged, and stale payloads safely",
       ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "<Space>pn")

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 1, "submit", 0}}})
    assert {:new_project, empty} = editor_state(editor).shell_runtime.state.modal
    assert empty.path_text == ""
    assert empty.error == ""
    refute empty.submitting?
    refute empty.can_submit?

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 0, "~"}}}
    )

    assert {:new_project, broad} = editor_state(editor).shell_runtime.state.modal
    assert broad.error != ""
    refute broad.can_submit?

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 1, "submit", 0}}})
    assert {:new_project, unchanged} = editor_state(editor).shell_runtime.state.modal
    assert unchanged.path_text == "~"
    assert unchanged.error == broad.error
    refute unchanged.submitting?
    refute unchanged.can_submit?

    # Even if cached error/can_submit? fields are stale, submit re-validates payload.path_text.
    stale_payload = %MingaEditor.State.ModalOverlay.NewProject{
      path_text: "relative/app",
      error: "",
      can_submit?: false,
      submitting?: false
    }

    Call.replace_state(editor.editor, fn state ->
      MingaEditor.Shell.Traditional.ModalWorkflow.transition(
        state,
        {:new_project, stale_payload}
      )
    end)

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 1, "submit", 0}}})
    assert {:new_project, revalidated} = editor_state(editor).shell_runtime.state.modal
    assert revalidated.path_text == "relative/app"
    assert revalidated.error != ""
    refute revalidated.submitting?
    refute revalidated.can_submit?
  end

  test "surface_action_payload aux_id echoes edit_seq for Home and New project modal and bumps generation on resets",
       ctx do
    editor = open_home(ctx)
    lp0 = editor_state(editor).workspace.launchpad
    assert lp0.composer_generation == 0
    assert lp0.composer_acknowledged_edit_seq == 0

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 5, "hello"}}}
    )

    lp1 = editor_state(editor).workspace.launchpad
    assert lp1.composer_text == "hello"
    assert lp1.composer_generation == 0
    assert lp1.composer_acknowledged_edit_seq == 5

    oversized = String.duplicate("a", Minga.RenderModel.UI.EmptyState.max_composer_bytes() + 1)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 6, oversized}}}
    )

    lp2 = editor_state(editor).workspace.launchpad
    assert lp2.composer_text == "hello"
    assert lp2.composer_generation == 1
    assert lp2.composer_acknowledged_edit_seq == 0

    # Clearing the composer bumps generation and resets acknowledged_edit_seq.
    cleared = MingaEditor.State.Launchpad.clear_composer(lp2)
    assert cleared.composer_generation == 2
    assert cleared.composer_acknowledged_edit_seq == 0

    send_keys_sync(editor, "<Space>pn")
    assert {:new_project, modal0} = editor_state(editor).shell_runtime.state.modal
    assert modal0.generation > 0
    assert modal0.acknowledged_edit_seq == 0

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action_payload, 193, 1, "change", 0, 3, "/"}}}
    )

    assert {:new_project, modal1} = editor_state(editor).shell_runtime.state.modal
    assert modal1.path_text == "/"
    assert modal1.error != ""
    assert modal1.generation == modal0.generation
    assert modal1.acknowledged_edit_seq == 3

    # Validation failure on submit keeps generation and acknowledged_edit_seq unchanged.
    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 193, 1, "submit", 0}}}
    )

    assert {:new_project, modal2} = editor_state(editor).shell_runtime.state.modal
    assert modal2.generation == modal0.generation
    assert modal2.acknowledged_edit_seq == 3

    # Async submit failure bumps generation and resets acknowledged_edit_seq.
    failed = MingaEditor.State.ModalOverlay.NewProject.fail(modal2, "Could not create /.")
    assert failed.generation == modal0.generation + 1
    assert failed.acknowledged_edit_seq == 0
  end

  test "show_home/1, enter_home/2, and enter_empty_state/2 bump composer_generation when replacing an active Home",
       ctx do
    editor = open_home(ctx)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 5, "hello"}}}
    )

    state = editor_state(editor)
    assert state.workspace.launchpad.composer_generation == 0
    assert state.workspace.launchpad.composer_acknowledged_edit_seq == 5

    # show_home/1 replacing an active Home bumps composer_generation so visible frontends adopt "".
    replaced = MingaEditor.State.show_home(state)
    assert replaced.workspace.launchpad.composer_text == ""
    assert replaced.workspace.launchpad.composer_generation == 1
    assert replaced.workspace.launchpad.composer_acknowledged_edit_seq == 0

    # enter_home/2 and enter_empty_state/2 bump further when replacing again, and wrap u32 max to 1.
    wrapped_ws =
      MingaEditor.Session.State.set_launchpad(replaced.workspace, %{
        replaced.workspace.launchpad
        | composer_generation: 0xFFFF_FFFF,
          composer_acknowledged_edit_seq: 9
      })

    wrapped_home = MingaEditor.Session.State.enter_home(wrapped_ws, project_root: ctx.root)
    assert wrapped_home.launchpad.composer_generation == 1
    assert wrapped_home.launchpad.composer_acknowledged_edit_seq == 0

    wrapped_empty =
      MingaEditor.Session.State.enter_empty_state(wrapped_ws, project_root: ctx.root)

    assert wrapped_empty.launchpad.composer_generation == 1
    assert wrapped_empty.launchpad.composer_acknowledged_edit_seq == 0

    # Cold start (nil launchpad) stays at generation 0 so initial frames omit trailing bytes.
    cold_ws = MingaEditor.Session.State.set_launchpad(state.workspace, nil)
    cold_home = MingaEditor.Session.State.enter_home(cold_ws, project_root: ctx.root)
    assert cold_home.launchpad.composer_generation == 0
    assert cold_home.launchpad.composer_acknowledged_edit_seq == 0
  end

  test "mismatched offer on singleton surfaces 192 and 193 leaves Home and New project modal unchanged",
       ctx do
    editor = open_home(ctx)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep"}}}
    )

    assert editor_state(editor).workspace.launchpad.composer_text == "Keep"

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 2, "composer_change", 0, 0, "Ignored"}}}
    )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action, 192, 2, "composer_submit", 0}}}
    )

    assert showing_home?(editor)
    assert editor_state(editor).workspace.launchpad.composer_text == "Keep"

    send_keys_sync(editor, "<Space>pn")
    assert {:new_project, initial_modal} = editor_state(editor).shell_runtime.state.modal

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:surface_action_payload, 193, 2, "change", 0, 0, "~"}}}
    )

    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 2, "submit", 0}}})
    send(editor.editor, {:minga_input, {:gui_action, {:surface_action, 193, 2, "cancel", 0}}})

    assert editor_state(editor).shell_runtime.state.modal == {:new_project, initial_modal}
  end

  test "delayed surface 192 actions are ignored once Home is no longer displayed", ctx do
    editor = open_home(ctx)
    assert MingaEditor.RenderModel.UI.EmptyStateBuilder.home_displayed?(editor_state(editor))

    # Open the first recent file so the active window switches away from {:empty, :semantic}.
    send_keys_sync(editor, "1")
    refute showing_home?(editor)

    # Keep a %Launchpad{} struct on state (as happens when a delayed Home event arrives after leaving Home).
    before =
      case editor_state(editor) do
        %{workspace: %{launchpad: %MingaEditor.State.Launchpad{}}} = st ->
          st

        st ->
          %{st | workspace: %{st.workspace | launchpad: MingaEditor.State.Launchpad.new()}}
      end

    refute MingaEditor.RenderModel.UI.EmptyStateBuilder.home_displayed?(before)

    for action <- [
          {:surface_action, 192, 1, "pick_model", 0},
          {:surface_action, 192, 1, "review", 0},
          {:surface_action, 192, 1, "composer_submit", 0},
          {:surface_action, 192, 1, "composer_focus", 1},
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Stale draft"}
        ] do
      assert MingaEditor.Handlers.GuiActionHandler.dispatch(before, action) == before
    end
  end

  test "delayed surface 192 actions are ignored while a covering modal is open over Home", ctx do
    editor = open_home(ctx)

    send(
      editor.editor,
      {:minga_input,
       {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft"}}}
    )

    assert editor_state(editor).workspace.launchpad.composer_text == "Keep draft"

    covered = MingaEditor.Commands.Onboarding.open(editor_state(editor), origin: :setup)
    assert {:onboarding, _onboarding} = covered.shell_runtime.state.modal
    assert MingaEditor.RenderModel.UI.EmptyStateBuilder.home_displayed?(covered)
    refute MingaEditor.RenderModel.UI.EmptyStateBuilder.home_actionable?(covered)

    for action <- [
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Overwritten"},
          {:surface_action, 192, 1, "composer_submit", 0},
          {:surface_action, 192, 1, "pick_model", 0},
          {:surface_action, 192, 1, "review", 0}
        ] do
      assert MingaEditor.Handlers.GuiActionHandler.dispatch(covered, action) == covered
    end
  end

  test "1 opens the first recent file in place of the home", ctx do
    editor = open_home(ctx)

    send_keys_sync(editor, "1")

    refute showing_home?(editor)
    state = editor_state(editor)

    assert Minga.Buffer.file_path(state.workspace.buffers.active) ==
             Path.join(ctx.root, "lib/a.ex")
  end

  test "an absent number is a no-op that disarms the pending home chord", ctx do
    editor = open_home(ctx)

    send_keys_sync(editor, "g")
    assert editor_state(editor).workspace.launchpad.pending_g?

    send_keys_sync(editor, "9")
    assert showing_home?(editor)
    refute editor_state(editor).workspace.launchpad.pending_g?
  end

  test "SPC p h shows the home over open buffers, and editing keys never reach them", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    buffer = editor_state(editor).workspace.buffers.active

    send_keys_sync(editor, "<Space>ph")
    assert showing_home?(editor)

    send_keys_sync(editor, "ddx")
    send_keys_sync(editor, "<Space>fs")

    assert Minga.Buffer.content(buffer) == "alpha\nbeta\n"
    refute Minga.Buffer.dirty?(buffer)
    assert showing_home?(editor)

    # Opening the file again replaces the home with the same buffer.
    send_ex_command(editor, "e #{Path.join(ctx.root, "lib/a.ex")}")
    refute showing_home?(editor)
    assert editor_state(editor).workspace.buffers.active == buffer
  end

  test "j moves the focus and Enter opens the focused row", ctx do
    editor = open_home(ctx)
    assert editor_state(editor).workspace.launchpad.focused_id == "recent-1"

    send_keys_sync(editor, "jk")
    assert editor_state(editor).workspace.launchpad.focused_id == "recent-1"

    send_keys_sync(editor, "<CR>")
    refute showing_home?(editor)
  end

  test "a click on a row opens it, as its key does", ctx do
    editor = open_home(ctx)

    send(editor.editor, {:minga_input, {:gui_action, {:empty_state_activate, "recent-1"}}})

    refute showing_home?(editor)
  end

  test "SPC q n starts fresh into the home", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")

    send_keys_sync(editor, "<Space>qn")

    assert showing_home?(editor)
    assert editor_state(editor).workspace.buffers.list == []
  end

  test "a file argument that cannot be opened says why instead of showing the home in silence",
       ctx do
    editor =
      start_editor("",
        empty: true,
        startup_file: Path.join(ctx.root, "lib"),
        project_root: ctx.root,
        rendering: :disabled
      )

    assert notice_message(editor) =~ ~r/^Could not open .*lib: /
  end

  test "a missing file argument opens an empty buffer and :w creates the file", ctx do
    path = Path.join(ctx.root, "new.txt")

    editor =
      start_editor("",
        empty: true,
        startup_file: path,
        project_root: ctx.root,
        rendering: :disabled
      )

    buffer = active_window_buffer(editor)
    assert Minga.Buffer.file_path(buffer) == path
    assert Minga.Buffer.content(buffer) == ""
    refute File.exists?(path)

    send_keys_sync(editor, ":w<CR>")
    assert File.read!(path) == ""
  end

  test ":e opens a missing path without creating it, then :w writes the edits", ctx do
    path = Path.join(ctx.root, "new.txt")
    editor = open_home(ctx)
    send_keys_sync(editor, "1")

    send_ex_command(editor, "e #{path}")
    buffer = active_window_buffer(editor)
    assert Minga.Buffer.file_path(buffer) == path
    assert Minga.Buffer.content(buffer) == ""
    refute File.exists?(path)

    send_keys_sync(editor, "inew content<Esc>:w<CR>")
    assert File.read!(path) == "new content"
  end

  test ":e reports a real open error without replacing the active buffer", ctx do
    path = Path.join(ctx.root, "lib/a.ex/new.txt")
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    buffer = active_window_buffer(editor)

    send_ex_command(editor, "e #{path}")
    assert active_window_buffer(editor) == buffer
    assert error_card(editor) =~ "Could not open #{path}"
  end

  test "buffer-mutating and navigation Ex commands on the home leave the files behind it alone",
       ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    buffer = editor_state(editor).workspace.buffers.active
    Minga.Buffer.insert_text(buffer, "edited ")
    send_keys_sync(editor, "<Space>ph")

    for command <- [
          "%s/alpha/X/",
          "w",
          "x",
          "wq",
          "sort",
          "g/alpha/d",
          "normal dd",
          "1",
          "e!",
          "set ft=ruby",
          "bn",
          "bp",
          "close"
        ] do
      send_ex_command(editor, command)

      assert Minga.Buffer.content(buffer) == "edited alpha\nbeta\n",
             ":#{command} modified the hidden buffer"

      assert Minga.Buffer.dirty?(buffer), ":#{command} cleared dirty on the hidden buffer"
      assert showing_home?(editor), ":#{command} dismissed the home"
    end
  end

  test "quitting from the home asks about a modified file behind it", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    buffer = editor_state(editor).workspace.buffers.active
    Minga.Buffer.insert_text(buffer, "edited ")
    send_keys_sync(editor, "<Space>ph")

    send_keys_sync(editor, ":q<CR>")

    assert %MingaEditor.State.QuitPrompt{origin: :editor, unsaved: 1} =
             editor_state(editor).session.pending_quit

    assert Minga.Buffer.dirty?(buffer)
  end

  test "the session saved from the home keeps the splits of the tab behind it", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, ":vsplit<CR>")
    send_keys_sync(editor, "<Space>ph")

    snapshot = editor |> editor_state() |> MingaEditor.Session.Capture.snapshot()

    assert [_, _] = Minga.Session.Layout.panes(snapshot.layout)
    assert snapshot.active_file == Path.join(ctx.root, "lib/a.ex")
  end

  test "SPC , on the home lists the files behind it and opens their tab", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, "<Space>ph")

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "<CR>")

    refute showing_home?(editor)

    assert Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active) ==
             Path.join(ctx.root, "lib/a.ex")
  end

  test "SPC p h from a split shows the home, and opening the file brings the split back", ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, ":vsplit<CR>")
    assert has_split?(editor)

    send_keys_sync(editor, "<Space>ph")
    refute has_split?(editor)
    assert showing_home?(editor)

    send_ex_command(editor, "e #{Path.join(ctx.root, "lib/a.ex")}")
    assert has_split?(editor)
    refute showing_home?(editor)
  end

  test "SPC , on the home over a split opens the file in the focused window and brings the split back",
       ctx do
    editor = open_home(ctx)
    send_keys_sync(editor, "1")
    send_keys_sync(editor, ":vsplit<CR>")
    send_ex_command(editor, "e #{Path.join(ctx.root, "lib/b.ex")}")

    send_keys_sync(editor, "<Space>ph")
    assert showing_home?(editor)

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "a.ex")
    send_keys_sync(editor, "<CR>")

    refute showing_home?(editor)
    assert has_split?(editor)

    assert Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active) ==
             Path.join(ctx.root, "lib/a.ex")

    assert [_editor] = file_tab_ids(editor)
  end

  test "standalone AgentConnectionSource omits sign_out and forwards the chosen connect method",
       ctx do
    editor =
      open_home(ctx,
        agent_provider_module: nil,
        agent_session_manager: self(),
        home: [place: :outside, provider_status: :none]
      )

    picker_ctx = MingaEditor.UI.Picker.Context.from_editor_state(editor_state(editor))

    {:ok, items, _meta} =
      MingaEditor.UI.Picker.AgentConnectionSource.async_fetch(%{
        picker_ctx
        | picker_ui: %{picker_ctx.picker_ui | context: %{mode: :standalone, draft: "Keep me"}}
      })

    refute Enum.any?(items, &match?(%{meta: %{intent: {:sign_out, _}}}, &1))

    item = Enum.find(items, &match?(%{meta: %{intent: {:connect, :oauth_browser}}}, &1))
    assert item != nil

    Call.replace_state(
      editor.editor,
      &MingaEditor.UI.Picker.AgentConnectionSource.on_select(item, &1)
    )

    assert_receive {:"$gen_call", from, {:start_session, opts}}
    id = Keyword.fetch!(opts, :session_id)

    test_pid = self()

    session =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", from, msg} ->
               send(test_pid, {:session_call, msg})
               GenServer.reply(from, {:error, :cancelled})
           end
         end},
        id: :standalone_connect_test
      )

    GenServer.reply(from, {:ok, id, session})

    wait_until(editor, fn st ->
      MingaEditor.Agent.SessionFollowUp.pending_connect(st, id) == {session, :oauth_browser}
    end)

    snapshot = %MingaAgent.Session.ConnectionSnapshot{
      target: MingaAgent.Session.ConnectionTarget.new(session, id, nil, make_ref()),
      credential_readiness: :unconfigured,
      model_selection: nil,
      provider_phase: :idle,
      operation: :idle,
      problem: nil
    }

    send(editor.editor, {:agent_event, session, {:connection_changed, snapshot}})

    assert_receive {:session_call, {:begin_connection, _target, :oauth_browser, _owner, _sub}}
    assert MingaEditor.State.Conversations.focused_id(editor_state(editor)) == id
  end

  test "number jump opens a live task chat row on Home", ctx do
    {editor, session} = start_task_and_return_home(ctx)
    send(editor.editor, {:agent_event, session, {:title_changed, "Live task"}})
    assert [%{jump_key: "2", label: "Live task"}] = home_task_rows(editor_state(editor))

    send_keys_sync(editor, "2")

    refute showing_home?(editor)
    state = editor_state(editor)
    assert Conversations.focused_id(state) == state.last_conversation
    assert {:ok, %{session: ^session}} = Conversations.fetch(state, state.last_conversation)
  end

  test "Project Home omits action-git_status_toggle until :git_status_toggle is registered",
       ctx do
    editor = open_home(ctx)
    state = editor_state(editor)

    refute "action-git_status_toggle" in Launchpad.item_ids(
             Launchpad.put_git_status_available(
               state.workspace.launchpad,
               Launchpad.git_status_available?(state)
             ),
             []
           )

    test_pid = self()
    registry = state.interaction.command_registry

    :ok =
      Minga.Command.Registry.register(
        registry,
        {:extension, :project_home_git_test},
        :git_status_toggle,
        "Toggle git status",
        fn current_state ->
          send(test_pid, :project_home_git_status_toggle_ran)
          current_state
        end
      )

    on_exit(fn ->
      if Process.whereis(registry) do
        Minga.Command.Registry.unregister_source(registry, {:extension, :project_home_git_test})
      end
    end)

    updated = editor_state(editor)

    assert "action-git_status_toggle" in Launchpad.item_ids(
             Launchpad.put_git_status_available(
               updated.workspace.launchpad,
               Launchpad.git_status_available?(updated)
             ),
             []
           )

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:empty_state_activate, "action-git_status_toggle"}}}
    )

    _ = editor_state(editor)
    assert_receive :project_home_git_status_toggle_ran
  end

  test "a task started from the home returns to the home and its row opens it again", ctx do
    {editor, session} = start_task_and_return_home(ctx)
    send(editor.editor, {:agent_event, session, {:title_changed, "Add tests"}})
    assert [%{id: task_id, label: "Add tests"}] = home_task_rows(editor_state(editor))

    send(editor.editor, {:minga_input, {:gui_action, {:empty_state_activate, task_id}}})

    refute showing_home?(editor)
    state = editor_state(editor)
    assert Conversations.focused_id(state) == state.last_conversation
    assert {:ok, %{session: ^session}} = Conversations.fetch(state, state.last_conversation)
  end

  test "opening a task from a symlinked project's home preserves its source project identity",
       ctx do
    alias_root = Path.join(Path.dirname(ctx.root), "alias")
    File.ln_s!(ctx.root, alias_root)
    {:ok, %{path: project_root}} = Minga.Project.Root.directory(alias_root)
    refute project_root == alias_root

    {editor, session} = start_task_and_return_home(%{ctx | root: alias_root})
    send(editor.editor, {:agent_event, session, {:title_changed, "Add tests"}})
    state = editor_state(editor)
    assert [%{id: task_id, label: "Add tests"}] = home_task_rows(state)

    assert {:ok, %{session: ^session, project_root: ^project_root}} =
             Conversations.fetch(state, state.last_conversation)

    send(editor.editor, {:minga_input, {:gui_action, {:empty_state_activate, task_id}}})

    state = editor_state(editor)
    refute showing_home?(editor)

    assert {:ok, %{session: ^session, project_root: ^project_root}} =
             Conversations.fetch(state, Conversations.focused_id(state))

    send_keys_sync(editor, "q")
    assert [%{id: ^task_id, label: "Add tests"}] = home_task_rows(editor_state(editor))
  end

  test "the home's New task opens the New task prompt, and a task started there keeps the home in front",
       ctx do
    editor = open_home(ctx)

    send(
      editor.editor,
      {:minga_input, {:gui_action, {:empty_state_activate, "action-agent_new_task"}}}
    )

    assert {:prompt, %{prompt_ui: %{handler: MingaEditor.UI.Prompt.NewTask}}} =
             editor_state(editor).shell_runtime.state.modal

    # Esc cancels the prompt and leaves the home where it was.
    send_keys_sync(editor, "<Esc>")
    assert showing_home?(editor)

    # A started task works in a background workspace, so the home stays in front.
    send(
      editor.editor,
      {:minga_input, {:gui_action, {:empty_state_activate, "action-agent_new_task"}}}
    )

    send_keys_sync(editor, "Add tests")
    submit_new_task(editor)

    assert showing_home?(editor)
    assert editor_state(editor).workspace.keymap_scope == :editor
  end

  test "a first message admitted while the model counts is named by its session, on the home and in the drawer",
       ctx do
    {editor, session} = start_task_and_return_home(ctx)

    # While the send is admitting, the session reports a working turn with the targets it will carry.
    send(editor.editor, {:agent_event, session, {:status_changed, :thinking}})
    send(editor.editor, {:agent_event, session, {:stop_target_changed, {"record", "request"}}})

    # The send's answer ({:sent, queue_target}) names nothing: the session's first-goal event does.
    send(editor.editor, {:agent_event, session, {:title_changed, "Add tests"}})
    state = editor_state(editor)

    assert [%{label: "Add tests"}] = home_task_rows(state)

    assert {:ok, %MingaEditor.Agent.Tasks.Entry{title: "Add tests"} = entry} =
             MingaEditor.Agent.Tasks.fetch(state.agent_connection.tasks, session)

    assert MingaEditor.Agent.Tasks.Entry.state(entry) == :working
  end

  defp home_with_two_files(ctx) do
    editor = open_home(ctx)
    assert :ok = MingaEditor.open_file(editor.editor, Path.join(ctx.root, "lib/a.ex"))
    assert :ok = MingaEditor.open_file(editor.editor, Path.join(ctx.root, "lib/b.ex"))
    send_keys_sync(editor, "<Space>ph")
    assert showing_home?(editor)
    editor
  end

  defp file_tab_ids(editor) do
    editor
    |> editor_state()
    |> then(& &1.shell_runtime.state.tab_bar.tabs)
    |> Enum.filter(&(&1.kind == :file))
    |> Enum.map(& &1.id)
  end

  test "moving through SPC , on the home and leaving with Esc keeps the home", ctx do
    editor = home_with_two_files(ctx)

    send_keys_sync(editor, "<Space>,")
    await_picker_fetch(editor)
    send_keys_sync(editor, "<C-j>")
    send_keys_sync(editor, "<C-k>")
    send_keys_sync(editor, "<Esc>")

    assert showing_home?(editor)
  end

  test "killing a file via the buffer picker keeps the home", ctx do
    editor = home_with_two_files(ctx)
    state = editor_state(editor)
    [buffer | _] = MingaEditor.Handlers.BufferRegistry.buffer_inventory(state)
    item = %MingaEditor.UI.Picker.Item{id: {:buffer, buffer}, label: "a"}

    # The action runs in the Editor process, as the picker runs it.
    Call.replace_state(
      editor.editor,
      &MingaEditor.UI.Picker.BufferSource.on_action(:kill, item, &1)
    )

    state = editor_state(editor)

    assert MingaEditor.Input.EmptyState.showing_home?(state)
    refute buffer in MingaEditor.Handlers.BufferRegistry.buffer_inventory(state)
    assert [_] = file_tab_ids(editor)
  end

  test "a task started from the home with files behind it returns to the home", ctx do
    editor = home_with_two_files(ctx)

    send_keys_sync(editor, "<Space>an")
    assert is_binary(Conversations.focused_id(editor_state(editor)))
    send_keys_sync(editor, "<Esc><Esc>q")

    assert showing_home?(editor)
    assert [_] = file_tab_ids(editor)
  end

  describe "a conversation opened from the home" do
    test "SPC a n fills the window with a new conversation and q returns to the home", ctx do
      editor = open_home(ctx)
      home = editor_state(editor).workspace.windows.active

      send_keys_sync(editor, "<Space>an")
      state = editor_state(editor)
      id = Conversations.focused_id(state)
      assert is_binary(id)
      assert [{^id, _window}] = panes(state)
      assert state.workspace.agent_ui.panel.input_focused
      assert editor_mode(editor) == :insert

      send_keys_sync(editor, "<Esc><Esc>q")

      # The home comes back in the window it was opened from, with focus in it.
      assert showing_home?(editor)
      assert [{:empty, %{id: ^home}}] = panes(editor_state(editor))
      assert editor_state(editor).workspace.windows.active == home
      assert editor_state(editor).workspace.keymap_scope == :editor
    end

    test "SPC a v fills the window, and SPC a v or the close button closes it to the home", ctx do
      editor = open_home(ctx, rendering: :enabled)

      send_keys_sync(editor, "<Space>av")
      id = Conversations.focused_id(editor_state(editor))
      assert [{^id, _window}] = panes(editor_state(editor))

      send_keys_sync(editor, "<Esc><Esc><Space>av")
      assert showing_home?(editor)
      assert [{:empty, _window}] = panes(editor_state(editor))

      # With no file in front SPC a v is SPC a n, so it starts another conversation.
      send_keys_sync(editor, "<Space>av")
      next = Conversations.focused_id(editor_state(editor))
      assert next != id
      assert [{^next, _window}] = panes(editor_state(editor))
      send_gui_action(editor, {:execute_command, "agent_close"})

      assert showing_home?(editor)
      assert [{:empty, _window}] = panes(editor_state(editor))
    end

    test "with a file in front, SPC a n hides the file's pane and q shows it again", ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      send_keys_sync(editor, "<Esc><Esc>q")
      path = Path.join(ctx.root, "front.ex")
      File.write!(path, "front\n")
      send_ex_command(editor, "e #{path}")
      file_window = editor_state(editor).workspace.windows.active

      send_keys_sync(editor, "<Space>an")
      state = editor_state(editor)
      conversation = state.workspace.windows.active
      assert Map.keys(MingaEditor.Layout.get(state).window_layouts) == [conversation]

      send_keys_sync(editor, "<Esc><Esc>q")
      state = editor_state(editor)
      assert state.workspace.windows.active == file_window
      assert Map.keys(MingaEditor.Layout.get(state).window_layouts) == [file_window]
      assert [{{:buffer, _pid}, _window}] = panes(state)
    end

    test "once focus returns to the file, SPC a v shows the conversation beside it", ctx do
      editor = open_home(ctx)
      path = Path.join(ctx.root, "beside.ex")
      File.write!(path, "beside\n")
      send_ex_command(editor, "e #{path}")
      send_keys_sync(editor, "<Space>an")
      send_keys_sync(editor, "<Esc><Esc><Space>wh")
      assert map_size(MingaEditor.Layout.get(editor_state(editor)).window_layouts) == 2

      send_keys_sync(editor, "<Space>av")
      state = editor_state(editor)
      assert is_binary(Conversations.focused_id(state))
      assert map_size(MingaEditor.Layout.get(state).window_layouts) == 2
    end

    test "SPC a [ and SPC a ] move between conversations", ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      first = Conversations.focused_id(editor_state(editor))
      send_keys_sync(editor, "<Esc><Esc><Space>an")
      second = Conversations.focused_id(editor_state(editor))

      send_keys_sync(editor, "<Esc><Esc><Space>a[")
      assert Conversations.focused_id(editor_state(editor)) == first

      send_keys_sync(editor, "<Esc><Esc><Space>a]")
      assert Conversations.focused_id(editor_state(editor)) == second
      assert [{^second, _window}] = panes(editor_state(editor))
    end

    test "with a popup focused, SPC a n replaces the whole-window conversation with a new one",
         ctx do
      editor = open_home(ctx)
      send_keys_sync(editor, "<Space>an")
      first = Conversations.focused_id(editor_state(editor))

      # A help-style popup opens beside the conversation and takes focus, so the conversation is the only
      # ordinary pane left when the next one starts.
      table = :"project_home_popup_#{:erlang.unique_integer([:positive])}"
      Minga.Popup.Registry.init(table)

      Minga.Popup.Registry.register(
        Minga.Popup.Rule.new("*Help*", side: :bottom, focus: true),
        table
      )

      help = start_supervised!({Minga.Buffer.Process, content: "help"})

      Call.replace_state(editor.editor, fn state ->
        {:ok, state} =
          MingaEditor.UI.Popup.Lifecycle.open_popup(state, "*Help*", help, registry: table)

        state
      end)

      assert %{popup_meta: %{}} =
               MingaEditor.State.Windows.active_struct(editor_state(editor).workspace.windows)

      send_keys_sync(editor, "<Space>an")

      state = editor_state(editor)
      second = Conversations.focused_id(state)
      assert is_binary(second) and second != first
      assert [{^second, _chat}, {{:buffer, ^help}, _popup}] = panes(state)
      assert state.workspace.agent_ui.panel.input_focused
    end

    test "a file opened from it shows beside the conversation, which stays open", ctx do
      editor = open_home(ctx)
      home = editor_state(editor).workspace.windows.active
      send_keys_sync(editor, "<Space>an")
      id = Conversations.focused_id(editor_state(editor))
      path = Path.join(ctx.root, "lib/a.ex")

      # The action runs in the Editor process, as the project file picker runs it.
      Call.replace_state(
        editor.editor,
        &MingaEditor.Handlers.BufferRegistry.open_file_by_path(&1, path)
      )

      state = editor_state(editor)
      assert [{{:buffer, buffer}, %{id: ^home}}, {^id, _chat}] = panes(state)
      assert Minga.Buffer.file_path(buffer) == path
      assert state.workspace.windows.active == home
      refute showing_home?(editor)

      # Back to the conversation, then closing it leaves the file in front.
      send_keys_sync(editor, "<Space>av")
      assert Conversations.focused_id(editor_state(editor)) == id
      send_keys_sync(editor, "<Esc><Esc>q")

      assert [{{:buffer, ^buffer}, _source}] = panes(editor_state(editor))
    end
  end

  # The panes in the window tree, left to right: a conversation by its id, any other window by its content.
  defp panes(state) do
    windows = state.workspace.windows

    for id <- MingaEditor.WindowTree.leaves(windows.tree) do
      window = Map.fetch!(windows.map, id)

      case window.content do
        {:agent_chat, conversation} -> {conversation, window}
        {:empty, :semantic} -> {:empty, window}
        content -> {content, window}
      end
    end
  end

  defp start_task_and_return_home(ctx) do
    editor = open_home(ctx, agent_session_manager: self())
    send_keys_sync(editor, "<Space>an")
    id = Conversations.focused_id(editor_state(editor))
    assert is_binary(id)
    assert_receive {:"$gen_call", from, {:start_session, opts}}
    assert Keyword.fetch!(opts, :session_id) == id

    send_keys_sync(editor, "<Esc><Esc>q")
    assert showing_home?(editor)
    assert editor_state(editor).workspace.keymap_scope == :editor

    # The delayed start can bind only the named conversation that requested it.
    session =
      start_supervised!({Task, fn -> receive do: (:stop -> :ok) end}, id: :home_task_session)

    GenServer.reply(from, {:ok, id, session})

    wait_until(editor, fn state ->
      match?({:ok, %{session: ^session}}, Conversations.fetch(state, id))
    end)

    {editor, session}
  end

  defp home_task_rows(state) do
    model =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

    Enum.flat_map(model.sections, fn
      %{id: :recent_chats, items: items} -> Enum.filter(items, &(&1.kind == :recent_chat))
      _other -> []
    end)
  end

  for which <- [:highlighted, :other] do
    test "a click on a #{which} row of SPC , on the home opens its file and closes the picker, as Return does",
         ctx do
      editor = home_with_two_files(ctx)
      send_keys_sync(editor, "<Space>,")
      await_picker_fetch(editor)

      state = editor_state(editor)
      {:picker, %{picker_ui: picker_ui}} = state.shell_runtime.state.modal
      offer = picker_ui.activation_offer
      selected = picker_ui.picker.selected

      {activation_id, _index, %{id: {:file, path}}} =
        Enum.find(offer.items, fn {_id, index, _item} ->
          if unquote(which) == :highlighted, do: index == selected, else: index != selected
        end)

      # Both frontends send one item activation for a click on a picker row.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:picker_item_activate, offer.generation, activation_id}}}
      )

      state = editor_state(editor)
      refute showing_home?(editor)

      assert {:ok, ^path} =
               state.workspace.buffers.active
               |> Minga.Buffer.file_path()
               |> Minga.Project.Root.canonical_path()

      refute match?({:picker, _}, state.shell_runtime.state.modal)
    end
  end

  test "mode pill reflects focused Home composer in Vim and CUA and the New project modal", ctx do
    vim = open_home(ctx)
    assert mode_pill_text(vim) == "NORMAL"
    send_keys_sync(vim, "i")
    assert mode_pill_text(vim) == "INSERT"
    send_keys_sync(vim, "<Esc>")
    assert mode_pill_text(vim) == "NORMAL"

    send_keys_sync(vim, "<Space>pn")
    assert {pill, file} = mode_and_file_text(vim)
    assert pill == "INSERT"
    assert file == "New project"

    cua = open_home(ctx, editing_model: :cua)
    assert mode_pill_text(cua) == "CUA"
  end

  describe "macOS named keys and modal command ownership (#6128)" do
    test "Tab to Home lists, Up/Down move selection with macOS Kitty codes, and Return activates",
         ctx do
      editor =
        open_home(ctx,
          editing_model: :cua,
          home: [place: :project, recents: ["lib/a.ex", "lib/b.ex"], git: nil]
        )

      assert editor_state(editor).workspace.launchpad.composer_focused?

      # Tab blurs the composer to the Home lists.
      after_tab = send_key_sync(editor, 9)
      refute after_tab.workspace.launchpad.composer_focused?
      assert after_tab.workspace.launchpad.focused_id == "recent-1"

      # macOS Kitty Down (57_353) moves selection to the second recent file; Up (57_352) returns.
      after_down = send_key_sync(editor, 57_353)
      assert after_down.workspace.launchpad.focused_id == "recent-2"

      after_up = send_key_sync(editor, 57_352)
      assert after_up.workspace.launchpad.focused_id == "recent-1"

      # Down again, then Return (13) opens lib/b.ex.
      send_key_sync(editor, 57_353)
      send_key_sync(editor, 13)

      refute showing_home?(editor)

      assert Minga.Buffer.file_path(editor_state(editor).workspace.buffers.active) ==
               Path.join(ctx.root, "lib/b.ex")
    end

    test "AppKit Up/Down codes also navigate Home lists after Tab", ctx do
      editor =
        open_home(ctx,
          editing_model: :cua,
          home: [place: :project, recents: ["lib/a.ex", "lib/b.ex"], git: nil]
        )

      send_key_sync(editor, 9)
      assert send_key_sync(editor, 0xF701).workspace.launchpad.focused_id == "recent-2"
      assert send_key_sync(editor, 0xF700).workspace.launchpad.focused_id == "recent-1"
    end

    test "arrow, forward Delete, and named keys never insert private-use characters into Home draft",
         ctx do
      editor = open_home(ctx, editing_model: :cua)
      send_keys_sync(editor, "draft")
      assert editor_state(editor).workspace.launchpad.composer_text == "draft"

      named_keys = [
        # macOS Kitty arrow keys (Left, Right, Up, Down)
        57_350,
        57_351,
        57_352,
        57_353,
        # macOS Kitty Home, End, PageUp, PageDown, F1..F12, Forward Delete, legacy Kitty delete
        57_360,
        57_361,
        57_362,
        57_363,
        57_364,
        57_375,
        57_376,
        57_349,
        # AppKit NSEvent PUA keys and surrogates / out-of-range scalars
        0xF700,
        0xF701,
        0xF702,
        0xF703,
        0xF728,
        0xF747,
        0xD800,
        0x110000
      ]

      for code <- named_keys do
        state = send_key_sync(editor, code)
        assert state.workspace.launchpad.composer_text == "draft"
        assert state.workspace.launchpad.composer_focused?
      end
    end

    test "literal characters outside named-key PUA ranges are still typed into Home draft and New project path",
         ctx do
      editor = open_home(ctx, editing_model: :cua)

      # U+F8FF and U+E62D lie outside Kitty 57_344..57_454 and AppKit 0xF700..0xF747.
      send_gui_action_sync(editor, {:text_commit, :ordered, <<0xF8FF::utf8, 0xE62D::utf8>>})

      assert editor_state(editor).workspace.launchpad.composer_text ==
               <<0xF8FF::utf8, 0xE62D::utf8>>

      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_gui_action_sync(editor, {:text_commit, :ordered, <<0xF8FF::utf8>>})

      assert {:new_project, %{path_text: <<0xF8FF::utf8>>}} =
               editor_state(editor).shell_runtime.state.modal
    end

    test "arrow, forward Delete, and named keys never insert private-use characters into New project path",
         ctx do
      editor = open_home(ctx, editing_model: :cua)
      send_gui_action_sync(editor, {:execute_command, "project_new"})
      assert {:new_project, _} = editor_state(editor).shell_runtime.state.modal

      send_keys_sync(editor, "~/code/app")
      assert {:new_project, payload} = editor_state(editor).shell_runtime.state.modal
      assert payload.path_text == "~/code/app"

      named_keys = [
        9,
        57_350,
        57_351,
        57_352,
        57_353,
        57_360,
        57_361,
        57_362,
        57_363,
        57_364,
        57_375,
        57_376,
        57_349,
        0xF700,
        0xF701,
        0xF702,
        0xF703,
        0xF728,
        0xF747,
        0xD800,
        0x110000
      ]

      for code <- named_keys do
        state = send_key_sync(editor, code)
        assert {:new_project, kept} = state.shell_runtime.state.modal
        assert kept.path_text == "~/code/app"
      end
    end

    test "repeating New project or dispatching outside commands preserves the dialog and its path",
         ctx do
      editor = open_home(ctx, editing_model: :cua)
      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_keys_sync(editor, "~/code/keep-me")

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               editor_state(editor).shell_runtime.state.modal

      # Repeating project_new via GUI menu command, keybinding, or direct command execution keeps the path.
      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_key_sync(editor, ?n, Bitwise.bor(0x08, 0x01))
      send_key_sync(editor, ?N, Bitwise.bor(0x02, 0x01))

      Call.replace_state(editor.editor, &MingaEditor.Commands.Project.execute(&1, :project_new))

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               editor_state(editor).shell_runtime.state.modal

      # Outside GUI commands respect the modal's input ownership.
      for action <- [
            {:execute_command, "new_buffer"},
            {:execute_command, "project_find_file"},
            {:execute_command, "command_palette"},
            {:execute_command, "quit"},
            {:toggle_panel, 0},
            {:search_focus, false},
            {:empty_state_activate, "recent-1"},
            {:surface_action_payload, 192, 1, "composer_change", 0, 0, "leaked"}
          ] do
        state = send_gui_action_sync(editor, action)
        assert {:new_project, %{path_text: "~/code/keep-me"}} = state.shell_runtime.state.modal
        assert showing_home?(editor)
        assert state.workspace.buffers.list == []
        assert state.workspace.launchpad.composer_text == ""
      end

      # Modal's own paste and cancel actions still work.
      send(editor.editor, {:minga_input, {:paste_event, "-v2"}})
      state = editor_state(editor)

      assert {:new_project, %{path_text: "~/code/keep-me-v2"}} =
               state.shell_runtime.state.modal

      closed = send_gui_action_sync(editor, {:surface_action, 193, 1, "cancel", 0})
      assert closed.shell_runtime.state.modal == :none
    end

    test "CUA space_leader_gesture types literal spaces and chorded characters into New project path",
         ctx do
      editor = open_home(ctx, editing_model: :cua)
      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_keys_sync(editor, "~/My")

      send_gui_action_sync(editor, {:space_leader_gesture, :begin})
      after_tap = send_gui_action_sync(editor, {:space_leader_gesture, :tap})
      assert {:new_project, %{path_text: "~/My "}} = after_tap.shell_runtime.state.modal

      send_gui_action_sync(editor, {:space_leader_gesture, :begin})
      after_chord = send_gui_action_sync(editor, {:space_leader_gesture, {:chord, ?P, 0}})
      assert {:new_project, %{path_text: "~/My  P"}} = after_chord.shell_runtime.state.modal
    end

    test "Settings config_update succeeds while New project owns editor input, while open_config stays gated",
         ctx do
      options_server = start_supervised!({Minga.Config.Options, name: nil})
      editor = open_home(ctx, editing_model: :cua, options_server: options_server)
      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_keys_sync(editor, "~/code/keep-me")

      after_update = send_gui_action_sync(editor, {:config_update, :tab_width, 4})
      assert Minga.Config.Options.get(options_server, :tab_width) == 4

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               after_update.shell_runtime.state.modal

      after_open_config = send_gui_action_sync(editor, {:execute_command, "open_config"})
      assert after_open_config.workspace.buffers.list == []

      assert {:new_project, %{path_text: "~/code/keep-me"}} =
               after_open_config.shell_runtime.state.modal
    end

    test "opening New project while GUI search is active claims prompt focus and handles Esc",
         _ctx do
      editor =
        start_editor("hello\nworld",
          empty: false,
          editing_model: :cua,
          rendering: :disabled
        )

      searching = send_gui_action_sync(editor, {:search_focus, false})
      assert MingaEditor.FocusOwner.derive(searching).responder == :search_query

      opened = send_gui_action_sync(editor, {:execute_command, "project_new"})
      assert {:new_project, _} = opened.shell_runtime.state.modal
      assert %{responder: :editor_view, surface: :prompt} = MingaEditor.FocusOwner.derive(opened)

      send_keys_sync(editor, "~/code/app")

      assert {:new_project, %{path_text: "~/code/app"}} =
               editor_state(editor).shell_runtime.state.modal

      after_esc = send_key_sync(editor, 27)
      assert after_esc.shell_runtime.state.modal == :none
      assert MingaEditor.FocusOwner.derive(after_esc).responder == :search_query
    end

    test "Ctrl+. in Vim Insert over a buffer does not open Act menu while New project is open",
         _ctx do
      editor =
        start_editor("hello\nworld",
          empty: false,
          editing_model: :vim,
          rendering: :disabled
        )

      # Enter Vim Insert mode over the file buffer before opening New project.
      send_key_sync(editor, ?i)
      assert editor_state(editor).workspace.editing.mode == :insert

      opened = send_gui_action_sync(editor, {:execute_command, "project_new"})
      assert {:new_project, %{path_text: ""}} = opened.shell_runtime.state.modal

      after_ctrl_period = send_key_sync(editor, ?., 0x02)
      assert after_ctrl_period.shell_runtime.state.act_menu == nil

      assert {:new_project, %{path_text: ""}} =
               after_ctrl_period.shell_runtime.state.modal

      assert %{responder: :editor_view, surface: :prompt} =
               MingaEditor.FocusOwner.derive(after_ctrl_period)
    end

    test "open which-key panel does not intercept Escape or run commands while New project is open",
         _ctx do
      editor =
        start_editor("hello\nworld",
          empty: false,
          editing_model: :cua,
          rendering: :disabled
        )

      # Open the leader which-key panel via the mode pill path, then open New project.
      state = editor_state(editor)
      with_which_key = MingaEditor.Input.WhichKey.open(state)
      assert with_which_key.shell_runtime.state.whichkey.node != nil

      opened = MingaEditor.Commands.execute(with_which_key, :project_new)
      assert {:new_project, %{path_text: ""}} = opened.shell_runtime.state.modal

      after_key = MingaEditor.Input.Router.route_key(opened, ?b, 0)
      assert {:new_project, %{path_text: "b"}} = after_key.shell_runtime.state.modal

      after_esc = MingaEditor.Input.Router.route_key(after_key, 27, 0)
      assert after_esc.shell_runtime.state.modal == :none

      # Clicking the mode pill path while New project is open without an existing panel stays closed.
      fresh_opened = MingaEditor.Commands.execute(state, :project_new)
      assert fresh_opened.shell_runtime.state.whichkey.node == nil

      assert MingaEditor.Input.WhichKey.open(fresh_opened).shell_runtime.state.whichkey.node ==
               nil
    end

    test "live editor renders async New project failure without extra input and opens Home on success",
         ctx do
      ro_dir = Path.join(ctx.root, "readonly-parent")
      File.mkdir_p!(ro_dir)
      File.chmod!(ro_dir, 0o555)
      on_exit(fn -> File.chmod(ro_dir, 0o755) end)
      bad_path = Path.join(ro_dir, "blocked-app")

      project_server =
        start_supervised!(
          {Minga.Project,
           name: nil, subscribe: false, file_find_module: Minga.Project.SlowFileFind},
          id: {:project, System.unique_integer([:positive])}
        )

      editor =
        start_editor("hello\nworld",
          empty: false,
          editing_model: :cua,
          rendering: :enabled,
          project_server: project_server
        )

      send_gui_action_sync(editor, {:execute_command, "project_new"})
      send_gui_action_sync(editor, {:surface_action_payload, 193, 1, "change", 0, 0, bad_path})
      send_gui_action_sync(editor, {:surface_action, 193, 1, "submit", 0})

      failed =
        wait_until(editor, fn state ->
          match?(
            {:new_project, %{submitting?: false, error: err}} when err != "",
            state.shell_runtime.state.modal
          )
        end)

      assert {:new_project, %{path_text: ^bad_path, error: err}} =
               failed.shell_runtime.state.modal

      assert err =~ "Could not create"

      # Path remains editable after the async failure.
      after_backspace = send_key_sync(editor, 127)

      assert {:new_project, %{path_text: edited_path, error: ""}} =
               after_backspace.shell_runtime.state.modal

      assert edited_path == String.slice(bad_path, 0..-2//1)

      # Submitting an existing folder ignores a late GUI edit and opens Home without spawning git init.
      outside =
        Path.join(System.tmp_dir!(), "minga-live-new-proj-#{System.unique_integer([:positive])}")

      good_path = Path.join(outside, "live-home-app")
      File.mkdir_p!(good_path)
      on_exit(fn -> File.rm_rf!(outside) end)
      {:ok, canonical} = Minga.Project.Root.canonical_path(good_path)

      send_gui_action_sync(editor, {:surface_action_payload, 193, 1, "change", 0, 0, good_path})
      send_gui_action_sync(editor, {:surface_action, 193, 1, "submit", 0})

      send_gui_action_sync(
        editor,
        {:surface_action_payload, 193, 1, "change", 0, 0, Path.join(outside, "late-edit")}
      )

      opened_home =
        wait_until(editor, fn state ->
          state.shell_runtime.state.modal == :none and
            match?(%{place: :folder, root: ^canonical}, state.workspace.launchpad)
        end)

      assert opened_home.workspace.buffers.active == nil
      assert opened_home.workspace.file_tree.project_root == canonical
    end
  end

  describe "CUA Home All sessions footer reachability (#6133)" do
    test "Tab and Down navigation reach All sessions with zero chats and Return activates it",
         ctx do
      editor =
        open_home(ctx,
          editing_model: :cua,
          home: [place: :project, recents: [], git: nil, recent_chats: []]
        )

      assert editor_state(editor).workspace.launchpad.composer_focused?

      # Tab blurs composer to list mode (first Next action).
      after_tab = send_key_sync(editor, 9)
      refute after_tab.workspace.launchpad.composer_focused?
      assert after_tab.workspace.launchpad.focused_id == "action-project_find_file"

      # Move down across the 4 project actions to reach All sessions.
      Enum.each(1..4, fn _ -> send_key_sync(editor, 57_353) end)

      state = editor_state(editor)
      assert state.workspace.launchpad.focused_id == "action-agent_session_history"

      model =
        state
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      assert model.focused_id == "action-agent_session_history"
      refute model.composer_focused?

      # Return activates All sessions (opens AgentSessionSource picker).
      send_key_sync(editor, 13)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentSessionSource}}} =
               editor_state(editor).shell_runtime.state.modal
    end

    test "Tab and Down navigation reach All sessions with many chats and Return activates it",
         ctx do
      many_chats =
        for i <- 1..60 do
          %{id: "c-#{i}", label: "Chat #{i}", live_state: :done, group: :earlier}
        end

      editor =
        open_home(ctx,
          editing_model: :cua,
          home: [place: :project, recents: ["lib/a.ex"], git: nil, recent_chats: many_chats]
        )

      assert editor_state(editor).workspace.launchpad.composer_focused?

      # Tab blurs composer to recent-1.
      after_tab = send_key_sync(editor, 9)
      refute after_tab.workspace.launchpad.composer_focused?
      assert after_tab.workspace.launchpad.focused_id == "recent-1"

      # Move down across 1 recent file + 50 retained chats + 4 project actions = 55 steps.
      retained_count =
        editor_state(editor)
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.retained_chat_ids()
        |> length()

      assert retained_count == EmptyState.max_recent_chats()

      Enum.each(1..(1 + retained_count + 4), fn _ -> send_key_sync(editor, 57_353) end)

      state = editor_state(editor)
      assert state.workspace.launchpad.focused_id == "action-agent_session_history"

      model =
        state
        |> MingaEditor.Frontend.Emit.Context.from_editor_state()
        |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()

      assert model.focused_id == "action-agent_session_history"

      send_key_sync(editor, 13)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentSessionSource}}} =
               editor_state(editor).shell_runtime.state.modal
    end
  end

  defp mode_pill_text(editor) do
    {mode, _file} = mode_and_file_text(editor)
    mode
  end

  defp mode_and_file_text(editor) do
    state = editor_state(editor)
    theme = MingaEditor.UI.Theme.get!(MingaEditor.UI.Theme.default())

    data =
      state
      |> MingaEditor.StatusBar.Data.from_state()
      |> MingaEditor.StatusBar.Data.to_modeline_data()

    %{left: left} = MingaEditor.Shell.Traditional.Modeline.gui_segments(data, theme)
    mode = Enum.find(left, &(&1.id == :mode)).text
    file = Enum.find(left, &(&1.id == :filename)).text
    {mode, file}
  end

  describe "Home Native provider readiness, model selection, and first send (#6127)" do
    test "shows :none when Native has no credentials and :connected when Native credentials are configured without an open conversation",
         ctx do
      unconfigured =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: :"unconfigured_home_routes_#{System.unique_integer([:positive])}",
              models: [],
              providers: []
            ]
          ]
        )

      configured_options = start_supervised!({Minga.Config.Options, name: nil})
      Minga.Config.Options.set(configured_options, :agent_model, "openai:gpt-6.1-sol")
      Minga.Config.Options.set(configured_options, :agent_thinking_level, "medium")

      unconfigured_model = home_empty_state(editor_state(unconfigured))
      assert unconfigured_model.provider_status == :none
      assert unconfigured_model.composer_placeholder =~ "connects a provider"
      assert editor_state(unconfigured).conversations == %{}

      send(
        unconfigured.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep draft"}}}
      )

      send(
        unconfigured.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
               editor_state(unconfigured).shell_runtime.state.modal

      assert editor_state(unconfigured).workspace.launchpad.composer_text == "Keep draft"

      configured =
        open_home(ctx,
          options_server: configured_options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(
                model_id: "gpt-6.1-sol",
                display_name: "GPT 6.1 Sol"
              )
          ]
        )

      configured_state = editor_state(configured)
      assert configured_state.conversations == %{}
      configured_model = home_empty_state(configured_state)
      assert configured_model.provider_status == :connected
      assert configured_model.model_label == "GPT 6.1 Sol"
      assert configured_model.thinking_label == "Medium"
      refute configured_model.composer_placeholder =~ "connects a provider"
    end

    test "model selector on Home picks a model and thinking level, updates Home, and sends the first prompt on that exact model",
         ctx do
      test_pid = self()
      options = start_supervised!({Minga.Config.Options, name: nil})

      resolver_opts =
        [
          backend_spec: MingaAgent.ProviderPacks.Native.spec(),
          credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
          models: [
            native_test_model("gpt-first", "GPT First", ["low", "high"]),
            native_test_model("gpt-second", "GPT Second", ["low", "high"])
          ],
          providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
        ]

      provider_opts = [
        credential_opts: [
          env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
          credentials_reader: fn _path -> {:ok, %{}} end
        ],
        model_resolver_opts: resolver_opts,
        config: %MingaAgent.Config{tool_approval: :none},
        max_retries: 0,
        llm_client: fn model, messages, opts ->
          send(test_pid, {:llm_request, model.id, messages, opts})
          stream_text_reply("Confirmed from Home")
        end
      ]

      editor =
        open_home(ctx,
          options_server: options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: provider_opts
        )

      # Clicking the model selector opens available model choices, not provider setup.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
               editor_state(editor).shell_runtime.state.modal

      {second_idx, _index, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT Second"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, second_idx}}}
      )

      # Selecting a model with multiple thinking levels opens AgentModelLevelSource.
      assert {:picker,
              %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelLevelSource} = lpui}} =
               editor_state(editor).shell_runtime.state.modal

      {high_idx, _index, _item} =
        Enum.find(lpui.activation_offer.items, fn {_id, _idx, item} -> item.id == "high" end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, lpui.activation_offer.generation, high_idx}}}
      )

      assert editor_state(editor).shell_runtime.state.modal == :none
      home_model = home_empty_state(editor_state(editor))
      assert home_model.provider_status == :connected
      assert home_model.model_label == "GPT Second"
      assert home_model.thinking_label == "High"

      # Send starts one conversation and submits the prompt once after the session is ready.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Explain home send"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-second", messages, llm_opts}
      assert Enum.any?(messages, &match?(%{role: :user}, &1))
      assert Keyword.get(llm_opts, :reasoning_effort) == :high
      refute_receive {:llm_request, _, _, _}

      wait_until(editor, fn state ->
        session = Conversations.session(state)

        is_pid(session) and
          match?({:conversation, ^session}, state.workspace.agent_ui.chat_lifecycle) and
          state.workspace.agent_ui.panel.model_name == "GPT Second" and
          state.workspace.agent_ui.panel.thinking_level == "high" and
          state.shell_runtime.state.agent_surfaces.presentation.runtime.status == :idle and
          match?(
            {:ok, %{pending_home_draft: nil}},
            Conversations.fetch(state, Conversations.focused_id(state))
          )
      end)

      state = editor_state(editor)
      assert map_size(state.conversations) == 1
      assert state.shell_runtime.state.agent_surfaces.presentation.error == nil
      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) == ""
      session = Conversations.session(state)

      assert Enum.count(
               MingaAgent.Session.messages(session),
               &match?({:user, "Explain home send"}, &1)
             ) == 1

      # After the first turn succeeds, a later turn's error does not restore the already-sent Home draft.
      send(
        editor.editor,
        {:agent_event, session, {:error, "Later turn failed"}}
      )

      wait_until(editor, fn st ->
        st.shell_runtime.state.agent_surfaces.presentation.error == "Later turn failed"
      end)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(editor_state(editor).workspace.agent_ui) ==
               ""
    end

    test "retains draft and shows error when Native rejects the initial request asynchronously at the service",
         ctx do
      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(
                model_id: "gpt-6.1-sol",
                display_name: "GPT 6.1 Sol"
              ),
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn _model, _messages, _opts ->
              {:error, :upstream_service_unavailable}
            end
          ]
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep on async refusal"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      wait_until(editor, fn st ->
        MingaEditor.Agent.PromptBuffer.prompt_text(st.workspace.agent_ui) ==
          "Keep on async refusal" and
          is_binary(st.shell_runtime.state.agent_surfaces.presentation.error)
      end)

      state = editor_state(editor)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) ==
               "Keep on async refusal"

      assert is_binary(state.shell_runtime.state.agent_surfaces.presentation.error)
    end

    test "editing or clearing the restored draft before Retry does not send the original Home prompt",
         ctx do
      test_pid = self()

      for action <- [:edit, :clear] do
        editor =
          open_home(ctx,
            agent_provider_module: MingaAgent.Providers.Native,
            agent_session_manager: self(),
            agent_provider_opts: [
              credential_opts: [
                env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
                credentials_reader: fn _path -> {:ok, %{}} end
              ],
              model_resolver_opts:
                MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
            ]
          )

        send(
          editor.editor,
          {:minga_input,
           {:gui_action,
            {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Original draft"}}}
        )

        send(
          editor.editor,
          {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
        )

        assert_receive {:"$gen_call", from, {:start_session, _opts}}
        GenServer.reply(from, {:error, :start_rejected})

        wait_until(editor, fn st ->
          match?({:failed, _}, st.workspace.agent_ui.chat_lifecycle)
        end)

        buf = editor_state(editor).workspace.agent_ui.panel.prompt_buffer
        expected_text = if action == :edit, do: "Edited after failure", else: ""
        :ok = Minga.Buffer.replace_content(buf, expected_text)

        Call.replace_state(editor.editor, &MingaEditor.Commands.AgentSession.retry_start/1)
        assert_receive {:"$gen_call", retry_from, {:start_session, retry_opts}}
        retry_id = Keyword.fetch!(retry_opts, :session_id)

        session =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 {:"$gen_call", call_from, {:send_prompt, text}} ->
                   send(test_pid, {:unexpected_retry_send, text})
                   GenServer.reply(call_from, :ok)
               after
                 200 -> :ok
               end
             end},
            id: :"retry_stand_in_#{action}_#{System.unique_integer([:positive])}"
          )

        GenServer.reply(retry_from, {:ok, retry_id, session})

        wait_until(editor, fn st ->
          Conversations.session(st) == session
        end)

        refute_receive {:unexpected_retry_send, _}, 100

        assert MingaEditor.Agent.PromptBuffer.prompt_text(editor_state(editor).workspace.agent_ui) ==
                 expected_text
      end
    end

    test "retains draft and shows the reason when session start fails before binding", ctx do
      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
          ]
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Preserve on start failure"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", from, {:start_session, _opts}}
      GenServer.reply(from, {:error, :start_rejected})

      wait_until(editor, fn state ->
        match?({:failed, _failure}, state.workspace.agent_ui.chat_lifecycle)
      end)

      state = editor_state(editor)
      assert {:failed, failure} = state.workspace.agent_ui.chat_lifecycle
      assert failure.message != ""

      assert MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) ==
               "Preserve on start failure"

      # Retrying a failed Home start does not duplicate the restored draft.
      Call.replace_state(editor.editor, &MingaEditor.Commands.AgentSession.retry_start/1)
      assert_receive {:"$gen_call", retry_from, {:start_session, _opts}}
      GenServer.reply(retry_from, {:error, :start_rejected_again})

      wait_until(editor, fn st ->
        match?({:failed, _failure}, st.workspace.agent_ui.chat_lifecycle)
      end)

      assert MingaEditor.Agent.PromptBuffer.prompt_text(editor_state(editor).workspace.agent_ui) ==
               "Preserve on start failure"
    end

    test "FrameIntent returns nil Home fields off Home and reads cached readiness on Home without disk I/O",
         ctx do
      off_home =
        MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
        |> MingaEditor.RenderPipeline.FrameIntent.from_editor_state()

      assert off_home.home_provider_status == nil
      assert off_home.home_model_label == ""
      assert off_home.home_thinking_label == ""

      reads = :atomics.new(1, [])

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{},
              credentials_reader: fn _path ->
                :atomics.add(reads, 1, 1)
                {:ok, %{}}
              end
            ],
            model_resolver_opts: [
              inference_routes: :"frame_intent_routes_#{System.unique_integer([:positive])}",
              models: [],
              providers: []
            ]
          ]
        )

      state = editor_state(editor)
      reads_after_open = :atomics.get(reads, 1)

      intent = MingaEditor.RenderPipeline.FrameIntent.from_editor_state(state)
      assert intent.home_provider_status == :none
      assert :atomics.get(reads, 1) == reads_after_open
    end

    test "removing credentials after picking a Native model on Home drops readiness to :none and retains the draft",
         ctx do
      config_dir = Minga.Test.TempDir.create!()
      File.mkdir_p!(Path.join(config_dir, "minga"))

      credential_opts = [
        config_dir: config_dir,
        env: %{},
        oauth_path: Path.join(config_dir, "oauth.json")
      ]

      :ok = MingaAgent.Credentials.store("openai", "fixture-key", credential_opts)

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: credential_opts,
            model_resolver_opts: [
              backend_spec: MingaAgent.ProviderPacks.Native.spec(),
              credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :file}, nil),
              models: [native_test_model("gpt-file", "GPT File", [])],
              providers: [
                %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
              ]
            ]
          ]
        )

      # Click model selector and choose the Native model; Home shows :connected.
      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)

      {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

      {idx, _i, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT File"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx}}}
      )

      assert editor_state(editor).shell_runtime.state.modal == :none
      assert home_empty_state(editor_state(editor)).provider_status == :connected

      # Remove credentials and notify the editor; Home drops back to :none and blocks submit.
      File.rm!(Path.join([config_dir, "minga", "credentials.json"]))
      send(editor.editor, {:minga_event, :agent_shared_model_discovery_changed, %{}})

      wait_until(editor, fn st ->
        home_empty_state(st).provider_status == :none
      end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep me"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert editor_state(editor).workspace.launchpad.composer_text == "Keep me"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentConnectionSource}}} =
               editor_state(editor).shell_runtime.state.modal
    end

    test "retains draft and shows the reason when the started session rejects the prompt", ctx do
      test_pid = self()

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "gpt-6.1-sol")
          ]
        )

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep rejected draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", from, {:start_session, opts}}
      id = Keyword.fetch!(opts, :session_id)

      # Start a session stand-in that rejects the send_prompt follow-up.
      session =
        start_supervised!(
          {Task,
           fn ->
             reject_loop(test_pid)
           end},
          id: :home_reject_session
        )

      GenServer.reply(from, {:ok, id, session})
      assert_receive {:rejected_send_prompt, "Keep rejected draft"}

      wait_until(editor, fn state ->
        MingaEditor.Agent.PromptBuffer.prompt_text(state.workspace.agent_ui) ==
          "Keep rejected draft" and
          is_binary(state.shell_runtime.state.notice.message) and
          state.shell_runtime.state.notice.message =~ "Could not send prompt"
      end)
    end

    test "implicit Codex OAuth-only or Apple-only setup shows :connected with empty label until a model is picked, while keeping the picker available",
         ctx do
      oauth_dir = Minga.Test.TempDir.create!()
      oauth_path = Path.join(oauth_dir, "oauth.json")

      File.write!(
        oauth_path,
        JSON.encode!(%{"openai-codex" => %{"accountId" => "codex-acct-1"}})
      )

      codex_only =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{},
              credentials_reader: fn _path -> {:ok, %{}} end,
              oauth_path: oauth_path
            ],
            model_resolver_opts: [
              inference_routes: :"codex_only_routes_#{System.unique_integer([:positive])}",
              models: [native_test_model("gpt-5.4", "GPT 5.4", [])],
              providers: [
                %{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}
              ]
            ]
          ]
        )

      codex_model = home_empty_state(editor_state(codex_only))
      assert codex_model.provider_status == :connected
      assert codex_model.model_label == ""
      refute MingaEditor.State.Launchpad.send_ready?(editor_state(codex_only))
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(codex_only))

      send(
        codex_only.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Use Codex"}}}
      )

      send(
        codex_only.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      codex_state = editor_state(codex_only)
      assert codex_state.workspace.launchpad.composer_text == "Use Codex"
      assert codex_state.shell_runtime.state.notice.message =~ "Codex"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               codex_state.shell_runtime.state.modal

      await_picker_fetch(codex_only)
      {:picker, %{picker_ui: cpui}} = editor_state(codex_only).shell_runtime.state.modal

      {codex_idx, _i, _item} =
        Enum.find(cpui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT 5.4"
        end)

      send(
        codex_only.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, cpui.activation_offer.generation, codex_idx}}}
      )

      assert home_empty_state(editor_state(codex_only)).provider_status == :connected
      assert home_empty_state(editor_state(codex_only)).model_label == "GPT 5.4"
      assert editor_state(codex_only).workspace.launchpad.composer_text == "Use Codex"

      apple_only =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: :"apple_only_routes_#{System.unique_integer([:positive])}",
              apple_discovery: {:ok, 4096},
              models: [],
              providers: []
            ]
          ]
        )

      apple_model = home_empty_state(editor_state(apple_only))
      assert apple_model.provider_status == :connected
      assert apple_model.model_label == ""
      refute MingaEditor.State.Launchpad.send_ready?(editor_state(apple_only))
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(apple_only))

      send(
        apple_only.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Use Apple"}}}
      )

      send(
        apple_only.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert editor_state(apple_only).workspace.launchpad.composer_text == "Use Apple"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               editor_state(apple_only).shell_runtime.state.modal

      await_picker_fetch(apple_only)
      {:picker, %{picker_ui: apui}} = editor_state(apple_only).shell_runtime.state.modal

      {apple_idx, _i, _item} =
        Enum.find(apui.activation_offer.items, fn {_id, _idx, item} ->
          item.label =~ "Apple Intelligence"
        end)

      send(
        apple_only.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, apui.activation_offer.generation, apple_idx}}}
      )

      assert home_empty_state(editor_state(apple_only)).provider_status == :connected
      assert home_empty_state(editor_state(apple_only)).model_label =~ "Apple Intelligence"
      assert editor_state(apple_only).workspace.launchpad.composer_text == "Use Apple"
    end

    test "selected Native contributed route going offline drops readiness to :none while another route stays ready, and Home switches without losing the draft",
         ctx do
      events = :"route_home_events_#{System.unique_integer([:positive])}"
      registry = :"route_home_registry_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events})
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry, events: events})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-a",
          display_name: "Model A",
          reasoning_levels: ["off"]
        )

      model_b =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-b",
          display_name: "Model B",
          reasoning_levels: ["off"]
        )

      {:ok, reporter_a} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_a},
            id: "route_a",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route A"
          ],
          config: [models: [model_a]]
        )

      {:ok, reporter_b} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_b},
            id: "route_b",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route B"
          ],
          config: [models: [model_b]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_a, {:ready, "acct"})

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_b, {:ready, "acct"})

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: registry,
              models: [],
              providers: []
            ]
          ]
        )

      # Open an unrelated ready conversation so we also verify open chats do not mask an offline route.
      ready_pid = start_supervised!({Minga.Test.StubServer, []}, id: :unrelated_ready_chat)

      Call.replace_state(editor.editor, fn st ->
        conn = %MingaAgent.Session.ConnectionSnapshot{
          target:
            MingaAgent.Session.ConnectionTarget.new(ready_pid, "chat-ready", nil, make_ref()),
          credential_readiness: :configured,
          model_selection: nil,
          provider_phase: :idle,
          operation: :idle,
          problem: nil
        }

        conv =
          MingaEditor.State.Conversation.new(
            "chat-ready",
            MingaEditor.Agent.UIState.new()
            |> MingaEditor.Agent.UIState.project_connection(conn)
          )
          |> MingaEditor.State.Conversation.attach(ready_pid)

        MingaEditor.State.Conversations.open(st, conv)
      end)

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "pick_model", 0}}}
      )

      await_picker_fetch(editor)
      {:picker, %{picker_ui: pui}} = editor_state(editor).shell_runtime.state.modal

      {idx_a, _i, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "Model A"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, idx_a}}}
      )

      assert home_empty_state(editor_state(editor)).provider_status == :connected
      assert home_empty_state(editor_state(editor)).model_label == "Model A"

      # Route A goes offline while Route B and the unrelated chat remain ready.
      offline = {:unavailable, :disconnected, "Start Route A daemon."}
      :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter_a, offline)
      {:ok, validated} = MingaAgent.InferenceRoute.Status.new(offline)

      send(
        editor.editor,
        {:minga_event, :inference_route_status_changed,
         %MingaAgent.InferenceRoute.StatusChangedEvent{
           route_id: "route_a",
           short_name: "Route A",
           status: validated
         }}
      )

      wait_until(editor, fn st ->
        home_empty_state(st).provider_status == :none
      end)

      assert home_empty_state(editor_state(editor)).model_label == ""
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(editor))

      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep route draft"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      state = editor_state(editor)
      assert state.workspace.launchpad.composer_text == "Keep route draft"
      assert state.shell_runtime.state.notice.message =~ "Start Route A daemon."

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               state.shell_runtime.state.modal

      await_picker_fetch(editor)
      {:picker, %{picker_ui: pui2}} = editor_state(editor).shell_runtime.state.modal

      {idx_b, _i, _item} =
        Enum.find(pui2.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "Model B"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui2.activation_offer.generation, idx_b}}}
      )

      assert home_empty_state(editor_state(editor)).provider_status == :connected
      assert home_empty_state(editor_state(editor)).model_label == "Model B"
      assert editor_state(editor).workspace.launchpad.composer_text == "Keep route draft"

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", _from, {:start_session, start_opts}}
      assert Keyword.get(start_opts, :model_name) =~ "ms2_"
    end

    test "Home readiness refresh and Submit do not block while InferenceRouteRegistry persists a connection",
         ctx do
      registry = :"blocked_route_registry_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: registry})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(id: "model-ets", display_name: "ETS Model")

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          registry,
          [
            source: {:extension, :route_ets},
            id: "route_ets",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route ETS"
          ],
          config: [models: [model_a]]
        )

      :ok = MingaAgent.InferenceRouteRegistry.report_status(registry, reporter, {:ready, "acct"})
      {:ok, entry} = MingaAgent.InferenceRouteRegistry.lookup(registry, "route_ets")

      editor =
        open_home(ctx,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_session_manager: self(),
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [
              inference_routes: registry,
              models: [],
              providers: []
            ]
          ]
        )

      test_pid = self()

      blocker =
        Task.async(fn ->
          MingaAgent.InferenceRouteRegistry.commit_connection(
            registry,
            "route_ets",
            entry.registration,
            entry.models,
            {:ready, "acct"},
            fn ->
              send(test_pid, {:registry_blocked, self()})

              receive do
                :release_registry -> :ok
              end
            end
          )
        end)

      assert_receive {:registry_blocked, registry_pid}

      # Typing, FrameIntent, and Submit all complete promptly while the registry mailbox is blocked.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Nonblocking send"}}}
      )

      state = editor_state(editor)
      assert home_empty_state(state).provider_status == :connected

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:"$gen_call", _from, {:start_session, _opts}}

      send(registry_pid, :release_registry)
      assert :ok = Task.await(blocker)
    end

    test "missing configured hosted or contributed model under an otherwise-ready provider reports :none, retains draft, and opens the model picker",
         ctx do
      hosted_options =
        start_supervised!({Minga.Config.Options, name: nil}, id: :missing_hosted_opts)

      {:ok, _} = Minga.Config.Options.set(hosted_options, :agent_model, "openai:gpt-missing")

      hosted =
        open_home(ctx,
          options_server: hosted_options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts:
              MingaAgent.Test.ModelSelectionFixture.resolver_opts(
                model_id: "gpt-6.1-sol",
                display_name: "GPT 6.1 Sol"
              )
          ]
        )

      hosted_model = home_empty_state(editor_state(hosted))
      assert hosted_model.provider_status == :none
      assert hosted_model.model_label == ""
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(hosted))

      send(
        hosted.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep stale hosted draft"}}}
      )

      send(
        hosted.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      hosted_after = editor_state(hosted)
      assert hosted_after.workspace.launchpad.composer_text == "Keep stale hosted draft"
      assert hosted_after.shell_runtime.state.notice.message =~ "openai:gpt-missing"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               hosted_after.shell_runtime.state.modal

      # Missing contributed route model under a ready contributed route behaves identically.
      route_registry = :"missing_route_model_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.InferenceRouteRegistry, name: route_registry})

      model_a =
        MingaAgent.Test.FixtureInferenceRoute.model(
          id: "model-a",
          display_name: "Model A",
          reasoning_levels: ["off"]
        )

      {:ok, reporter} =
        MingaAgent.InferenceRouteRegistry.register(
          route_registry,
          [
            source: {:extension, :route_missing_model},
            id: "route_m",
            module: MingaAgent.Test.FixtureInferenceRoute,
            display_name: "Route M"
          ],
          config: [models: [model_a]]
        )

      :ok =
        MingaAgent.InferenceRouteRegistry.report_status(
          registry_or_name(route_registry),
          reporter,
          {:ready, "acct"}
        )

      route_options =
        start_supervised!({Minga.Config.Options, name: nil}, id: :missing_route_opts)

      {:ok, _} = Minga.Config.Options.set(route_options, :agent_model, "route_m:model-missing")

      route_home =
        open_home(ctx,
          options_server: route_options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [env: %{}, credentials_reader: fn _path -> {:ok, %{}} end],
            model_resolver_opts: [inference_routes: route_registry, models: [], providers: []]
          ]
        )

      route_model = home_empty_state(editor_state(route_home))
      assert route_model.provider_status == :none
      assert route_model.model_label == ""
      assert MingaEditor.State.Launchpad.any_provider_ready?(editor_state(route_home))

      send(
        route_home.editor,
        {:minga_input,
         {:gui_action,
          {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Keep stale route draft"}}}
      )

      send(
        route_home.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      route_after = editor_state(route_home)
      assert route_after.workspace.launchpad.composer_text == "Keep stale route draft"
      assert route_after.shell_runtime.state.notice.message =~ "route_m:model-missing"

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource}}} =
               route_after.shell_runtime.state.modal
    end

    test "returning to Home displays Home's configured default instead of the previous chat's changed model and sends on it",
         ctx do
      test_pid = self()
      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, _} = Minga.Config.Options.set(options, :agent_model, "openai:gpt-first")

      resolver_opts = [
        backend_spec: MingaAgent.ProviderPacks.Native.spec(),
        credential_snapshot: MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil),
        models: [
          native_test_model("gpt-first", "GPT First", ["low", "high"]),
          native_test_model("gpt-second", "GPT Second", ["low", "high"])
        ],
        providers: [%{id: :openai, runtime: %{"base_url" => "https://api.openai.example/v1"}}]
      ]

      editor =
        open_home(ctx,
          options_server: options,
          agent_provider_module: MingaAgent.Providers.Native,
          agent_provider_opts: [
            credential_opts: [
              env: %{"OPENAI_API_KEY" => "fixture-openai-key"},
              credentials_reader: fn _path -> {:ok, %{}} end
            ],
            model_resolver_opts: resolver_opts,
            config: %MingaAgent.Config{tool_approval: :none},
            max_retries: 0,
            llm_client: fn model, _messages, _opts ->
              send(test_pid, {:llm_request, model.id})
              stream_text_reply("Reply from #{model.id}")
            end
          ]
        )

      assert home_empty_state(editor_state(editor)).model_label == "GPT First"

      # Send the first conversation on the configured default, then switch that conversation to GPT Second.
      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "First chat"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-first"}

      wait_until(editor, fn st ->
        st.shell_runtime.state.agent_surfaces.presentation.runtime.status == :idle
      end)

      send_keys_sync(editor, "<Space>mm")
      await_picker_fetch(editor)

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelSource} = pui}} =
               editor_state(editor).shell_runtime.state.modal

      {second_idx, _idx, _item} =
        Enum.find(pui.activation_offer.items, fn {_id, _idx, item} ->
          item.label == "GPT Second"
        end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, pui.activation_offer.generation, second_idx}}}
      )

      assert {:picker,
              %{picker_ui: %{source: MingaEditor.UI.Picker.AgentModelLevelSource} = lpui}} =
               editor_state(editor).shell_runtime.state.modal

      {low_idx, _idx, _item} =
        Enum.find(lpui.activation_offer.items, fn {_id, _idx, item} -> item.id == "low" end)

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:picker_item_activate, lpui.activation_offer.generation, low_idx}}}
      )

      wait_until(editor, fn st ->
        st.workspace.agent_ui.panel.model_name == "GPT Second"
      end)

      # Returning to Home must show Home's choice (GPT First) and send the new chat with GPT First.
      send_keys_sync(editor, "<Space>ph")
      assert showing_home?(editor)
      assert home_empty_state(editor_state(editor)).model_label == "GPT First"

      send(
        editor.editor,
        {:minga_input,
         {:gui_action, {:surface_action_payload, 192, 1, "composer_change", 0, 0, "Second chat"}}}
      )

      send(
        editor.editor,
        {:minga_input, {:gui_action, {:surface_action, 192, 1, "composer_submit", 0}}}
      )

      assert_receive {:llm_request, "gpt-first"}
    end
  end

  defp registry_or_name(name), do: name

  defp reject_loop(test_pid) do
    receive do
      {:"$gen_call", from, {:composer_send, :prompt, text, _authored}} ->
        send(test_pid, {:rejected_send_prompt, text})
        GenServer.reply(from, {:error, :provider_not_ready})
        reject_loop(test_pid)

      {:"$gen_call", from, {:send_prompt, text}} ->
        send(test_pid, {:rejected_send_prompt, text})
        GenServer.reply(from, {:error, :provider_not_ready})
        reject_loop(test_pid)

      {:"$gen_cast", _msg} ->
        reject_loop(test_pid)
    end
  end

  defp home_empty_state(state) do
    state
    |> MingaEditor.Frontend.Emit.Context.from_editor_state()
    |> MingaEditor.RenderModel.UI.EmptyStateBuilder.build()
  end

  defp native_test_model(model_id, display_name, reasoning_options) do
    %{
      id: "openai/#{model_id}",
      provider: :openai,
      name: display_name,
      provider_model_id: model_id,
      aliases: [],
      deprecated: false,
      retired: false,
      catalog_only: false,
      modalities: %{"input" => ["text"], "output" => ["text"]},
      capabilities: %{
        "tools" => %{"enabled" => true},
        "streaming" => %{"text" => true}
      },
      limits: %{"context" => 200_000, "input" => nil, "output" => 8_192},
      execution: %{
        text: %{
          supported: true,
          family: "openai_chat_compatible",
          wire_protocol: "openai_chat",
          transport: "http",
          provider_model_id: model_id,
          base_url: "https://api.openai.example/v1",
          path: "/chat/completions"
        }
      },
      extra: %{"reasoning_options" => reasoning_options},
      cost: %{}
    }
  end

  defp stream_text_reply(text) do
    {:ok, metadata_handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 1, output_tokens: 1}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [
         ReqLLM.StreamChunk.text(text),
         ReqLLM.StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
       ],
       metadata_handle: metadata_handle,
       cancel: fn -> :ok end,
       model: %LLMDB.Model{provider: :openai, id: "gpt-second", model: "gpt-second"},
       context: ReqLLM.Context.new([])
     }}
  end
end
