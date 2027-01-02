defmodule MingaEditor.Journeys.ComposerImageDropTest do
  @moduledoc """
  Files dropped on the conversation attach as numbered markers. The capsule can be opened, removed and selected with pointer input (#5297).
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import MingaAgent.ArtifactRuntimeCase, only: [start_session_manager: 0]

  alias Minga.Config.Options
  alias Minga.Events.LogMessageEvent
  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias MingaAgent.DraftImages
  alias MingaEditor.Agent.ImageOpen
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.PromptInput
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.View.PromptFrame
  alias MingaEditor.Agent.View.PromptProjection
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.Renderer.TextPresentations
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Render

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "pixels">>
  @drop_result Opcodes.gui_drop_result()

  setup %{tmp_dir: dir} = tags do
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    opts = [
      file_path: path,
      project_root: dir,
      shell: :traditional,
      capabilities: @capabilities,
      options_server: options,
      rendering: if(Map.get(tags, :rendered, false), do: :enabled, else: :disabled),
      record_packets: true,
      agent_provider_module: Minga.Test.SessionSlowMockProvider,
      agent_session_manager: start_session_manager(),
      agent_arrival_budget_ms: 4_000
    ]

    ctx = start_editor("A file beside the conversation", opts)
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)
    send_keys_sync(ctx, "<SPC>av")
    await_session(ctx)
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)

    %{editor_ctx: ctx, dir: dir}
  end

  describe "dropping files" do
    test "refusing an invalid image while browsing history preserves the draft and its caret",
         %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "Unsent draft")
      send_key_sync(ctx, 0xF702, 0)
      send_key_sync(ctx, 0xF702, 0)

      Call.replace_state(ctx.editor, fn state ->
        Workflow.install_agent_ui(
          state,
          UIState.remember_prompt(state.workspace.agent_ui, "Earlier prompt")
        )
      end)

      send_key_sync(ctx, 0xF700, 0)
      assert prompt(ctx) == "Earlier prompt"
      invalid = Path.join(dir, "invalid.png")
      File.write!(invalid, "not an image")

      drop(ctx, 40, :transcript, [invalid])

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({40, :refused, _}, &1))
      end)

      assert prompt(ctx) == "Earlier prompt"
      send_key_sync(ctx, 0xF701, 0)
      assert prompt(ctx) == "Unsent draft"
      assert prompt_cursor(ctx) == {0, 10}
    end

    @tag :rendered
    test "on the composer, the images land at the drop point in drop order as one undo step", %{
      editor_ctx: ctx,
      dir: dir
    } do
      send_keys_sync(ctx, "hello world")
      before = focus(ctx)
      model = install_composer_reader(ctx, 41)
      first = write_png(dir, "first.png")
      second = write_png(dir, "second.png")

      drop(ctx, 1, composer_position(model, "hello world", 5), [first, second])
      await_markers(ctx, 2)

      [one, two] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))

      assert prompt(ctx) ==
               "hello" <> DraftImages.marker(one) <> DraftImages.marker(two) <> " world"

      assert {:ok, %{number: 1, name: ^first}} = DraftImages.fetch(draft_images(ctx), one)
      assert {:ok, %{number: 2, name: ^second}} = DraftImages.fetch(draft_images(ctx), two)
      assert focus(ctx) == before
      assert drop_results(ctx) == [{1, :attached, "Attached 2 images"}]
      assert_logged(:info, "Attached #{first} as Image 1 · PNG · 14 bytes")
      assert_logged(:info, "Attached #{second} as Image 2 · PNG · 14 bytes")

      send_keys_sync(ctx, "<Esc>u")
      assert prompt(ctx) == "hello world"
    end

    test "on the transcript, a screenshot larger than the 64 KB append limit attaches", %{
      editor_ctx: ctx,
      dir: dir
    } do
      shot = write_png(dir, "Screenshot 2026-12-20 at 14.34.32.png", :binary.copy(<<1>>, 150_000))

      drop(ctx, 11, :transcript, [shot])
      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == DraftImages.marker(id) <> " "

      assert drop_results(ctx) == [
               {11, :attached, "Attached Screenshot 2026-12-20 at 14.34.32.png as Image 1"}
             ]

      assert_logged(:info, "Attached #{shot} as Image 1 · PNG · 146 KB")
    end

    test "on the transcript, the images go at the composer's cursor, focus the composer, and enter Insert mode from Vim Normal mode",
         %{
           editor_ctx: ctx,
           dir: dir
         } do
      send_keys_sync(ctx, "ab<Esc>")
      before = focus(ctx)
      assert before.mode == :normal
      shot = write_png(dir, "shot.png")

      drop(ctx, 2, :transcript, [shot])
      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "a" <> DraftImages.marker(id) <> " b"
      assert focus(ctx) == %{before | mode: :insert, input_focused: true, scope: :agent}
      assert drop_results(ctx) == [{2, :attached, "Attached shot.png as Image 1"}]
      assert minibuffer(ctx) =~ "Attached shot.png as Image 1"
    end

    test "on an empty draft with an unfocused composer in Vim Normal mode, focuses, enters Insert mode, adds one space, and lets typing continue",
         %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)
      assert focus(ctx).mode == :normal
      refute focus(ctx).input_focused
      shot = write_png(dir, "empty.png")

      drop(ctx, 12, :transcript, [shot])
      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == DraftImages.marker(id) <> " "
      assert prompt_cursor(ctx) == {0, byte_size(DraftImages.marker(id)) + 1}
      assert focus(ctx).mode == :insert
      assert focus(ctx).input_focused
      assert focus(ctx).scope == :agent

      send_keys_sync(ctx, "caption")
      assert prompt(ctx) == DraftImages.marker(id) <> " caption"
    end

    test "multi-image drop at the end of a draft adds one space after the last capsule, puts the caret after it, and enters Insert mode",
         %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "see<Esc>")
      model = install_composer_reader(ctx, 51)
      first = write_png(dir, "one.png")
      second = write_png(dir, "two.png")

      drop(ctx, 13, composer_position(model, "see", 3), [first, second])
      await_markers(ctx, 2)

      [one, two] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      expected = "see" <> DraftImages.marker(one) <> DraftImages.marker(two) <> " "
      assert prompt(ctx) == expected
      assert prompt_cursor(ctx) == {0, byte_size(expected)}
      assert focus(ctx).mode == :insert
      assert focus(ctx).input_focused

      send_keys_sync(ctx, "these")
      assert prompt(ctx) == expected <> "these"
    end

    test "inline spacing reuses spaces, separates word text, and omits spaces before punctuation or line breaks",
         %{editor_ctx: ctx, dir: dir} do
      shot = write_png(dir, "inline.png")

      # Before adjacent word text: adds a separator space and places caret after it.
      send_keys_sync(ctx, "hello world<Esc>")
      model = install_composer_reader(ctx, 52)
      drop(ctx, 14, composer_position(model, "hello world", 2), [shot])
      await_markers(ctx, 1)
      [m1] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "he" <> DraftImages.marker(m1) <> " llo world"
      assert prompt_cursor(ctx) == {0, 2 + byte_size(DraftImages.marker(m1)) + 1}

      # Before existing punctuation: inserts no space.
      set_prompt_content(ctx, "hello, world")
      model = install_composer_reader(ctx, 53)
      drop(ctx, 15, composer_position(model, "hello, world", 5), [shot])
      await_markers(ctx, 1)
      [m2] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(m2) <> ", world"
      assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(m2))}

      # Before a line break: inserts no trailing space.
      set_prompt_content(ctx, "first\nsecond")
      model = install_composer_reader(ctx, 54)
      drop(ctx, 16, composer_position(model, "first", 5), [shot])
      await_markers(ctx, 1)
      [m3] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "first" <> DraftImages.marker(m3) <> "\nsecond"
      assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(m3))}

      # Before an existing space: reuses it instead of duplicating.
      set_prompt_content(ctx, "hello world")
      model = install_composer_reader(ctx, 55)
      drop(ctx, 17, composer_position(model, "hello world", 5), [shot])
      await_markers(ctx, 1)
      [m4] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(m4) <> " world"
      assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(m4))}

      # Before dashes (em dash, en dash, hyphen): inserts no space.
      for {text, id, pres_id} <- [
            {"hello—world", 101, 56},
            {"hello–world", 102, 57},
            {"hello-world", 103, 58}
          ] do
        set_prompt_content(ctx, text)
        model = install_composer_reader(ctx, pres_id)
        drop(ctx, id, composer_position(model, text, 5), [shot])
        await_markers(ctx, 1)
        [marker_id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
        suffix = binary_part(text, 5, byte_size(text) - 5)
        assert prompt(ctx) == "hello" <> DraftImages.marker(marker_id) <> suffix
        assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(marker_id))}
      end

      # Before closing bracket punctuation: inserts no space.
      set_prompt_content(ctx, "hello) world")
      model = install_composer_reader(ctx, 59)
      drop(ctx, 104, composer_position(model, "hello) world", 5), [shot])
      await_markers(ctx, 1)
      [m_paren] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(m_paren) <> ") world"
      assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(m_paren))}

      # Before an @mention: keeps a separator space.
      set_prompt_content(ctx, "hello@file.ex")
      model = install_composer_reader(ctx, 60)
      drop(ctx, 105, composer_position(model, "hello@file.ex", 5), [shot])
      await_markers(ctx, 1)
      [m_mention] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(m_mention) <> " @file.ex"
      assert prompt_cursor(ctx) == {0, 5 + byte_size(DraftImages.marker(m_mention)) + 1}
    end

    test "rejected drop leaves Vim mode and focus unchanged", %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)
      before = focus(ctx)
      assert before.mode == :normal
      refute before.input_focused
      binary = Path.join(dir, "archive.bin")
      File.write!(binary, <<1, 2, 0, 3, 4>>)

      drop(ctx, 18, :transcript, [binary])

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({18, :refused, _}, &1))
      end)

      assert focus(ctx) == before
      assert DraftImages.empty?(draft_images(ctx))
      assert editor_state(ctx).workspace.agent_ui.draft_save.attachments == []
    end

    test "read-only peek conversation refuses drop and leaves mode and focus unchanged", %{
      editor_ctx: ctx,
      dir: dir
    } do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)

      Call.replace_state(ctx.editor, fn state ->
        id = MingaEditor.State.Conversations.focused_id(state)
        other_root = Path.join(dir, "other-project")

        MingaEditor.State.Conversations.update(state, id, fn conv ->
          conv
          |> MingaEditor.State.Conversation.in_project(other_root)
          |> MingaEditor.State.Conversation.set_read_only_peek("other-project")
        end)
      end)

      before = focus(ctx)
      assert before.mode == :normal
      refute before.input_focused
      shot = write_png(dir, "peek.png")

      drop(ctx, 19, :transcript, [shot])

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({19, :refused, _}, &1))
      end)

      assert focus(ctx) == before
      assert prompt(ctx) == ""
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "read-only prompt buffer refuses drop and leaves mode and focus unchanged", %{
      editor_ctx: ctx,
      dir: dir
    } do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)
      buf = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
      :ok = Minga.Buffer.set_read_only(buf, true)
      before = focus(ctx)
      shot = write_png(dir, "readonly.png")

      drop(ctx, 20, :transcript, [shot])

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({20, :refused, _}, &1))
      end)

      assert focus(ctx) == before
      assert prompt(ctx) == ""
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "in CUA mode, a successful drop leaves focus and editing mode unchanged", %{
      editor_ctx: ctx,
      dir: dir
    } do
      Call.replace_state(ctx.editor, fn state ->
        state
        |> MingaEditor.State.set_editing_model(:cua)
        |> then(
          &%{&1 | workspace: MingaEditor.Session.State.transition_mode(&1.workspace, :normal)}
        )
      end)

      unfocus_composer(ctx)
      before = focus(ctx)
      assert editor_state(ctx).interaction.editing_model == :cua
      assert before.mode == :normal
      refute before.input_focused
      shot = write_png(dir, "cua.png")

      drop(ctx, 28, :transcript, [shot])
      await_markers(ctx, 1)

      assert focus(ctx) == before
    end

    test "when a sibling editor split is active in Vim Normal mode, a successful drop focuses the chat composer and enters Insert mode",
         %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)
      agent_window = editor_state(ctx).workspace.windows.active
      send_keys_sync(ctx, "<SPC>wv<SPC>bn")
      sibling_window = editor_state(ctx).workspace.windows.active
      assert sibling_window != agent_window
      assert focus(ctx).mode == :normal
      shot = write_png(dir, "split.png")

      drop(ctx, 29, :transcript, [shot])
      await_markers(ctx, 1)

      after_drop = focus(ctx)
      assert after_drop.window == agent_window
      assert after_drop.scope == :agent
      assert after_drop.input_focused
      assert after_drop.mode == :insert
    end

    test "an inactive conversation finishing an attach leaves the active conversation's focus and mode unchanged",
         %{editor_ctx: ctx, dir: dir} do
      origin_id = MingaEditor.State.Conversations.focused_id(editor_state(ctx))
      shot = write_png(dir, "inactive.png")
      {:ok, image} = MingaAgent.ImageInput.read(shot)

      origin_buf = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
      :ok = Minga.Buffer.set_local_mark_at(origin_buf, "image-attach:inactive", {0, 0})

      # Switch to a new conversation in Normal mode with an unfocused composer.
      send_keys_sync(ctx, "<Esc>")
      send_keys_async(ctx, "<SPC>an")

      wait_until(
        ctx,
        fn state ->
          MingaEditor.State.Conversations.focused_id(state) not in [nil, origin_id]
        end,
        message: "expected SPC a n to switch to a new conversation"
      )

      await_session(ctx)
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)
      before = focus(ctx)
      assert before.mode == :normal
      refute before.input_focused

      attempt = %{
        owner: origin_id,
        buffer: origin_buf,
        mark: "image-attach:inactive",
        text: "",
        paths: [shot],
        mode: :normal,
        drop: %{id: 30, skipped: [], source: :files}
      }

      send(ctx.editor, {:composer_images_read, attempt, [{shot, {:ok, image}}]})

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({30, :attached, _}, &1))
      end)

      assert focus(ctx) == before
    end

    test "when an exclusive modal is open as an attach settles, focus and mode stay untouched", %{
      editor_ctx: ctx,
      dir: dir
    } do
      send_keys_sync(ctx, "<Esc>")
      unfocus_composer(ctx)

      Call.replace_state(ctx.editor, fn state ->
        MingaEditor.Shell.Traditional.ActMenuWorkflow.open_target(
          state,
          {:inline_object, 1, "Image 1"}
        )
      end)

      assert MingaEditor.FocusOwner.exclusive_modal(editor_state(ctx)) == :act_menu
      before = focus(ctx)
      assert before.mode == :normal
      refute before.input_focused

      shot = write_png(dir, "modal.png")

      Call.replace_state(ctx.editor, fn state ->
        outcome =
          {:images_attached,
           [
             %{
               object_id: 1,
               number: 1,
               path: shot,
               media_type: "image/png",
               byte_size: byte_size(@png)
             }
           ], %{id: 31, skipped: [], source: :files}}

        MingaEditor.Agent.ImageAttach.focus_after_drop(state, outcome)
      end)

      assert focus(ctx) == before
    end

    test "removing the only attached image from an empty composer autosaves without crashing", %{
      editor_ctx: ctx,
      dir: dir
    } do
      shot = write_png(dir, "only.png")
      drop(ctx, 9, :transcript, [shot])
      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      marker = DraftImages.marker(id)
      action(ctx, id, :remove)

      # Remove the trailing space left after the marker so the composer text is completely empty.
      if prompt(ctx) == " " do
        send_keys_sync(ctx, "<Esc>x")
      end

      assert prompt(ctx) == ""
      refute DraftImages.empty?(draft_images(ctx))

      empty_marker =
        Minga.Buffer.inspection_marker(editor_state(ctx).workspace.agent_ui.panel.prompt_buffer)

      wait_until(
        ctx,
        fn state ->
          case state.workspace.agent_ui.draft_save do
            %{request: {:ready, _, ^empty_marker}} -> true
            %{request: {:saving, _, _, _, ^empty_marker}} -> true
            %{request: {:ready, _, _}, timer: timer} when is_reference(timer) -> true
            _ -> false
          end
        end,
        message: "expected clearing the composer to schedule or complete a draft save"
      )

      state = editor_state(ctx)

      case state.workspace.agent_ui.draft_save do
        %{request: {:ready, _, ^empty_marker}} ->
          :ok

        %{timer: token} when is_reference(token) ->
          owner = MingaEditor.State.Conversations.focused_id(state)
          send(ctx.editor, {:composer_draft_due, owner, token})

        _already_saving ->
          :ok
      end

      wait_until(
        ctx,
        fn state ->
          match?(
            %{request: {:ready, _, ^empty_marker}},
            state.workspace.agent_ui.draft_save
          )
        end,
        message: "expected the empty-text draft with retained images to finish saving"
      )

      assert Process.alive?(ctx.editor)
      assert prompt(ctx) == ""
      refute DraftImages.empty?(draft_images(ctx))

      send_keys_sync(ctx, "uu")
      assert String.contains?(prompt(ctx), marker)
      assert DraftImages.live_ids(draft_images(ctx), prompt(ctx)) == [id]
    end
  end

  test "a missing image path pastes into the recalled text as an edit",
       %{editor_ctx: ctx, dir: dir} do
    send_keys_sync(ctx, "Unsent draft")

    Call.replace_state(ctx.editor, fn state ->
      Workflow.install_agent_ui(
        state,
        UIState.remember_prompt(state.workspace.agent_ui, "Earlier prompt")
      )
    end)

    send_key_sync(ctx, 0xF700, 0)
    send_key_sync(ctx, 0xF703, 0)
    assert prompt(ctx) == "Earlier prompt"

    missing = Path.join(dir, "missing.png")
    send(ctx.editor, {:minga_input, {:paste_event, missing}})
    expected = "E" <> missing <> "arlier prompt"

    wait_until(ctx, fn
      %{workspace: %{agent_ui: %{panel: %{history_preview: nil}} = ui}} ->
        PromptBuffer.draft_input_text(ui) == expected

      _browsing ->
        false
    end)

    send_key_sync(ctx, 0xF701, 0)
    assert prompt(ctx) == expected
    assert prompt_cursor(ctx) == {0, 1 + byte_size(missing)}
    assert DraftImages.empty?(draft_images(ctx))
  end

  test "pasting an existing image during recall attaches it to the draft at its caret",
       %{editor_ctx: ctx, dir: dir} do
    send_keys_sync(ctx, "Unsent draft")
    send_key_sync(ctx, 0xF702, 0)

    Call.replace_state(ctx.editor, fn state ->
      Workflow.install_agent_ui(
        state,
        UIState.remember_prompt(state.workspace.agent_ui, "Earlier prompt")
      )
    end)

    send_key_sync(ctx, 0xF700, 0)
    path = write_png(dir, "existing.png")
    send(ctx.editor, {:minga_input, {:paste_event, path}})

    wait_until(ctx, fn state ->
      not DraftImages.empty?(state.workspace.agent_ui.panel.draft_images)
    end)

    assert prompt(ctx) == "Earlier prompt"
    send_key_sync(ctx, 0xF701, 0)
    [image_id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
    assert prompt(ctx) == "Unsent draf" <> DraftImages.marker(image_id) <> " t"
  end

  describe "dropping raw image data" do
    @tag :rendered
    test "on the composer with a source app, attaches at the drop point and logs provenance", %{
      editor_ctx: ctx
    } do
      send_keys_sync(ctx, "hello world")
      before = focus(ctx)
      model = install_composer_reader(ctx, 42)

      drop_data(ctx, 21, composer_position(model, "hello world", 5), %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "Firefox",
        data: @png
      })

      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(id) <> " world"
      assert {:ok, %{number: 1, name: "image.png"}} = DraftImages.fetch(draft_images(ctx), id)
      assert focus(ctx) == before
      assert drop_results(ctx) == [{21, :attached, "Attached image.png as Image 1"}]
      assert_logged(:info, "Attached image.png from Firefox as Image 1 · PNG · 14 bytes")

      send_keys_sync(ctx, "<Esc>u")
      assert prompt(ctx) == "hello world"
    end

    test "on the transcript without a source app, names dropped image data in Messages, focuses the composer, and enters Insert mode",
         %{
           editor_ctx: ctx
         } do
      send_keys_sync(ctx, "ab<Esc>")
      before = focus(ctx)
      assert before.mode == :normal

      drop_data(ctx, 22, :transcript, %{
        media_type: "",
        suggested_name: "diagram.png",
        source_label: "",
        data: @png
      })

      await_markers(ctx, 1)

      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "a" <> DraftImages.marker(id) <> " b"
      assert {:ok, %{number: 1, name: "diagram.png"}} = DraftImages.fetch(draft_images(ctx), id)
      assert focus(ctx) == %{before | mode: :insert, input_focused: true, scope: :agent}
      assert drop_results(ctx) == [{22, :attached, "Attached diagram.png as Image 1"}]

      assert_logged(
        :info,
        "Attached diagram.png (dropped image data) as Image 1 · PNG · 14 bytes"
      )

      assert minibuffer(ctx) =~ "Attached diagram.png as Image 1"
    end

    test "refuses raw image data over 25 MB with provenance in Messages", %{editor_ctx: ctx} do
      oversized_26 = @png <> :binary.copy(<<0>>, round(26.2 * 1024 * 1024) - byte_size(@png))

      drop_data(ctx, 23, :transcript, %{
        media_type: "image/png",
        suggested_name: "big.png",
        source_label: "Firefox",
        data: oversized_26
      })

      assert_logged(:warning, "Not attached: big.png from Firefox is 26.2 MB, the limit is 25 MB")

      wait_until(ctx, fn _state ->
        {23, :refused, "Not attached: big.png is 26.2 MB, the limit is 25 MB"} in drop_results(
          ctx
        )
      end)

      assert DraftImages.empty?(draft_images(ctx))
      assert minibuffer(ctx) == "Not attached: big.png is 26.2 MB, the limit is 25 MB"

      just_over =
        @png <> :binary.copy(<<0>>, MingaAgent.ImageInput.max_raw_bytes() - byte_size(@png) + 1)

      drop_data(ctx, 24, :transcript, %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "",
        data: just_over
      })

      assert_logged(
        :warning,
        "Not attached: image.png (dropped image data) is 25.1 MB, the limit is 25 MB"
      )

      wait_until(ctx, fn _state ->
        {24, :refused, "Not attached: image.png is 25.1 MB, the limit is 25 MB"} in drop_results(
          ctx
        )
      end)

      assert DraftImages.empty?(draft_images(ctx))
    end

    test "native raw image drop and path paste of a >5 MB Retina PNG downscale locally via minga-prepare-image and log provenance",
         %{editor_ctx: ctx, dir: dir} do
      retina_bytes = retina_noisy_png(1600, 1200)
      assert byte_size(retina_bytes) > 5 * 1024 * 1024

      drop_data(ctx, 99, :transcript, %{
        media_type: "image/png",
        suggested_name: "retina-drop.png",
        source_label: "Preview",
        data: retina_bytes
      })

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({99, :attached, _}, &1))
      end)

      drop_line = assert_logged(:info, "Attached retina-drop.png from Preview as Image 1")
      assert drop_line =~ "(resized from 1600×1200,"

      [stored] = Map.values(draft_images(ctx).images)
      assert stored.byte_size <= MingaAgent.ImageInput.max_bytes()

      shot = Path.join(dir, "retina-paste.png")
      File.write!(shot, retina_bytes)
      send(ctx.editor, {:minga_input, {:paste_event, shot}})
      await_markers(ctx, 2)

      paste_line = assert_logged(:info, "Attached #{shot} as Image 2")
      assert paste_line =~ "(resized from 1600×1200,"
    end

    test "typing in the draft while a native raw screenshot prepares still attaches at the original mark",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "hello")
      model = install_composer_reader(ctx, 1)
      target = composer_position(model, "hello", 2)

      drop_ref = make_ref()

      drop_data(ctx, 101, target, %{
        ref: drop_ref,
        display_name: "retina-in-flight.png",
        suggested_name: "retina-in-flight.png",
        media_type: "image/png",
        source_label: "Preview",
        pending: true
      })

      # Type at the cursor and advance presentation_id while preparation is still in flight.
      send_keys_sync(ctx, " world")
      _ = install_composer_reader(ctx, 2)

      retina_bytes = retina_noisy_png(1600, 1200)

      prepared_payload =
        MingaAgent.ImageInput.prepare_raw(%{
          media_type: "image/png",
          suggested_name: "retina-in-flight.png",
          source_label: "Preview",
          data: retina_bytes
        })

      send(ctx.editor, {:drop_image_prepared, drop_ref, prepared_payload})

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({101, :attached, _}, &1))
      end)

      assert_logged(:info, "Attached retina-in-flight.png from Preview as Image 1")
      text = prompt(ctx)
      assert [oid] = MingaAgent.DraftImages.live_ids(draft_images(ctx), text)
      assert text == "he" <> MingaAgent.DraftImages.marker(oid) <> " llo world"
    end

    test "refuses unsupported magic bytes with and without source_label", %{editor_ctx: ctx} do
      drop_data(ctx, 25, :transcript, %{
        media_type: "image/bmp",
        suggested_name: "notes.bmp",
        source_label: "Firefox",
        data: "BM...."
      })

      assert_logged(
        :warning,
        "Not attached: notes.bmp from Firefox isn't a PNG, JPEG, GIF or WebP image"
      )

      wait_until(ctx, fn _state ->
        {25, :refused, "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"} in drop_results(
          ctx
        )
      end)

      drop_data(ctx, 26, :transcript, %{
        media_type: "image/bmp",
        suggested_name: "notes.bmp",
        source_label: "",
        data: "BM...."
      })

      assert_logged(
        :warning,
        "Not attached: notes.bmp (dropped image data) isn't a PNG, JPEG, GIF or WebP image"
      )

      wait_until(ctx, fn _state ->
        {26, :refused, "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"} in drop_results(
          ctx
        )
      end)

      assert DraftImages.empty?(draft_images(ctx))
    end

    test "refuses raw image data dropped onto a non-composer editor pane", %{editor_ctx: ctx} do
      before_buffers = editor_state(ctx).workspace.buffers.list

      pane_target =
        {:text, %{window_id: 1, presentation_id: 1, row_index: 0, row_id: 1, utf16_offset: 0}}

      drop_data(ctx, 27, pane_target, %{
        media_type: "image/png",
        suggested_name: "shot.png",
        source_label: "Firefox",
        data: @png
      })

      assert_logged(
        :warning,
        "Not attached: shot.png from Firefox, because dropped image data can only be attached to an agent conversation"
      )

      assert drop_results(ctx) == [
               {27, :refused,
                "Not attached: shot.png, because dropped image data can only be attached to an agent conversation"}
             ]

      assert editor_state(ctx).workspace.buffers.list == before_buffers
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "attaches clipboard-sourced raw image data with clipboard provenance, preserving mode, draft, and undo",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "hello<Esc>")
      before = focus(ctx)
      assert before.mode == :normal
      model = install_composer_reader(ctx, 45)
      cursor_target = composer_position(model, "hello", 5)

      drop_data(ctx, 45, cursor_target, %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "clipboard",
        data: @png
      })

      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(id) <> " "
      assert focus(ctx) == before
      assert_logged(:info, "Attached image.png (clipboard image) as Image 1 · PNG · 14 bytes")

      send_keys_sync(ctx, "u")
      assert prompt(ctx) == "hello"
    end

    test "clipboard-sourced raw image pasted in Insert mode right after typing undoes cleanly without removing typed text",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "hello")
      before = focus(ctx)
      assert before.mode == :insert
      model = install_composer_reader(ctx, 46)
      cursor_target = composer_position(model, "hello", 5)

      drop_data(ctx, 46, cursor_target, %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "clipboard",
        data: @png
      })

      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "hello" <> DraftImages.marker(id) <> " "
      assert focus(ctx) == before

      send_keys_sync(ctx, "<Esc>u")
      assert prompt(ctx) == "hello"
    end

    test "refuses unsupported clipboard-sourced raw image data with clipboard provenance and preserves draft",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "keep draft")
      model = install_composer_reader(ctx, 47)
      cursor_target = composer_position(model, "keep draft", 10)

      drop_data(ctx, 47, cursor_target, %{
        media_type: "image/bmp",
        suggested_name: "clip.bmp",
        source_label: "clipboard",
        data: "BMnotanimage"
      })

      wait_until(ctx, fn _state ->
        {47, :refused, "Not attached: clip.bmp isn't a PNG, JPEG, GIF or WebP image"} in drop_results(
          ctx
        )
      end)

      assert_logged(
        :warning,
        "Not attached: clip.bmp (clipboard image) isn't a PNG, JPEG, GIF or WebP image"
      )

      assert prompt(ctx) == "keep draft"
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "Normal-mode mid-line paste_data with clipboard provenance pastes after cursor with paste trailing-space rule",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "ab,c<Esc>hh")
      before = focus(ctx)
      assert before.mode == :normal

      Call.replace_state(ctx.editor, fn state ->
        MingaEditor.Agent.ImageAttach.paste_data(state, %{
          media_type: "image/png",
          suggested_name: "",
          source_label: "clipboard",
          data: @png
        })
      end)

      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      assert prompt(ctx) == "ab" <> DraftImages.marker(id) <> " ,c"
      assert focus(ctx) == before
      assert_logged(:info, "Attached image.png (clipboard image) as Image 1 · PNG · 14 bytes")
      assert drop_results(ctx) == []

      send_keys_sync(ctx, "u")
      assert prompt(ctx) == "ab,c"
    end

    test "refuses clipboard-sourced drop_image_data when Agent Help is open over the focused composer",
         %{editor_ctx: ctx} do
      send_keys_sync(ctx, "keep draft")
      before = focus(ctx)
      assert before.input_focused
      model = install_composer_reader(ctx, 48)
      cursor_target = composer_position(model, "keep draft", 10)

      Call.replace_state(ctx.editor, fn state ->
        Workflow.install_agent_ui(state, UIState.toggle_help(state.workspace.agent_ui))
      end)

      assert MingaEditor.Input.AgentHelp.active?(editor_state(ctx))
      assert editor_state(ctx).workspace.agent_ui.panel.input_focused
      assert MingaEditor.FocusOwner.buffer_edit_target(editor_state(ctx)) == :none

      drop_data(ctx, 48, cursor_target, %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "clipboard",
        data: @png
      })

      wait_until(ctx, fn _state -> {48, :refused, ""} in drop_results(ctx) end)
      assert MingaEditor.Input.AgentHelp.active?(editor_state(ctx))
      assert prompt(ctx) == "keep draft"
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "refuses file and raw image drops carrying the previous conversation's composer presentation when the editor switches before the frontend receives the new frame",
         %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "hello<Esc>")
      origin_id = MingaEditor.State.Conversations.focused_id(editor_state(ctx))
      origin_buffer = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
      origin_model = install_composer_reader(ctx, 41)
      origin_cursor_target = composer_position(origin_model, "hello", 5)
      shot = write_png(dir, "switched.png")

      # Switch the editor to a new conversation without installing a new frontend frame or presentation.
      send_keys_async(ctx, "<SPC>an")

      wait_until(
        ctx,
        fn state ->
          MingaEditor.State.Conversations.focused_id(state) not in [nil, origin_id]
        end,
        message: "expected SPC a n to switch to a new conversation"
      )

      await_session(ctx)
      assert editor_state(ctx).workspace.agent_ui.panel.prompt_buffer != origin_buffer

      drop(ctx, 31, origin_cursor_target, [shot])

      drop_data(ctx, 32, origin_cursor_target, %{
        media_type: "image/png",
        suggested_name: "switched.png",
        source_label: "Firefox",
        data: @png
      })

      assert_logged(
        :warning,
        "Not attached: switched.png from Firefox, because the draft position changed. Drop the image again"
      )

      assert {31, :refused, "The draft position changed. Drop the files again."} in drop_results(
               ctx
             )

      assert {32, :refused, "The draft position changed. Drop the image again."} in drop_results(
               ctx
             )

      assert DraftImages.empty?(draft_images(ctx))
      assert prompt(ctx) == ""

      {:ok, origin_conv} = MingaEditor.State.Conversations.fetch(editor_state(ctx), origin_id)
      assert DraftImages.empty?(origin_conv.ui.panel.draft_images)

      # After presenting the new conversation, stale drops still refuse while fresh ones attach.
      switched_model = install_composer_reader(ctx, 42)

      drop(ctx, 33, origin_cursor_target, [shot])

      assert {33, :refused, "The draft position changed. Drop the files again."} in drop_results(
               ctx
             )

      switched_cursor_target = composer_position(switched_model, "", 0)

      drop(ctx, 34, switched_cursor_target, [shot])
      await_markers(ctx, 1)

      drop_data(ctx, 35, switched_cursor_target, %{
        media_type: "image/png",
        suggested_name: "fresh.png",
        source_label: "Firefox",
        data: @png
      })

      # The first drop edited the draft, so a fresh presentation is needed for the second drop.
      assert {35, :refused, "The draft position changed. Drop the image again."} in drop_results(
               ctx
             )

      refreshed_model = install_composer_reader(ctx, 43)
      refreshed_cursor_target = composer_position(refreshed_model, "", 0)

      drop_data(ctx, 36, refreshed_cursor_target, %{
        media_type: "image/png",
        suggested_name: "fresh.png",
        source_label: "Firefox",
        data: @png
      })

      await_markers(ctx, 2)
      assert {34, :attached, "Attached switched.png as Image 1"} in drop_results(ctx)
      assert {36, :attached, "Attached fresh.png as Image 2"} in drop_results(ctx)
    end

    test "settles a prepared native image drop queued behind an active clipboard wait", %{
      editor_ctx: ctx
    } do
      test_pid = self()

      clipboard_gate =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:read_with_image, _impl}} ->
              send(test_pid, :clipboard_wait_started)

              receive do
                {:release_clipboard, reply} -> GenServer.reply(from, reply)
              end
          end
        end)

      Call.replace_state(ctx.editor, fn state ->
        %{state | interaction: %{state.interaction | clipboard_server: clipboard_gate}}
      end)

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:execute_command, "paste_system_clipboard"}}}
      )

      assert_receive :clipboard_wait_started

      drop_ref = make_ref()

      pending_meta = %{
        ref: drop_ref,
        pending: true,
        display_name: "queued.png",
        media_type: "image/png",
        suggested_name: "queued.png",
        source_label: "Preview"
      }

      {:ok, prepared} = MingaAgent.ImageInput.from_bytes(@png, display_name: "queued.png")

      prepared_payload = %{
        display_name: "queued.png",
        suggested_name: "queued.png",
        media_type: "image/png",
        source_label: "Preview",
        result: {:ok, prepared}
      }

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:drop_image_data, 99, :transcript, pending_meta}}}
      )

      send(ctx.editor, {:minga_input, {:drop_image_prepared, drop_ref, prepared_payload}})

      # Ordered input has not drained while clipboard read is still in flight.
      assert DraftImages.empty?(draft_images(ctx))

      send(clipboard_gate, {:release_clipboard, {:text, "after paste "}})

      await_markers(ctx, 1)

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({99, :attached, _}, &1))
      end)

      assert String.contains?(prompt(ctx), "after paste ")
    end
  end

  describe "a marker's capsule" do
    setup %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "ab cd")
      shot = write_png(dir, "shot.png", "#{System.unique_integer([:positive])}")
      drop(ctx, 10, :transcript, [shot])
      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      marker = DraftImages.marker(id)
      assert prompt(ctx) == "ab cd" <> marker <> " "
      %{id: id, shot: shot}
    end

    test "Open uses the local read-only copy, refuses a remote core, and reports platform failure",
         %{
           editor_ctx: ctx,
           id: id,
           shot: shot
         } do
      bytes = File.read!(shot)
      File.rm!(shot)
      test = self()
      state = editor_state(ctx)
      remote = %{state.frontend | port_manager: {:frontend, :core@elsewhere}}

      # Run with no scheduler so any attempted Open must report synchronously to this process.
      Minga.Platform.Stub.notify_open_file(test)

      refused =
        GuiActionHandler.dispatch(
          %{state | frontend: remote, effect_scheduler: nil},
          {:inline_object_action, id, :open}
        )

      message = "Can't open Image 1: the editor core runs on another machine"
      assert NoticeWorkflow.message(refused) == message
      assert_logged(:warning, message)
      refute_received {:composer_image_opened, _, _}
      refute_received {:platform_open_file, _path}

      Call.replace_state(
        ctx.editor,
        &tap(&1, fn _ -> Minga.Platform.Stub.notify_open_file(test) end)
      )

      action(ctx, id, :open)

      {:ok, image} = DraftImages.fetch(draft_images(ctx), id)
      opened = ImageOpen.path(image)
      assert_receive {:platform_open_file, ^opened}
      assert Path.basename(opened) == image.sha256 <> ".png"
      assert File.read!(opened) == bytes
      assert {:ok, %{access: :read}} = File.stat(opened)

      Call.replace_state(
        ctx.editor,
        &tap(&1, fn _ -> Minga.Platform.Stub.notify_open_file(test, {:error, "open exited"}) end)
      )

      action(ctx, id, :open)
      assert_receive {:platform_open_file, ^opened}

      warning = "Can't open Image 1: open exited"
      assert_logged(:warning, warning)
      assert minibuffer(ctx) == warning

      # Clearing the draft deletes the copy, in a task off the Editor; the discard span's stop says it is done.
      handler_id = {__MODULE__, :draft_images_discard, make_ref()}

      :ok =
        :telemetry.attach(
          handler_id,
          [:minga, :agent, :draft_images_discard, :stop],
          fn _event, _measurements, %{paths: paths}, recipient ->
            if opened in paths, do: send(recipient, :opened_copy_discarded)
          end,
          test
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Call.replace_state(ctx.editor, fn state ->
        Workflow.install_agent_ui(state, PromptBuffer.clear_input(state.workspace.agent_ui))
      end)

      assert_receive :opened_copy_discarded
      refute File.exists?(opened)
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp drop(%{editor: editor} = ctx, id, target, paths) do
    send(editor, {:minga_input, {:gui_action, {:drop_files, id, target, paths}}})
    _ = editor_state(ctx)
    :ok
  end

  defp drop_data(%{editor: editor} = ctx, id, target, image_data) do
    send(editor, {:minga_input, {:gui_action, {:drop_image_data, id, target, image_data}}})
    _ = editor_state(ctx)
    :ok
  end

  defp action(%{editor: editor} = ctx, object_id, action) do
    send(editor, {:minga_input, {:gui_action, {:inline_object_action, object_id, action}}})
    _ = editor_state(ctx)
    :ok
  end

  # Presents the composer as the frontend would show it and makes that presentation the one
  # pointer input resolves against, so a drop names a row and column exactly as a click does.
  defp install_composer_reader(%{editor: editor} = ctx, presentation_id) do
    state = editor_state(ctx)
    columns = 60
    projection = PromptProjection.build(state.workspace.agent_ui.panel, columns)

    {model, lease} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), columns, nil,
        projection: projection,
        submission_owner: PromptInput.current_owner(state),
        presentation_id: presentation_id,
        project_files: [],
        project_root: nil
      )

    frame = %PromptFrame{window: model, presentation: lease, projection: projection}
    output = state |> Input.from_editor_state() |> Input.record_prompt(frame)
    registry = TextPresentations.acknowledge_output(TextPresentations.new(), output)
    {:ok, registry} = TextPresentations.activate(registry, 65_534, presentation_id)
    reader = TextPresentations.reader(registry)

    Call.replace_state(editor, fn state ->
      renderer = state.render.renderer || self()
      %{state | render: Render.connect_renderer(state.render, renderer, reader)}
    end)

    model
  end

  defp composer_position(model, text, column) do
    {row_index, row} = row_with(model, text)
    {:text, position(model, row_index, row, column)}
  end

  defp position(model, row_index, row, utf16_offset) do
    %{
      window_id: 65_534,
      presentation_id: model.text_presentation_id,
      row_index: row_index,
      row_id: row.row_id,
      utf16_offset: utf16_offset
    }
  end

  defp row_with(model, text) do
    model.rows
    |> Enum.with_index()
    |> Enum.find_value(fn {row, index} -> String.contains?(row.text, text) && {index, row} end) ||
      flunk("no composer row shows #{inspect(text)}: #{inspect(Enum.map(model.rows, & &1.text))}")
  end

  defp drop_results(%{port: port}) do
    for packet <- Minga.Test.HeadlessPort.packets(port),
        <<@drop_result, _length::32, id::32, outcome, size::16, text::binary-size(size)>> <- [
          packet
        ] do
      {id, Enum.at([:attached, :refused, :opened], outcome), text}
    end
  end

  describe "text snapshots and native chooser (#6700)" do
    test "dropping an eligible UTF-8 text file attaches it as a Text snapshot", %{
      editor_ctx: ctx,
      dir: dir
    } do
      notes = Path.join(dir, "notes.md")
      File.write!(notes, "Important context\n")

      drop(ctx, 70, :transcript, [notes])

      wait_until(ctx, fn state ->
        match?([_], state.workspace.agent_ui.draft_save.attachments)
      end)

      assert [{:file, ^notes, "notes.md", _rev, {:snapshot, _ref}}] =
               editor_state(ctx).workspace.agent_ui.draft_save.attachments

      assert DraftImages.empty?(draft_images(ctx))
      assert drop_results(ctx) == [{70, :attached, "Attached notes.md as Text snapshot"}]
      assert_logged(:info, "Attached #{notes} as Text snapshot · 18 bytes")
    end

    test "dropping mixed images, text files, binary files, and unsupported images attaches valid items and reports skips",
         %{editor_ctx: ctx, dir: dir} do
      shot = write_png(dir, "shot.png")
      notes = Path.join(dir, "notes.md")
      File.write!(notes, "First note\n")
      readme = Path.join(dir, "readme.txt")
      File.write!(readme, "Second note\n")
      binary = Path.join(dir, "archive.bin")
      File.write!(binary, <<1, 2, 0, 3>>)
      bmp = Path.join(dir, "legacy.bmp")
      File.write!(bmp, "BMfake")

      drop(ctx, 71, :transcript, [shot, notes, readme, binary, bmp])

      wait_until(ctx, fn state ->
        match?(
          [_],
          DraftImages.live_ids(state.workspace.agent_ui.panel.draft_images, prompt(ctx))
        ) and match?([_, _], state.workspace.agent_ui.draft_save.attachments)
      end)

      results = Enum.filter(drop_results(ctx), &match?({71, _, _}, &1))
      assert [{71, :attached, announcement}] = results
      assert announcement =~ "Attached shot.png as Image 1 and 2 text snapshots"
      assert announcement =~ "skipped archive.bin"
      assert announcement =~ "legacy.bmp"

      assert_logged(:info, "Attached #{shot} as Image 1")
      assert_logged(:info, "Attached #{notes} as Text snapshot")
      assert_logged(:info, "Attached #{readme} as Text snapshot")
      assert_logged(:warning, "Not attached: #{binary}")
      assert_logged(:warning, "Not attached: #{bmp}")
    end

    test "surface_action 201 remove_snapshot decodes from wire and removes only the matching offer and row_id",
         %{
           editor_ctx: ctx,
           dir: dir
         } do
      alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
      action_op = Opcodes.gui_action_surface_action()

      assert {:ok, {:surface_action, 201, 42, "remove_snapshot", 1}} =
               ProtocolGUI.decode_gui_action(
                 action_op,
                 <<201, 42::64, 15, "remove_snapshot", 1::64>>
               )

      assert :error =
               ProtocolGUI.decode_gui_action(
                 action_op,
                 <<201, 0::64, 15, "remove_snapshot", 1::64>>
               )

      assert :error =
               ProtocolGUI.decode_gui_action(
                 action_op,
                 <<201, 42::64, 15, "remove_snapshot", 0::64>>
               )

      assert :error =
               ProtocolGUI.decode_gui_action(action_op, <<201, 42::64, 5, "other", 1::64>>)

      first = Path.join(dir, "first.md")
      File.write!(first, "first snapshot\n")
      second = Path.join(dir, "second.md")
      File.write!(second, "second snapshot\n")

      drop(ctx, 72, :transcript, [first, second])

      wait_until(ctx, fn state ->
        match?([_, _], state.workspace.agent_ui.draft_save.attachments)
      end)

      offer = editor_state(ctx).workspace.agent_ui.draft_save.offer
      assert is_integer(offer) and offer > 0

      # Stale offer does nothing.
      Call.replace_state(ctx.editor, fn state ->
        {:ok, stale_action} =
          ProtocolGUI.decode_gui_action(
            action_op,
            <<201, offer + 999::64, 15, "remove_snapshot", 1::64>>
          )

        GuiActionHandler.dispatch(state, stale_action)
      end)

      assert [_, _] = editor_state(ctx).workspace.agent_ui.draft_save.attachments

      # Matching offer and row_id removes that snapshot.
      Call.replace_state(ctx.editor, fn state ->
        {:ok, valid_action} =
          ProtocolGUI.decode_gui_action(
            action_op,
            <<201, offer::64, 15, "remove_snapshot", 1::64>>
          )

        GuiActionHandler.dispatch(state, valid_action)
      end)

      wait_until(ctx, fn state ->
        match?([_], state.workspace.agent_ui.draft_save.attachments)
      end)

      assert [{:file, ^first, "first.md", _rev, {:snapshot, _ref}}] =
               editor_state(ctx).workspace.agent_ui.draft_save.attachments
    end

    test "agent_attach_files opens native chooser, cancel preserves draft/focus/mode, and multi-select attaches to the initiating draft",
         %{editor_ctx: ctx, dir: dir} do
      lifecycle = start_lifecycle_port(self())
      install_lifecycle_port(ctx.editor, lifecycle)
      send_keys_sync(ctx, "hello<Esc>")
      before = focus(ctx)
      assert before.mode == :normal

      Call.replace_state(ctx.editor, &MingaEditor.Agent.ImageAttach.choose_files/1)

      assert_receive {:chooser_cmd, <<opcode, len::16, payload::binary-size(len)>>}
      assert opcode == Opcodes.gui_request()
      <<req_id::32, 2, path_len::16, _dir::binary-size(path_len)>> = payload

      # Cancel leaves draft, focus, and mode untouched.
      send(ctx.editor, {:minga_input, {:gui_action, {:file_dialog_result, req_id, :cancel}}})
      _ = Call.state(ctx.editor)
      assert focus(ctx) == before
      assert prompt(ctx) == "hello"
      assert editor_state(ctx).workspace.agent_ui.draft_save.attachments == []

      # Re-open and attach multiple files (one image + one text file).
      shot = write_png(dir, "chosen.png")
      notes = Path.join(dir, "chosen.md")
      File.write!(notes, "chosen text\n")

      Call.replace_state(ctx.editor, &MingaEditor.Agent.ImageAttach.choose_files/1)
      assert_receive {:chooser_cmd, <<^opcode, len2::16, payload2::binary-size(len2)>>}
      <<req_id2::32, 2, _::binary>> = payload2

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:file_dialog_result, req_id2, {:open, [shot, notes]}}}}
      )

      wait_until(ctx, fn state ->
        match?(
          [_],
          DraftImages.live_ids(state.workspace.agent_ui.panel.draft_images, prompt(ctx))
        ) and match?([_], state.workspace.agent_ui.draft_save.attachments)
      end)

      # Chooser preserves initiating mode instead of forcing Insert mode.
      assert focus(ctx) == before

      assert [{:file, ^notes, "chosen.md", _rev, {:snapshot, _ref}}] =
               editor_state(ctx).workspace.agent_ui.draft_save.attachments
    end

    test "switching conversations while the chooser is open attaches strictly to the initiating draft",
         %{editor_ctx: ctx, dir: dir} do
      lifecycle = start_lifecycle_port(self())
      install_lifecycle_port(ctx.editor, lifecycle)
      origin_id = editor_state(ctx).last_conversation
      notes = Path.join(dir, "origin-note.md")
      File.write!(notes, "belongs to origin\n")

      Call.replace_state(ctx.editor, &MingaEditor.Agent.ImageAttach.choose_files/1)
      assert_receive {:chooser_cmd, <<_opcode, len::16, payload::binary-size(len)>>}
      <<req_id::32, 2, _::binary>> = payload

      # Simulate switching to a different conversation while the chooser is open.
      Call.replace_state(ctx.editor, fn state ->
        other_ui = %UIState{}
        other = MingaEditor.State.Conversation.new("other-conv", other_ui)

        %{state | last_conversation: "other-conv"}
        |> MingaEditor.State.Conversations.open(other)
        |> Workflow.install_agent_ui(other_ui)
      end)

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:file_dialog_result, req_id, {:open, [notes]}}}}
      )

      wait_until(ctx, fn state ->
        case MingaEditor.State.Conversations.fetch(state, origin_id) do
          {:ok, conv} -> match?([_], conv.ui.draft_save.attachments)
          :error -> false
        end
      end)

      assert editor_state(ctx).last_conversation == "other-conv"
      assert editor_state(ctx).workspace.agent_ui.draft_save == nil
    end

    test "mixed drop whose image batch fails still attaches valid text snapshots and sends one combined result",
         %{editor_ctx: ctx, dir: dir} do
      notes = Path.join(dir, "valid.md")
      File.write!(notes, "kept snapshot\n")
      shot = write_png(dir, "shot.png")
      owner = editor_state(ctx).last_conversation
      prompt_buf = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
      ref = make_ref()

      drop_meta_fail = %{
        id: 76,
        skipped: [],
        source: :files,
        follow_up_owner: owner,
        follow_up_texts: [{:file, notes, "valid.md", "kept snapshot\n"}]
      }

      Call.replace_state(ctx.editor, fn state ->
        ui = state.workspace.agent_ui
        save = ui.draft_save
        {session, id} = save.target

        {:ok, _rev, pending} =
          MingaEditor.Agent.DraftSave.begin_attachment(save, ref, {0, {0, 0}})

        pending_image =
          MingaEditor.Agent.ImageAttach.pending(
            %{
              owner: owner,
              buffer: prompt_buf,
              mark: "m-fail",
              text: "",
              paths: [shot],
              mode: :insert,
              drop: drop_meta_fail
            },
            [
              %{
                object_id: 1,
                number: 1,
                path: shot,
                media_type: "image/png",
                byte_size: byte_size(@png)
              }
            ]
          )

        ui =
          ui
          |> UIState.project_draft_save(pending)
          |> UIState.track_image_attach(ref, pending_image)

        {next, _} =
          MingaEditor.Agent.DraftWorkflow.handle_result_with_outcome(
            Workflow.install_agent_ui(state, ui),
            session,
            id,
            owner,
            ref,
            {:error, :refused}
          )

        next
      end)

      wait_until(ctx, fn state ->
        Enum.any?(drop_results(ctx), &match?({76, :attached, _}, &1)) and
          match?([_ | _], state.workspace.agent_ui.draft_save.attachments)
      end)

      assert [{76, :attached, combined}] =
               Enum.filter(drop_results(ctx), &match?({76, _, _}, &1))

      assert combined =~ "Attached valid.md as Text snapshot"
      assert combined =~ "Not attached: shot.png"
    end

    test "held text snapshot batches drain and report refusal when draft_save cannot attach", %{
      editor_ctx: ctx,
      dir: dir
    } do
      first = Path.join(dir, "held-1.md")
      second = Path.join(dir, "held-2.md")
      File.write!(first, "one\n")
      File.write!(second, "two\n")
      owner = editor_state(ctx).last_conversation
      prompt_buf = editor_state(ctx).workspace.agent_ui.panel.prompt_buffer
      ref = make_ref()

      attempt1 = %{
        owner: owner,
        buffer: prompt_buf,
        mark: "",
        text: "",
        paths: [first],
        mode: :normal,
        drop: %{id: 81, skipped: [], source: :files}
      }

      attempt2 = %{
        owner: owner,
        buffer: prompt_buf,
        mark: "",
        text: "",
        paths: [second],
        mode: :normal,
        drop: %{id: 82, skipped: [], source: :files}
      }

      Call.replace_state(ctx.editor, fn state ->
        ui = state.workspace.agent_ui
        save = ui.draft_save
        {session, id} = save.target

        {:ok, _rev, pending} =
          MingaEditor.Agent.DraftSave.begin_attachment(save, ref, {0, {0, 0}})

        ui =
          ui
          |> UIState.project_draft_save(pending)
          |> UIState.hold_text_attach({attempt1, [{:file, first, "held-1.md", "one\n"}]})
          |> UIState.hold_text_attach({attempt2, [{:file, second, "held-2.md", "two\n"}]})

        {next, _} =
          MingaEditor.Agent.DraftWorkflow.handle_result_with_outcome(
            Workflow.install_agent_ui(state, ui),
            session,
            id,
            owner,
            ref,
            {:error, {:stale_draft_revision, 99}}
          )

        next
      end)

      wait_until(ctx, fn state ->
        state.workspace.agent_ui.panel.held_text_attaches == [] and
          Enum.any?(drop_results(ctx), &match?({81, :refused, _}, &1)) and
          Enum.any?(drop_results(ctx), &match?({82, :refused, _}, &1))
      end)

      assert_logged(:warning, "Not attached: #{first}")
      assert_logged(:warning, "Not attached: #{second}")
    end

    test "mixed drop after originating conversation is gone refuses both image and text without touching the active composer",
         %{editor_ctx: ctx, dir: dir} do
      shot = write_png(dir, "gone.png")
      notes = Path.join(dir, "gone.md")
      File.write!(notes, "must not attach elsewhere\n")
      {:ok, image} = MingaAgent.ImageInput.read(shot)
      {:ok, snapshot} = MingaAgent.DraftAttachment.read_text_file(notes)

      attempt = %{
        owner: "closed-conversation-id",
        buffer: editor_state(ctx).workspace.agent_ui.panel.prompt_buffer,
        mark: "m-gone",
        text: "",
        paths: [shot, notes],
        mode: :insert,
        drop: %{id: 90, skipped: [], source: :files}
      }

      send(
        ctx.editor,
        {:composer_images_read, attempt,
         {:mixed, [{:image, shot, {:ok, image}}, {:text, notes, {:ok, snapshot}}]}}
      )

      wait_until(ctx, fn _state ->
        Enum.any?(drop_results(ctx), &match?({90, :refused, _}, &1))
      end)

      assert [{90, :refused, message}] = Enum.filter(drop_results(ctx), &match?({90, _, _}, &1))
      assert message =~ "Not attached: gone.png"
      assert message =~ "Not attached: gone.md"
      assert DraftImages.empty?(draft_images(ctx))
      assert editor_state(ctx).workspace.agent_ui.draft_save.attachments == []
    end

    test "flushing a held mixed drop refuses both image and follow-up text without touching the active composer",
         %{editor_ctx: ctx, dir: dir} do
      shot = write_png(dir, "held-gone.png")
      notes = Path.join(dir, "held-gone.md")
      File.write!(notes, "must not attach on flush\n")
      {:ok, image} = MingaAgent.ImageInput.read(shot)
      owner = editor_state(ctx).last_conversation

      attempt = %{
        owner: owner,
        buffer: editor_state(ctx).workspace.agent_ui.panel.prompt_buffer,
        mark: "m-held-gone",
        text: "",
        paths: [shot, notes],
        mode: :insert,
        drop: %{
          id: 91,
          skipped: [],
          source: :files,
          follow_up_owner: owner,
          follow_up_texts: [{:file, notes, "held-gone.md", "must not attach on flush\n"}]
        }
      }

      Call.replace_state(ctx.editor, fn state ->
        ui =
          UIState.hold_image_attach(state.workspace.agent_ui, {attempt, [{shot, {:ok, image}}]})

        state
        |> Workflow.install_agent_ui(ui)
        |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(owner, :disconnected)
      end)

      assert [{91, :refused, message}] = Enum.filter(drop_results(ctx), &match?({91, _, _}, &1))
      assert message =~ "Not attached: held-gone.png"
      assert message =~ "Not attached: held-gone.md"
      assert DraftImages.empty?(draft_images(ctx))
      assert editor_state(ctx).workspace.agent_ui.draft_save.attachments == []
    end

    test "agent_attach_files is registered in the command picker and invokes the native file chooser",
         %{editor_ctx: ctx} do
      command =
        Enum.find(MingaEditor.Commands.Agent.__commands__(), &(&1.name == :agent_attach_files))

      assert command != nil
      refute command.requires_buffer
      assert command.description == "Attach files to an Agent draft"

      next_state = command.execute.(editor_state(ctx))
      assert match?({:attach_files, _request_id, %{owner: _}}, next_state.frontend.file_dialog)
    end

    test "offscreen-cursor transcript file drop resolves to :cursor for the matching presentation and refuses when stale",
         %{editor_ctx: ctx} do
      _model = install_composer_reader(ctx, 777)
      state = editor_state(ctx)
      buffer = state.workspace.agent_ui.panel.prompt_buffer

      current = %{
        window_id: 65_534,
        presentation_id: 777,
        row_index: 0,
        row_id: 0,
        utf16_offset: 0
      }

      assert {:ok, ^buffer, :cursor} =
               MingaEditor.Agent.PromptInput.composer_drop_position(state, current)

      stale = %{current | presentation_id: 999_999}
      assert :error = MingaEditor.Agent.PromptInput.composer_drop_position(state, stale)
    end

    test "pending text snapshots and follow-up texts stay out of OTP diagnostic reports", %{
      editor_ctx: ctx,
      dir: dir
    } do
      secret = "SYNTHETIC_SECRET_SNAPSHOT_PAYLOAD_6700"
      notes = Path.join(dir, "secret.md")
      File.write!(notes, secret)
      snapshot = {:file, notes, "secret.md", secret}
      state = editor_state(ctx)
      owner = state.last_conversation
      prompt_buf = state.workspace.agent_ui.panel.prompt_buffer

      attempt = %{
        owner: owner,
        buffer: prompt_buf,
        mark: "m-secret",
        text: "",
        paths: [notes],
        mode: :insert,
        drop: %{
          id: 95,
          skipped: [],
          source: :files,
          follow_up_owner: owner,
          follow_up_texts: [snapshot]
        }
      }

      # pending_texts keeps display metadata only (byte size, never raw text).
      pending = MingaEditor.Agent.ImageAttach.pending_texts(attempt, [snapshot])
      refute inspect(pending) =~ secret
      assert [{:file, ^notes, "secret.md", size}] = pending.snapshots
      assert size == byte_size(secret)

      # Editor format_status redacts state & queue for text_attaches, image_attaches, and held_text_attaches.
      ref = make_ref()

      ui_with_text = UIState.track_text_attach(state.workspace.agent_ui, ref, pending)
      state_with_text = Workflow.install_agent_ui(state, ui_with_text)
      refute inspect(MingaEditor.format_status(%{state: state_with_text, queue: []})) =~ secret

      pending_img =
        MingaEditor.Agent.ImageAttach.pending(attempt, [
          %{object_id: 1, number: 1, path: notes, media_type: "image/png", byte_size: 14}
        ])

      ui_with_img = UIState.track_image_attach(state.workspace.agent_ui, ref, pending_img)
      state_with_img = Workflow.install_agent_ui(state, ui_with_img)
      refute inspect(ui_with_img.panel) =~ secret
      refute inspect(MingaEditor.format_status(%{state: state_with_img, queue: []})) =~ secret

      ui_with_held = UIState.hold_text_attach(state.workspace.agent_ui, {attempt, [snapshot]})
      state_with_held = Workflow.install_agent_ui(state, ui_with_held)
      refute inspect(ui_with_held.panel) =~ secret
      refute inspect(MingaEditor.format_status(%{state: state_with_held, queue: []})) =~ secret

      queued_msg = {:composer_texts_read, attempt, [snapshot]}
      editor_queue_status = MingaEditor.format_status(%{state: state, queue: [queued_msg]})
      refute inspect(editor_queue_status) =~ secret

      # Session format_status redacts both :attach_text and :attach_texts draft-save messages.
      draft = %MingaAgent.DraftSnapshot{
        text: "",
        cursor: {0, 0},
        paste_blocks: [],
        attachments: []
      }

      for op <- [{:attach_text, 1, draft, snapshot}, {:attach_texts, 1, draft, [snapshot]}] do
        msg = {:composer_draft, "rec", owner, ref, op}
        formatted = MingaAgent.Session.format_status(%{state: %{}, message: msg, reason: :boom})
        refute inspect(formatted) =~ secret
        assert formatted.reason == :redacted
      end
    end
  end

  defp start_lifecycle_port(parent) do
    {:ok, pid} = Task.start_link(fn -> lifecycle_loop(parent) end)
    pid
  end

  defp lifecycle_loop(parent) do
    receive do
      {:"$gen_call", from, {:send_lifecycle_command, command}} ->
        send(parent, {:chooser_cmd, command})
        GenServer.reply(from, :accepted)
        lifecycle_loop(parent)
    end
  end

  defp install_lifecycle_port(editor, port_manager) do
    Call.replace_state(editor, fn state ->
      %{state | frontend: %{state.frontend | port_manager: port_manager}}
    end)
  end

  defp focus(ctx) do
    state = editor_state(ctx)

    %{
      mode: Minga.Editing.mode(state),
      scope: state.workspace.keymap_scope,
      window: state.workspace.windows.active,
      input_focused: state.workspace.agent_ui.panel.input_focused
    }
  end

  defp write_png(dir, name, extra \\ "") do
    path = Path.join(dir, name)
    File.write!(path, @png <> extra)
    path
  end

  defp await_markers(ctx, count) do
    wait_until(
      ctx,
      fn _state -> length(DraftImages.live_ids(draft_images(ctx), prompt(ctx))) == count end,
      message: "expected #{count} image markers in the composer"
    )
  end

  # *Messages* lines arrive as log events; other tests log too, so look for this one.
  defp assert_logged(level, expected) do
    receive do
      {:minga_event, :log_message, %LogMessageEvent{text: text, level: ^level}} ->
        if String.contains?(text, expected), do: text, else: assert_logged(level, expected)
    after
      wait_timeout() ->
        flunk("expected a #{level} *Messages* line containing #{inspect(expected)}")
    end
  end

  defp await_session(ctx) do
    wait_until(
      ctx,
      fn state ->
        session = MingaEditor.State.Conversations.session(state)

        is_pid(session) and
          match?(
            %{
              connection: %{provider_phase: :running, target: %{session: ^session}},
              draft_save: %{target: {^session, _}, request: {:ready, _, _}}
            },
            state.workspace.agent_ui
          )
      end,
      message: "expected SPC a v to attach a running session with its draft loaded"
    )
  end

  defp draft_images(ctx), do: editor_state(ctx).workspace.agent_ui.panel.draft_images
  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp prompt_cursor(ctx),
    do: Minga.Buffer.cursor(editor_state(ctx).workspace.agent_ui.panel.prompt_buffer)

  defp unfocus_composer(ctx) do
    Call.replace_state(ctx.editor, fn state ->
      Workflow.install_agent_ui(
        state,
        PromptBuffer.set_input_focused(state.workspace.agent_ui, false)
      )
    end)
  end

  defp set_prompt_content(ctx, text) do
    Call.replace_state(ctx.editor, fn state ->
      buf = state.workspace.agent_ui.panel.prompt_buffer
      :ok = Minga.Buffer.replace_content(buf, text)

      Workflow.install_agent_ui(
        state,
        MingaEditor.Agent.UIState.record_prompt_edit(state.workspace.agent_ui)
      )
    end)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp retina_noisy_png(width, height) do
    row_bytes = width * 3

    scanlines =
      for _y <- 0..(height - 1), into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end
end
