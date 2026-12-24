defmodule MingaEditor.Journeys.ComposerImageDropTest do
  @moduledoc """
  Files dropped on the conversation in the macOS app attach as numbered markers, and a marker's capsule can be opened, removed, moved and acted on (#5297).
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Hammox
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
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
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
    clipboard = Minga.Test.ClipboardFixture.start!()
    store = start_supervised!({Agent, fn -> nil end})
    stub(Minga.Clipboard.Mock, :write, fn text -> Agent.update(store, fn _ -> text end) end)
    stub(Minga.Clipboard.Mock, :read, fn -> Agent.get(store, & &1) end)

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_session_manager: start_session_manager(),
        agent_arrival_budget_ms: 4_000,
        clipboard: :unnamedplus,
        clipboard_server: clipboard,
        rendering: if(Map.get(tags, :rendered, false), do: :enabled, else: :disabled),
        record_packets: true
      )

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

    test "on an editor pane, the files open as buffers and nothing attaches", %{
      editor_ctx: ctx,
      dir: dir
    } do
      notes = Path.join(dir, "notes.txt")
      File.write!(notes, "notes")
      window = editor_state(ctx).workspace.windows.active

      position = %{
        window_id: window,
        presentation_id: 1,
        row_index: 0,
        row_id: 1,
        utf16_offset: 0
      }

      drop(ctx, 3, {:text, position}, [notes])

      wait_until(ctx, fn state -> Enum.any?(open_paths(state), &(&1 == notes)) end,
        message: "expected the dropped file to open"
      )

      assert drop_results(ctx) == [{3, :opened, "Opened notes.txt"}]
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "on an editor pane, a file that cannot open is answered as refused, not opened", %{
      editor_ctx: ctx,
      dir: dir
    } do
      missing = Path.join(dir, "gone.txt")
      window = editor_state(ctx).workspace.windows.active

      position = %{
        window_id: window,
        presentation_id: 1,
        row_index: 0,
        row_id: 1,
        utf16_offset: 0
      }

      drop(ctx, 7, {:text, position}, [missing])
      await_drop_result(ctx, 7)

      assert drop_results(ctx) == [{7, :refused, "Could not open #{missing}"}]
    end

    test "a drop whose conversation closed while its files were read is still answered", %{
      editor_ctx: ctx,
      dir: dir
    } do
      {:ok, image} = MingaAgent.ImageInput.read(write_png(dir, "late.png"))

      attempt = %{
        owner: "closed-conversation",
        buffer: self(),
        mark: "image-attach:test",
        text: image.path,
        paths: [image.path],
        mode: :insert,
        drop: %{id: 8, skipped: []}
      }

      Call.replace_state(ctx.editor, fn state ->
        MingaEditor.Agent.DraftWorkflow.attach_images(state, attempt.owner, [image], attempt)
      end)

      await_drop_result(ctx, 8)
      assert [{8, :refused, _notice}] = drop_results(ctx)
    end

    test "a mixed drop attaches the images, skips the rest and names what it skipped", %{
      editor_ctx: ctx,
      dir: dir
    } do
      shot = write_png(dir, "shot.png")
      notes = Path.join(dir, "notes.txt")
      File.write!(notes, "notes")

      drop(ctx, 4, :transcript, [notes, shot])
      await_markers(ctx, 1)

      assert minibuffer(ctx) =~ "Attached shot.png as Image 1 · skipped notes.txt"

      assert drop_results(ctx) == [
               {4, :attached, "Attached shot.png as Image 1 · skipped notes.txt"}
             ]

      assert_logged(:info, "Attached #{shot} as Image 1 · PNG · 14 bytes")

      assert_logged(
        :warning,
        "Not attached: #{notes}, because only PNG, JPEG, GIF or WebP images can be attached"
      )
    end

    test "a file refused after reading refuses the whole drop", %{editor_ctx: ctx, dir: dir} do
      fine = write_png(dir, "fine.png")
      big = Path.join(dir, "big.png")
      File.write!(big, @png <> :binary.copy(<<0>>, MingaAgent.ImageInput.max_bytes()))

      drop(ctx, 5, :transcript, [fine, big])
      notice = "Not attached: big.png is 5.1 MB, the limit is 5 MB"
      await_drop_result(ctx, 5)

      assert drop_results(ctx) == [{5, :refused, notice}]
      assert minibuffer(ctx) =~ notice
      assert_logged(:warning, "Not attached: #{fine}, because another file in the same drop")
      assert_logged(:warning, "Not attached: #{big} is 5.1 MB, the limit is 5 MB")
      assert prompt(ctx) == ""
      assert DraftImages.empty?(draft_images(ctx))
    end

    test "a drop with nothing attachable inserts nothing and says why", %{
      editor_ctx: ctx,
      dir: dir
    } do
      notes = Path.join(dir, "notes.txt")
      File.write!(notes, "notes")

      drop(ctx, 6, :transcript, [notes])

      notice =
        "Not attached: notes.txt, because only PNG, JPEG, GIF or WebP images can be attached"

      assert drop_results(ctx) == [{6, :refused, notice}]
      assert minibuffer(ctx) =~ notice
      assert_logged(:warning, "Not attached: #{notes}, because only PNG, JPEG, GIF or WebP")
      assert prompt(ctx) == ""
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

  describe "a marker's capsule" do
    setup %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "ab cd")
      shot = write_png(dir, "shot.png", "#{System.unique_integer([:positive])}")
      drop(ctx, 10, :transcript, [shot])
      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      marker = DraftImages.marker(id)
      assert prompt(ctx) == "ab cd" <> marker <> " "
      %{id: id, marker: marker, shot: shot}
    end

    test "Remove deletes the marker as one edit and undo brings it and its image back", %{
      editor_ctx: ctx,
      id: id,
      marker: marker
    } do
      action(ctx, id, :remove)
      assert prompt(ctx) == "ab cd "

      send_keys_sync(ctx, "<Esc>u")
      assert prompt(ctx) == "ab cd" <> marker <> " "
      assert DraftImages.labelled(draft_images(ctx), prompt(ctx)) == "ab cd[Image 1] "
    end

    test "an unknown object id does nothing", %{editor_ctx: ctx, marker: marker} do
      action(ctx, 999, :remove)
      action(ctx, 999, :open)
      assert prompt(ctx) == "ab cd" <> marker <> " "
    end

    test "Open writes the stored copy read-only and launches it, after the original is gone", %{
      editor_ctx: ctx,
      id: id,
      shot: shot
    } do
      bytes = File.read!(shot)
      File.rm!(shot)
      test = self()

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

    test "Open that fails says why in a notice and a Warning line", %{editor_ctx: ctx, id: id} do
      test = self()

      Call.replace_state(
        ctx.editor,
        &tap(&1, fn _ -> Minga.Platform.Stub.notify_open_file(test, {:error, "open exited"}) end)
      )

      action(ctx, id, :open)
      assert_receive {:platform_open_file, _path}

      wait_until(ctx, fn _state -> minibuffer(ctx) =~ "Can't open Image 1" end,
        message: "expected the open failure notice"
      )

      assert_logged(:warning, "Can't open Image 1: open exited")
    end

    test "Open does nothing but explain itself when the core runs on another machine", %{
      editor_ctx: ctx,
      id: id
    } do
      state = editor_state(ctx)
      remote = %{state.frontend | port_manager: {:frontend, :core@elsewhere}}

      opened =
        GuiActionHandler.dispatch(%{state | frontend: remote}, {:inline_object_action, id, :open})

      message = "Can't open Image 1: the editor core runs on another machine"
      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(opened) =~ message
      assert_logged(:warning, message)
      refute_received {:platform_open_file, _path}
    end

    test "the menu offers Open image and Remove image, and Remove removes", %{
      editor_ctx: ctx,
      id: id
    } do
      action(ctx, id, :menu)
      menu = ActMenuWorkflow.current(editor_state(ctx)) || flunk("expected the act menu")
      model = ActMenu.model(menu)
      assert model.title == "Image 1"
      assert Enum.map(model.lead ++ model.rows, & &1.label) == ["Open image", "Remove image"]

      send(ctx.editor, {:minga_input, {:gui_action, {:act_menu_action, model.id, 2}}})
      assert prompt(ctx) == "ab cd "
    end

    @tag :rendered
    test "dragging moves the marker as one undo step, keeping its number and image", %{
      editor_ctx: ctx,
      id: id,
      marker: marker
    } do
      model = install_composer_reader(ctx, 51)

      {:text, landing} = composer_position(model, "ab cd", 2)
      action(ctx, id, {:move, landing})
      assert prompt(ctx) == "ab" <> marker <> " cd "
      assert DraftImages.labelled(draft_images(ctx), prompt(ctx)) == "ab[Image 1] cd "

      send_keys_sync(ctx, "<Esc>u")
      assert prompt(ctx) == "ab cd" <> marker <> " "
    end

    @tag :rendered
    test "a landing inside the marker itself changes nothing", %{
      editor_ctx: ctx,
      id: id,
      marker: marker
    } do
      model = install_composer_reader(ctx, 61)
      {row_index, row} = row_with(model, "ab cd")
      [object] = row.inline_objects
      inside = position(model, row_index, row, utf16_at(row.text, object.start_col + 3))

      # A position on the capsule resolves to one of the marker's edges, never into it.
      assert {:ok, _buffer, edge} = PromptInput.composer_position(editor_state(ctx), inside)
      assert edge in [{0, 5}, {0, 5 + byte_size(marker)}]

      action(ctx, id, {:move, inside})
      assert prompt(ctx) == "ab cd" <> marker <> " "
    end

    @tag :rendered
    test "Shift-click inside a capsule extends the selection only to the marker's edge", %{
      editor_ctx: ctx,
      marker: marker
    } do
      send_keys_sync(ctx, "<Esc>")
      model = install_composer_reader(ctx, 71)
      {row_index, row} = row_with(model, "ab cd")
      [object] = row.inline_objects

      click(ctx, position(model, row_index, row, 0), 0)
      click(ctx, position(model, row_index, row, utf16_at(row.text, object.start_col + 4)), 0x01)

      state = editor_state(ctx)
      assert Minga.Editing.mode(state) == :visual
      {_line, col} = cursor(ctx)
      assert col in [5, 5 + byte_size(marker)]

      send_keys_sync(ctx, "d")
      remaining = prompt(ctx)
      assert String.valid?(remaining)
      assert remaining in [" ", marker <> " "]
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp drop(%{editor: editor} = ctx, id, target, paths) do
    send(editor, {:minga_input, {:gui_action, {:drop_files, id, target, paths}}})
    _ = editor_state(ctx)
    :ok
  end

  defp action(%{editor: editor} = ctx, object_id, action) do
    send(editor, {:minga_input, {:gui_action, {:inline_object_action, object_id, action}}})
    _ = editor_state(ctx)
    :ok
  end

  defp click(%{editor: editor} = ctx, position, mods) do
    event =
      MingaEditor.Mouse.TextEvent.new(
        Map.merge(position, %{
          button: :left,
          mods: mods,
          event_type: :press,
          click_count: 1,
          scroll_x: 0,
          scroll_y: 0
        })
      )

    send(editor, {:minga_input, {:editor_text_event, event}})
    send(editor, {:minga_input, {:editor_text_event, %{event | event_type: :release}}})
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
      %{state | render: Render.connect_renderer(state.render, state.render.renderer, reader)}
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

  # The UTF-16 offset of a display column in a row's text.
  defp utf16_at(text, column) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({0, 0}, fn grapheme, {col, utf16} ->
      if col >= column,
        do: {:halt, {col, utf16}},
        else:
          {:cont,
           {col + Minga.Core.Unicode.display_width(grapheme),
            utf16 + div(byte_size(:unicode.characters_to_binary(grapheme, :utf8, :utf16)), 2)}}
    end)
    |> elem(1)
  end

  defp drop_results(%{port: port}) do
    for packet <- Minga.Test.HeadlessPort.packets(port),
        <<@drop_result, _length::32, id::32, outcome, size::16, text::binary-size(size)>> <- [
          packet
        ] do
      {id, Enum.at([:attached, :refused, :opened], outcome), text}
    end
  end

  defp await_drop_result(ctx, id) do
    wait_until(ctx, fn _state -> Enum.any?(drop_results(ctx), &(elem(&1, 0) == id)) end,
      observe: [ctx.port],
      message: "expected drop #{id} to be answered"
    )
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

  defp open_paths(state) do
    for buffer <- state.workspace.buffers.list, path = Minga.Buffer.file_path(buffer), do: path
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

  defp cursor(ctx),
    do: Minga.Buffer.cursor(editor_state(ctx).workspace.agent_ui.panel.prompt_buffer)

  defp draft_images(ctx), do: editor_state(ctx).workspace.agent_ui.panel.draft_images
  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
