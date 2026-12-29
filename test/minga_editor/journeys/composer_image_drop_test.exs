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

    test "on the transcript, the images go at the composer's cursor and Normal mode stays", %{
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
      assert focus(ctx) == before
      assert drop_results(ctx) == [{2, :attached, "Attached shot.png as Image 1"}]
      assert minibuffer(ctx) =~ "Attached shot.png as Image 1"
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

    test "on the transcript without a source app, names dropped image data in Messages", %{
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
      assert focus(ctx) == before
      assert drop_results(ctx) == [{22, :attached, "Attached diagram.png as Image 1"}]

      assert_logged(
        :info,
        "Attached diagram.png (dropped image data) as Image 1 · PNG · 14 bytes"
      )

      assert minibuffer(ctx) =~ "Attached diagram.png as Image 1"
    end

    test "refuses raw image data over 5 MB with provenance in Messages", %{editor_ctx: ctx} do
      oversized_7_2 = @png <> :binary.copy(<<0>>, round(7.2 * 1024 * 1024) - byte_size(@png))

      drop_data(ctx, 23, :transcript, %{
        media_type: "image/png",
        suggested_name: "big.png",
        source_label: "Firefox",
        data: oversized_7_2
      })

      assert_logged(:warning, "Not attached: big.png from Firefox is 7.2 MB, the limit is 5 MB")

      wait_until(ctx, fn _state ->
        {23, :refused, "Not attached: big.png is 7.2 MB, the limit is 5 MB"} in drop_results(ctx)
      end)

      assert DraftImages.empty?(draft_images(ctx))
      assert minibuffer(ctx) == "Not attached: big.png is 7.2 MB, the limit is 5 MB"

      just_over =
        @png <> :binary.copy(<<0>>, MingaAgent.ImageInput.max_bytes() - byte_size(@png) + 1)

      drop_data(ctx, 24, :transcript, %{
        media_type: "image/png",
        suggested_name: "",
        source_label: "",
        data: just_over
      })

      assert_logged(
        :warning,
        "Not attached: image.png (dropped image data) is 5.1 MB, the limit is 5 MB"
      )

      wait_until(ctx, fn _state ->
        {24, :refused, "Not attached: image.png is 5.1 MB, the limit is 5 MB"} in drop_results(
          ctx
        )
      end)

      assert DraftImages.empty?(draft_images(ctx))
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

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
