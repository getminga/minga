defmodule MingaEditor.Integration.NoticeActionsTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Keymap.Active
  alias Minga.Test.Storyboard.Registry
  alias Minga.Test.Storyboard.Session
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.StatusBar.Data

  test "inspecting a presented notice exposes its full explanation and runs the exact recovery" do
    session = Registry.drive("search.buffer.no_results", rendering: :enabled)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions
      details = {:gui_action, {:execute_command, "notice_details:" <> action.id}}
      session = Session.click(session, details)
      picker = Session.model(session).ui.picker
      assert picker.visible?
      assert picker.empty.title == "No matches for “limit_lable” in this buffer"
      assert [%{label: "search the project", annotation: "SPC s p"}] = picker.items

      session = Session.press(session, "↩")

      assert %{visible?: true, mode: :search_prompt, input: "limit_lable"} =
               Session.model(session).ui.minibuffer
    after
      Session.stop(session)
    end
  end

  for current_offer <- [:none, :different] do
    test "an admitted search recovery survives the expired origin deadline (current offer: #{current_offer})" do
      session = Registry.drive("search.buffer.no_results", rendering: :enabled)

      try do
        [action] = Session.model(session).ui.status_bar.data.message_actions
        # The origin's ten-second lifetime is already over at selection time,
        # but it was valid at the time the exact picker was admitted.
        origin_ms = System.monotonic_time(:millisecond) - 60_000

        :sys.replace_state(session.ctx.editor, fn state ->
          search =
            SearchData.offer_project_query(state.workspace.search, "limit_lable", origin_ms)

          state = %{state | workspace: SessionState.set_search(state.workspace, search)}
          state = NoticeWorkflow.inspect_presented(state, action.id, origin_ms + 1)

          case unquote(current_offer) do
            :none ->
              state

            :different ->
              search =
                SearchData.offer_project_query(
                  state.workspace.search,
                  "unrelated_query",
                  System.monotonic_time(:millisecond)
                )

              %{state | workspace: SessionState.set_search(state.workspace, search)}
          end
        end)

        assert Session.model(session).ui.picker.visible?
        session = Session.press(session, "↩")

        assert %{visible?: true, mode: :search_prompt, input: "limit_lable"} =
                 Session.model(session).ui.minibuffer

        if unquote(current_offer) == :different do
          search = editor_state(session.ctx).workspace.search

          assert {"unrelated_query", _} =
                   SearchData.take_project_offer(search, System.monotonic_time(:millisecond))
        end
      after
        Session.stop(session)
      end
    end
  end

  test "a replaced notice invalidates its admitted recovery picker action" do
    session = Registry.drive("search.buffer.no_results", rendering: :enabled)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions

      session =
        Session.click(session, {:gui_action, {:execute_command, "notice_details:" <> action.id}})

      assert Session.model(session).ui.picker.visible?

      :sys.replace_state(session.ctx.editor, &NoticeWorkflow.publish(&1, "Replacement notice"))
      session = Session.press(session, "↩")
      refute Session.model(session).ui.minibuffer.visible?
    after
      Session.stop(session)
    end
  end

  test "combined More admits the exact recovery, retains modeline facts and opens the notice by keyboard after resize" do
    session = Registry.drive("edit.modeline.notice", rendering: :enabled, width: 80, height: 24)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions
      session = Session.resize(session, 20, 24)

      session =
        Session.click(
          session,
          {:gui_action, {:execute_command, "inspect_modeline_notice:" <> action.id}}
        )

      popup = editor_state(session.ctx).shell_runtime.state.hover_popup
      text = MingaEditor.HoverPopup.copy_text(popup)
      assert text =~ "Notice and next steps: No matches for “limit_lable” in this buffer"
      assert text =~ "1 task needs you"
      assert text =~ "distinct_directory_with_a_very_long_identity"
      assert text =~ "Config"

      # A later search offer must not be consumed by the retained notice.
      :sys.replace_state(session.ctx.editor, fn state ->
        search =
          SearchData.offer_project_query(
            state.workspace.search,
            "different_query",
            System.monotonic_time(:millisecond)
          )

        %{state | workspace: SessionState.set_search(state.workspace, search)}
      end)

      session = Session.resize(session, 80, 24)
      session = Session.press(session, "TAB ↩")

      assert Session.model(session).ui.picker.empty.title ==
               "No matches for “limit_lable” in this buffer"

      session = Session.press(session, "↩")
      assert %{visible?: true, input: "limit_lable"} = Session.model(session).ui.minibuffer
      search = editor_state(session.ctx).workspace.search

      assert {"different_query", _} =
               SearchData.take_project_offer(search, System.monotonic_time(:millisecond))
    after
      Session.stop(session)
    end
  end

  test "combined More and its captured notice link reject replacement notices" do
    session = Registry.drive("edit.modeline.notice", rendering: :enabled, width: 20, height: 24)

    try do
      [action] = Session.model(session).ui.status_bar.data.message_actions
      command = {:gui_action, {:execute_command, "inspect_modeline_notice:" <> action.id}}
      session = Session.click(session, command)
      popup = editor_state(session.ctx).shell_runtime.state.hover_popup
      assert {:modeline, {:notice, _}} = MingaEditor.HoverPopup.link_at(popup, 2)
      :sys.replace_state(session.ctx.editor, &NoticeWorkflow.publish(&1, "Replacement notice"))

      session =
        Session.click(session, {:gui_action, {:hover_open_action, popup.offer_id, {:link, 2}}})

      refute Session.model(session).ui.picker.visible?
      assert editor_state(session.ctx).shell_runtime.state.hover_popup.offer_id == popup.offer_id
      session = Session.press(session, "esc")
      session = Session.click(session, command)
      refute Session.model(session).ui.hover_popup.visible?
    after
      Session.stop(session)
    end
  end

  test "the offered keyboard recovery remains available alongside the rich modeline" do
    session = Registry.drive("edit.modeline.notice", rendering: :enabled, width: 80, height: 24)

    try do
      session = Session.press(session, "SPC s p")
      assert %{visible?: true, input: "limit_lable"} = Session.model(session).ui.minibuffer
    after
      Session.stop(session)
    end
  end

  for {decision, key, expected} <- [
        {:reject, " ad", "hello world"},
        {:keep, " ay", "hello there"}
      ] do
    test "blocked Review teaches and executes the captured #{decision} shortcut" do
      editor = blocked_review_editor(:default)

      assert [
               %{label: "Reject", key: "SPC a d"},
               %{label: "Keep", key: "SPC a y"}
             ] = Data.notice_actions(editor_state(editor))

      send_keys_sync(editor, unquote(key))
      assert buffer_content(editor) == unquote(expected)
      assert :empty = Buffer.prepare_review(editor.buffer, :latest)
    end
  end

  for {binding, expected_keys, decision, expected_content} <- [
        {:rebound, ["", "SPC a y"], "reject_blocking_change", "hello world"},
        {:unbound, ["SPC a d", ""], "keep_blocking_change", "hello there"},
        {:cua, ["", ""], "reject_blocking_change", "hello world"}
      ] do
    test "blocked Review hides invalid hints but retains exact pointer decisions (#{binding})" do
      editor = blocked_review_editor(unquote(binding))
      state = editor_state(editor)
      [reject, keep] = Data.notice_actions(state)
      assert [reject.key, keep.key] == unquote(expected_keys)
      assert [reject.label, keep.label] == ["Reject", "Keep"]
      id = state.shell_runtime.state.notice.id
      assert reject.id == "notice_action:#{id}:reject_blocking_change"
      assert keep.id == "notice_action:#{id}:keep_blocking_change"

      send_gui_action(editor, {:execute_command, "notice_action:#{id}:" <> unquote(decision)})
      assert buffer_content(editor) == unquote(expected_content)
      assert :empty = Buffer.prepare_review(editor.buffer, :latest)
    end
  end

  test "a keyless captured Review pointer cannot decide a newer buffer revision" do
    editor = blocked_review_editor(:rebound)
    [reject, _keep] = Data.notice_actions(editor_state(editor))
    assert reject.key == ""

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               editor.buffer,
               Buffer.version(editor.buffer),
               {0, 11},
               0,
               "!",
               EditSource.user()
             )

    send_gui_action(editor, {:execute_command, reject.id})
    assert buffer_content(editor) == "hello there!"
    assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
    assert NoticeWorkflow.message(editor_state(editor)) =~ "Try undo again"
  end

  for {route, expected, message} <- [
        {:raw_tab, "hello world", "Rejected the blocking Minga change"},
        {:raw_scroll, "hello there", "Kept the blocking Minga change"},
        {:pointer, "hello world", "Rejected the blocking Minga change"},
        {:details, "hello there", "Kept the blocking Minga change"}
      ] do
    test "inspected blocked Review applies its exact original decision (#{route})" do
      editor = blocked_review_editor(:default)
      [reject, keep] = Data.notice_actions(editor_state(editor))
      assert [reject.key, keep.key] == ["SPC a d", "SPC a y"]

      inspect_blocked_review(editor, reject.id, unquote(route))

      assert {[
                %{label: "Reject", annotation: "SPC a d"},
                %{label: "Keep", annotation: "SPC a y"}
              ], _} =
               MingaEditor.UI.Picker.visible_items(picker_state(editor))

      choose_blocked_decision(editor, unquote(route))

      assert buffer_content(editor) == unquote(expected)
      assert NoticeWorkflow.message(editor_state(editor)) == unquote(message)
      assert :empty = Buffer.prepare_review(editor.buffer, :latest)
    end
  end

  defp inspect_blocked_review(editor, action_id, :details) do
    send_gui_action(editor, {:execute_command, "notice_details:" <> action_id})
    send_key_sync(editor, 9)
  end

  defp inspect_blocked_review(editor, action_id, route) do
    popup = open_blocked_inspection(editor, action_id)

    case route do
      :pointer ->
        send_gui_action(editor, {:hover_open_action, popup.offer_id, {:link, 2}})

      :raw_tab ->
        send_key_sync(editor, 9)
        send_resize(editor, 80, 24)
        send_key_sync(editor, 13)

      :raw_scroll ->
        send_key_sync(editor, ?j)
        send_key_sync(editor, ?k)
        send_key_sync(editor, 9)
        send_key_sync(editor, 13)
    end
  end

  defp choose_blocked_decision(editor, :pointer) do
    {:picker, %{picker_ui: %{activation_offer: offer}}} =
      editor_state(editor).shell_runtime.state.modal

    {id, _, _} =
      Enum.find(MingaEditor.State.Picker.ActivationOffer.offered_items(offer), fn {_, _, item} ->
        item.label == "Reject"
      end)

    send_gui_action(editor, {:picker_item_activate, offer.generation, id})
  end

  defp choose_blocked_decision(editor, route) do
    if route in [:raw_scroll, :details], do: send_key_sync(editor, 0xF701)
    send_key_sync(editor, 13)
  end

  for stage <- [:inspector, :picker] do
    test "a revision change after opening the #{stage} cannot decide a newer blocker" do
      editor = blocked_review_editor(:default)
      [reject, _keep] = Data.notice_actions(editor_state(editor))
      open_blocked_inspection(editor, reject.id)
      send_key_sync(editor, 9)
      if unquote(stage) == :picker, do: send_key_sync(editor, 13)

      assert {:ok, _} =
               Buffer.replace_byte_range_if_version(
                 editor.buffer,
                 Buffer.version(editor.buffer),
                 {0, 11},
                 0,
                 "!",
                 EditSource.user()
               )

      send_key_sync(editor, 13)
      if unquote(stage) == :inspector, do: send_key_sync(editor, 13)
      assert buffer_content(editor) == "hello there!"
      assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
    end
  end

  for key <- [27, ?q, ?h, 32] do
    test "leaving the blocked inspector with #{key} retires its captured decision" do
      editor = blocked_review_editor(:default)
      [reject, _keep] = Data.notice_actions(editor_state(editor))
      popup = open_blocked_inspection(editor, reject.id)
      send_key_sync(editor, 9)
      send_key_sync(editor, unquote(key))
      send_gui_action(editor, {:hover_open_action, popup.offer_id, {:link, 2}})
      refute picker_state(editor)
      assert buffer_content(editor) == "hello there"
      assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
    end
  end

  test "cancelling the blocked picker cannot leave its original shortcut offer active" do
    editor = blocked_review_editor(:default)
    [reject, _keep] = Data.notice_actions(editor_state(editor))
    open_blocked_inspection(editor, reject.id)
    send_key_sync(editor, 9)
    send_key_sync(editor, 13)
    send_key_sync(editor, 27)
    send_gui_action(editor, {:execute_command, "reject_blocking_change"})
    assert buffer_content(editor) == "hello there"
    assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
  end

  test "a new blocked notice cannot be decided by the previous notice's admitted picker" do
    editor = blocked_review_editor(:default)
    [reject, _keep] = Data.notice_actions(editor_state(editor))
    open_blocked_inspection(editor, reject.id)
    send_key_sync(editor, 9)
    send_key_sync(editor, 13)

    :sys.replace_state(editor.editor, fn state ->
      MingaEditor.Shell.Traditional.BlockedReviewWorkflow.move_history(
        state,
        editor.buffer,
        :undo
      )
    end)

    [new_reject, _keep] = Data.notice_actions(editor_state(editor))
    refute new_reject.id == reject.id
    send_key_sync(editor, 13)
    assert buffer_content(editor) == "hello there"
    assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
  end

  test "switching to a second pane cannot activate the first pane's blocked inspector" do
    editor = blocked_review_editor(:default)
    [reject, _keep] = Data.notice_actions(editor_state(editor))
    popup = open_blocked_inspection(editor, reject.id)
    send_resize(editor, 80, 24)
    source = active_window_id(editor)
    send_gui_action(editor, {:execute_command, "split_vertical"})
    assert window_count(editor) == 2
    send_gui_action(editor, {:execute_command, "window_right"})
    refute active_window_id(editor) == source
    send_gui_action(editor, {:hover_open_action, popup.offer_id, {:link, 2}})
    refute picker_state(editor)
    assert buffer_content(editor) == "hello there"
    assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(editor.buffer, :latest)
  end

  defp open_blocked_inspection(editor, action_id) do
    send_resize(editor, 20, 24)
    send_gui_action(editor, {:execute_command, "inspect_modeline_notice:" <> action_id})
    popup = editor_state(editor).shell_runtime.state.hover_popup
    assert {:modeline, {:notice, _}} = MingaEditor.HoverPopup.link_at(popup, 2)
    popup
  end

  defp blocked_review_editor(binding) do
    keymap = start_supervised!({Active, name: nil})
    options = start_supervised!({Minga.Config.Options, name: nil})

    case binding do
      :rebound ->
        :ok = Active.bind(keymap, :normal, "SPC a d", :command_palette, "Execute command")
        :ok = Active.bind(keymap, :normal, "SPC z d", :reject_minga_change, "Reject")

      :unbound ->
        :ok = Active.unbind(keymap, :normal, "SPC a y")

      :cua ->
        {:ok, _} = Minga.Config.Options.set(options, :space_leader, :off)

      :default ->
        :ok
    end

    editor =
      start_editor("",
        editing_model: if(binding == :cua, do: :cua, else: :vim),
        options_server: options,
        rendering: :enabled,
        width: 80,
        height: 24
      )

    :sys.replace_state(editor.editor, fn state ->
      %{state | interaction: %{state.interaction | keymap_server: keymap}}
    end)

    assert :ok = Buffer.insert_text(editor.buffer, "hello world")

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               editor.buffer,
               Buffer.version(editor.buffer),
               {0, 6},
               5,
               "there",
               EditSource.minga("t", "s1")
             )

    send_keys_sync(editor, if(binding == :cua, do: "<C-z>", else: "u"))
    assert buffer_content(editor) == "hello there"
    assert NoticeWorkflow.message(editor_state(editor)) == "Undo blocked: Minga t/s1"
    editor
  end

  for route <- [:pointer, :details, :combined] do
    @tag :tmp_dir
    test "restored actions stay ordered without CUA leader hints (#{route})", %{tmp_dir: dir} do
      root = Path.join(dir, "project")
      File.mkdir_p!(root)
      File.write!(Path.join(root, "mix.exs"), "defmodule NoticeFixture.MixProject do\nend\n")
      file = Path.join(root, "project_search.txt")
      File.write!(file, "fixture\n")
      sessions = Path.join(dir, "sessions")

      snapshot = %Minga.Session.Snapshot{
        version: 2,
        project_root: root,
        active_file: file,
        buffers: [%Minga.Session.BufferEntry{file: file}],
        layout: {:pane, %Minga.Session.Pane{file: file}},
        active_pane: 0
      }

      :ok = Minga.Session.save(snapshot, session_dir: sessions, project_root: root)
      options = start_supervised!({Minga.Config.Options, name: nil})
      {:ok, _} = Minga.Config.Options.set(options, :space_leader, :off)

      editor =
        start_editor("",
          empty: true,
          project_root: root,
          session_dir: sessions,
          editing_model: :cua,
          options_server: options,
          rendering: :enabled,
          width: 80,
          height: 24
        )

      state = wait_until(editor, &match?([_], &1.workspace.buffers.list), max_attempts: 100)

      assert [
               %{id: fresh, key: "", label: "start fresh"},
               %{key: "", label: "project home"}
             ] = MingaEditor.StatusBar.Data.notice_actions(state)

      case unquote(route) do
        :pointer ->
          send_gui_action(editor, {:execute_command, fresh})

        :combined ->
          send_gui_action(editor, {:execute_command, "inspect_modeline_notice:" <> fresh})
          popup = editor_state(editor).shell_runtime.state.hover_popup
          send_gui_action(editor, {:hover_open_action, popup.offer_id, {:link, 2}})

          assert {[
                    %{label: "start fresh", annotation: ""},
                    %{label: "project home", annotation: ""}
                  ], 0} =
                   MingaEditor.UI.Picker.visible_items(picker_state(editor))

          send_keys_sync(editor, "<CR>")

        :details ->
          send_gui_action(editor, {:execute_command, "notice_details:" <> fresh})

          assert {[
                    %{label: "start fresh", annotation: ""},
                    %{label: "project home", annotation: ""}
                  ], 0} = MingaEditor.UI.Picker.visible_items(picker_state(editor))

          send_keys_sync(editor, "<CR>")
      end

      assert MingaEditor.Handlers.BufferRegistry.buffer_inventory(editor_state(editor)) == []
    end
  end
end
