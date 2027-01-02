defmodule MingaEditor.Frontend.NativeClipboardPasteTest do
  use Minga.Test.EditorCase, async: true

  import Hammox

  alias Minga.Buffer
  alias Minga.Clipboard
  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias Minga.Test.HeadlessPort
  alias MingaEditor.Agent.{PromptBuffer, UIState}
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.UI.Prompt.ProjectAdd

  setup :verify_on_exit!

  setup do
    %{clipboard: Minga.Test.ClipboardFixture.start!()}
  end

  test "native paste uses a pending copy without waiting for its physical write", %{
    clipboard: clipboard
  } do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :write, fn text ->
      send(test_pid, {:write_started, self(), text})

      receive do
        :release -> :ok
      end
    end)

    ctx = start_editor("", clipboard_server: clipboard)
    assert :ok = Clipboard.write_async("LATEST", clipboard)
    assert_receive {:write_started, worker, "LATEST"}
    ref = barrier(ctx, 201, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 201}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "LATEST"
    send(worker, :release)
  end

  test "held read, typed key, second paste and barrier are handled in input order", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)

    paste(ctx)
    assert_receive {:read_started, first}

    ref =
      barrier(ctx, 202, fn ->
        send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}})
        paste(ctx)
      end)

    editor_state(ctx)
    assert buffer_content(ctx) == ""

    send(first, {:release, "FIRST"})
    assert_receive {:read_started, second}
    assert buffer_content(ctx) == "FIRSTx"
    refute_received {:frame_ready, ^ref, _snapshot}

    send(second, {:release, "SECOND"})
    assert {:ok, %{input_seq: 202, grid: grid}} = HeadlessPort.collect_frame(ref)
    assert Enum.any?(grid, fn row -> Enum.map_join(row, & &1.char) =~ "FIRSTxSECOND" end)
    assert buffer_content(ctx) == "FIRSTxSECOND"
  end

  test "a click queued before resize uses the original split geometry", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("first\nsecond", clipboard_server: clipboard, width: 80, height: 24)
    assert :ok = Call.call(ctx.editor, {:api_execute_command, :split_vertical})
    state = editor_state(ctx)

    {right, %{content: {row, col, _width, _height}}} =
      Enum.max_by(MingaEditor.Layout.get(state).window_layouts, fn {_id,
                                                                    %{content: {_, col, _, _}}} ->
        col
      end)

    paste(ctx)
    assert_receive {:read_started, worker}

    ref =
      barrier(ctx, 209, fn ->
        send(ctx.editor, {:minga_input, {:mouse_event, row, col + 2, :left, 0, :press, 1}})
        send(ctx.editor, {:minga_input, {:mouse_event, row, col + 2, :left, 0, :release, 1}})
        HeadlessPort.resize(ctx.port, 160, 24)
        send(ctx.editor, {:minga_input, {:resize, 160, 24}})
      end)

    send(worker, {:release, ""})
    assert {:ok, %{input_seq: 209}} = HeadlessPort.collect_frame(ref)
    assert active_window_id(ctx) == right
  end

  test "a deferred semantic click survives a later presentation retirement when paste fails", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("abcdef", clipboard_server: clipboard, editing_model: :cua)
    window_id = active_window_id(ctx)

    %{text_presentation_id: presentation, rows: [%{row_id: row_id} | _]} =
      HeadlessPort.window(ctx.port, window_id)

    # The headless frontend commits local geometry rather than sending frame
    # acknowledgements. Retain its actual rendered presentation using the
    # same lease admission that the native frame acknowledgement performs.
    renderer = editor_state(ctx).render.renderer

    Call.replace_state(renderer, fn state ->
      rendered = state.resident_windows[window_id].render_cache.text_presentation
      assert rendered.presentation_id == presentation

      leases =
        MingaEditor.Renderer.TextPresentations.acknowledge(state.text_presentations, [rendered])

      %{state | text_presentations: leases}
    end)

    send(ctx.editor, {:minga_input, {:text_presentation_state, window_id, presentation, :active}})
    editor_state(ctx)

    event =
      MingaEditor.Mouse.TextEvent.new(%{
        window_id: window_id,
        presentation_id: presentation,
        row_index: 0,
        row_id: row_id,
        utf16_offset: 4,
        button: :left,
        mods: 0,
        event_type: :press,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0
      })

    reader = MingaEditor.Renderer.Server.text_interaction_reader(renderer)

    assert {:ok, %{byte: 4}} =
             MingaEditor.Renderer.TextInteractionIndex.Reader.resolve(reader, event)

    paste(ctx)
    assert_receive {:read_started, worker}

    ref =
      barrier(ctx, 210, fn ->
        send(ctx.editor, {:minga_input, {:editor_text_event, event}})
        send(ctx.editor, {:minga_input, {:editor_text_event, %{event | event_type: :release}}})

        send(
          ctx.editor,
          {:minga_input, {:text_presentation_state, window_id, presentation, :discarded}}
        )

        send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}})
      end)

    editor_state(ctx)

    assert {:error, :inactive} =
             MingaEditor.Renderer.TextInteractionIndex.Reader.resolve(reader, event)

    send(worker, {:release, nil})
    assert {:ok, %{input_seq: 210}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "abcdxef"
  end

  test "a dead read worker releases later input", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)
    paste(ctx)
    assert_receive {:read_started, worker}
    ref = barrier(ctx, 203, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    Process.exit(worker, :kill)
    assert {:ok, %{input_seq: 203}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "x"
  end

  @tag :tmp_dir
  test "even an empty native clipboard read interrupts a held Space", %{
    clipboard: clipboard,
    tmp_dir: dir
  } do
    hold_reads()
    path = Path.join(dir, "focus.txt")
    File.write!(path, "focus")

    ctx =
      start_editor("focus",
        file_path: path,
        project_root: dir,
        clipboard_server: clipboard,
        editing_model: :cua
      )

    send_key_sync(ctx, ?a, 2)
    assert editor_mode(ctx) == :visual

    assert {:ok, {:gui_action, begin}} =
             Protocol.decode_event(
               <<Opcodes.gui_action(), Opcodes.gui_action_space_leader_gesture(), 0>>
             )

    send_gui_action(ctx, begin)

    paste(ctx)
    assert_receive {:read_started, worker}

    assert {:ok, release} =
             Protocol.decode_event(
               <<Opcodes.gui_action(), Opcodes.gui_action_space_leader_gesture(), 1>>
             )

    ref = barrier(ctx, 219, fn -> send(ctx.editor, {:minga_input, release}) end)
    send(worker, {:release, ""})
    assert {:ok, %{input_seq: 219}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "focus"
    assert editor_mode(ctx) == :visual
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "a timed out read releases later input and its late text cannot paste", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("", clipboard_server: clipboard)
    send_key_sync(ctx, ?i)
    paste(ctx)
    assert_receive {:read_started, worker}
    ref = barrier(ctx, 204, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    # Deliver the current deadline rather than waiting for wall-clock time.
    wait = MingaEditor.Input.Ordered.waiting_for(editor_state(ctx))
    send(ctx.editor, {:ordered_input_timeout, wait})
    assert {:ok, %{input_seq: 204}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "x"

    monitor = Process.monitor(worker)
    send(worker, {:release, "LATE"})
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}
    ref = barrier(ctx, 205, fn -> send(ctx.editor, {:minga_input, {:key_press, ?y, 0, 102}}) end)
    assert {:ok, %{input_seq: 205}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "xy"
  end

  test "a reopened project prompt rejects the earlier pending paste", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("ordinary document", clipboard_server: clipboard)
    Call.replace_state(ctx.editor, &open_empty_project_prompt/1)
    paste(ctx)
    assert_receive {:read_started, worker}

    Call.replace_state(ctx.editor, fn state ->
      state |> PromptUI.close() |> open_empty_project_prompt()
    end)

    {:prompt, %{prompt_ui: current}} = editor_state(ctx).shell_runtime.state.modal

    ref = barrier(ctx, 212, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 212}}) end)
    send(worker, {:release, "from-first-prompt"})
    assert {:ok, %{input_seq: 212}} = HeadlessPort.collect_frame(ref)

    {:prompt, %{prompt_ui: after_paste}} = editor_state(ctx).shell_runtime.state.modal
    assert after_paste.generation == current.generation
    assert after_paste.text == "x"
  end

  test "a pending paste remains valid for the unchanged project prompt", %{clipboard: clipboard} do
    hold_reads()
    ctx = start_editor("ordinary document", clipboard_server: clipboard)
    Call.replace_state(ctx.editor, &open_empty_project_prompt/1)
    paste(ctx)
    assert_receive {:read_started, worker}
    {:prompt, %{prompt_ui: current}} = editor_state(ctx).shell_runtime.state.modal

    ref = barrier(ctx, 213, fn -> :ok end)
    send(worker, {:release, "from-same-prompt"})
    assert {:ok, %{input_seq: 213}} = HeadlessPort.collect_frame(ref)

    {:prompt, %{prompt_ui: after_paste}} = editor_state(ctx).shell_runtime.state.modal
    assert after_paste.generation == current.generation
    assert after_paste.text == current.text <> "from-same-prompt"
  end

  for {keys, changed} <- [{"G$v", "anchor and kind"}, {"G$V", "anchor"}, {"vG$", "kind"}] do
    test "a pending paste cannot replace a selection with a new #{changed} at the same caret", %{
      clipboard: clipboard
    } do
      hold_reads()
      ctx = start_editor("keep this\nlast", clipboard_server: clipboard)
      send_keys_sync(ctx, unquote(keys))
      paste(ctx)
      assert_receive {:read_started, worker}

      :ok = Minga.API.execute(:select_all, ctx.editor)
      ref = barrier(ctx, 218, fn -> :ok end)
      send(worker, {:release, "CLIP"})
      assert {:ok, %{input_seq: 218}} = HeadlessPort.collect_frame(ref)
      assert buffer_content(ctx) == "keep this\nlast"
      assert editor_mode(ctx) == :visual
      refute Buffer.dirty?(ctx.buffer)
    end
  end

  for {keys, expected} <- [{"G$v", "keep this\nlasCLIP"}, {"G$V", "keep this\nCLIP"}] do
    test "a pending paste on the original #{keys} selection still runs before later keys", %{
      clipboard: clipboard
    } do
      hold_reads()
      ctx = start_editor("keep this\nlast", clipboard_server: clipboard)
      send_keys_sync(ctx, unquote(keys))
      paste(ctx)
      assert_receive {:read_started, worker}

      ref =
        barrier(ctx, 219, fn -> send(ctx.editor, {:minga_input, {:key_press, ?i, 0, 219}}) end)

      send(worker, {:release, "CLIP"})
      assert {:ok, %{input_seq: 219}} = HeadlessPort.collect_frame(ref)
      assert buffer_content(ctx) == unquote(expected)
      assert editor_mode(ctx) == :insert
    end
  end

  test "a linewise paste is still valid when only the anchor column changes", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("keep this\nlast", clipboard_server: clipboard)
    send_keys_sync(ctx, "lVG$")
    paste(ctx)
    assert_receive {:read_started, worker}
    :ok = Minga.API.execute(:select_all, ctx.editor)
    ref = barrier(ctx, 220, fn -> :ok end)
    send(worker, {:release, "CLIP"})
    assert {:ok, %{input_seq: 220}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "CLIP"
    assert editor_mode(ctx) == :normal
  end

  test "a focus change while reading drops the stale paste but not later keys", %{
    clipboard: clipboard
  } do
    hold_reads()
    ctx = start_editor("original", clipboard_server: clipboard, editing_model: :cua)
    paste(ctx)
    assert_receive {:read_started, worker}

    assert :ok = Call.call(ctx.editor, {:api_execute_command, :new_buffer})
    target = active_buffer(ctx)
    refute target == ctx.buffer
    ref = barrier(ctx, 206, fn -> send(ctx.editor, {:minga_input, {:key_press, ?x, 0, 101}}) end)
    send(worker, {:release, "STALE"})
    assert {:ok, %{input_seq: 206}} = HeadlessPort.collect_frame(ref)
    assert Buffer.content(ctx.buffer) == "original"
    assert Buffer.content(target) == "x"
  end

  test "native paste cannot edit the document while Sessions has focus", %{clipboard: clipboard} do
    stub(Minga.Clipboard.Mock, :read, fn -> "α\nβ" end)
    ctx = start_editor("document", clipboard_server: clipboard)
    send_keys_sync(ctx, " al")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :sessions_sidebar

    ref = barrier(ctx, 214, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 214}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "document"
    refute Buffer.dirty?(ctx.buffer)
  end

  for {keys, surface} <- [{" bm", :output}, {" cx", :diagnostics}] do
    test "native Select All and paste under #{surface} leave the underlying file alone", %{
      clipboard: clipboard
    } do
      stub(Minga.Clipboard.Mock, :read, fn -> "replacement" end)
      ctx = start_editor("first\nsecond", clipboard_server: clipboard)
      send_keys_sync(ctx, "l" <> unquote(keys))
      assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == unquote(surface)
      cursor = buffer_cursor(ctx)

      ref =
        barrier(ctx, 217, fn ->
          command(ctx, "select_all")
          paste(ctx)
        end)

      assert {:ok, %{input_seq: 217}} = HeadlessPort.collect_frame(ref)
      assert buffer_content(ctx) == "first\nsecond"
      assert buffer_cursor(ctx) == cursor
      assert editor_mode(ctx) == :normal
      refute Buffer.dirty?(ctx.buffer)
    end
  end

  test "native Select All and paste in Sessions leave the underlying file alone", %{
    clipboard: clipboard
  } do
    stub(Minga.Clipboard.Mock, :read, fn -> "α\nβ" end)
    ctx = start_editor("first\nsecond", clipboard_server: clipboard)
    send_keys_sync(ctx, "l al")
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :sessions_sidebar
    cursor = buffer_cursor(ctx)

    ref =
      barrier(ctx, 215, fn ->
        command(ctx, "select_all")
        paste(ctx)
      end)

    assert {:ok, %{input_seq: 215}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "first\nsecond"
    refute Buffer.dirty?(ctx.buffer)
    assert buffer_cursor(ctx) == cursor
    assert editor_mode(ctx) == :normal
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :sessions_sidebar

    send_key_sync(ctx, 7)
    assert MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :editor

    ref =
      barrier(ctx, 216, fn ->
        command(ctx, "select_all")
        paste(ctx)
      end)

    assert {:ok, %{input_seq: 216}} = HeadlessPort.collect_frame(ref)
    assert buffer_content(ctx) == "α\nβ"
  end

  test "native paste routes to the command line and not the document", %{clipboard: clipboard} do
    stub(Minga.Clipboard.Mock, :read, fn -> "echo hello" end)
    ctx = start_editor("document", clipboard_server: clipboard)
    send_key_sync(ctx, ?:)
    ref = barrier(ctx, 207, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 207}} = HeadlessPort.collect_frame(ref)
    assert minibuffer(ctx) =~ ":echo hello"
    assert buffer_content(ctx) == "document"
  end

  test "native paste routes to the focused agent composer and not the document", %{
    clipboard: clipboard
  } do
    stub(Minga.Clipboard.Mock, :read, fn -> "draft text" end)
    ctx = start_editor("document", clipboard_server: clipboard)

    Call.replace_state(ctx.editor, fn state ->
      agent_ui =
        state.workspace.agent_ui |> PromptBuffer.set_input_focused(true) |> UIState.toggle()

      Workflow.install_agent_ui(state, agent_ui)
    end)

    ref = barrier(ctx, 208, fn -> paste(ctx) end)
    assert {:ok, %{input_seq: 208}} = HeadlessPort.collect_frame(ref)
    assert PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui) == "draft text"
    assert buffer_content(ctx) == "document"
  end

  @tag :tmp_dir
  test "image-only clipboard paste in focused agent composer prepares >5 MB PNG locally and attaches marker",
       %{tmp_dir: dir} do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    retina_png = retina_noisy_png(1600, 1200)
    assert byte_size(retina_png) > 5 * 1024 * 1024

    stub(Minga.Clipboard.Mock, :read, fn -> nil end)

    image_clipboard =
      start_supervised!(
        Supervisor.child_spec(
          {Minga.Clipboard,
           name: nil,
           image_reader: fn ->
             {:ok,
              %{
                media_type: "image/png",
                suggested_name: "clipboard-retina.png",
                source_label: "",
                data: retina_png
              }}
           end},
          id: make_ref()
        )
      )

    Mox.allow(Minga.Clipboard.Mock, self(), image_clipboard)
    manager = MingaAgent.ArtifactRuntimeCase.start_session_manager()

    ctx =
      start_editor("document",
        project_root: dir,
        clipboard_server: image_clipboard,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_session_manager: manager
      )

    send_keys_sync(ctx, "<SPC>av")

    wait_until(ctx, fn state ->
      session = MingaEditor.State.Conversations.session(state)

      is_pid(session) and
        match?(
          %{
            connection: %{provider_phase: :running, target: %{session: ^session}},
            draft_save: %{target: {^session, _}, request: {:ready, _, _}}
          },
          state.workspace.agent_ui
        )
    end)

    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)

    paste(ctx)

    wait_until(ctx, fn state ->
      not MingaAgent.DraftImages.empty?(state.workspace.agent_ui.panel.draft_images)
    end)

    agent_ui = editor_state(ctx).workspace.agent_ui
    [stored] = Map.values(agent_ui.panel.draft_images.images)
    assert stored.byte_size <= MingaAgent.ImageInput.max_bytes()

    [oid] =
      MingaAgent.DraftImages.live_ids(
        agent_ui.panel.draft_images,
        PromptBuffer.input_text(agent_ui)
      )

    assert PromptBuffer.input_text(agent_ui) =~ MingaAgent.DraftImages.marker(oid)
    assert buffer_content(ctx) == "document"

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      level: :info,
                      text: "[agent/info] Attached clipboard-retina.png as Image 1" <> details
                    }}

    assert details =~ "(resized from 1600×1200,"
  end

  @tag :tmp_dir
  test "image-only clipboard paste refusal keeps preflight dimension reason in *Messages*",
       %{tmp_dir: dir} do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    reason = "image dimensions (17000x64) exceed the 16384px limit"
    stub(Minga.Clipboard.Mock, :read, fn -> nil end)

    refused_clipboard =
      start_supervised!(
        Supervisor.child_spec(
          {Minga.Clipboard, name: nil, image_reader: fn -> {:refused, reason} end},
          id: make_ref()
        )
      )

    Mox.allow(Minga.Clipboard.Mock, self(), refused_clipboard)
    manager = MingaAgent.ArtifactRuntimeCase.start_session_manager()

    ctx =
      start_editor("document",
        project_root: dir,
        clipboard_server: refused_clipboard,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_session_manager: manager
      )

    send_keys_sync(ctx, "<SPC>av")

    wait_until(ctx, fn state ->
      session = MingaEditor.State.Conversations.session(state)

      is_pid(session) and
        match?(
          %{
            connection: %{provider_phase: :running, target: %{session: ^session}},
            draft_save: %{target: {^session, _}, request: {:ready, _, _}}
          },
          state.workspace.agent_ui
        )
    end)

    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)

    paste(ctx)

    expected = "[agent/warning] Not attached: image (#{reason})"

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      level: :warning,
                      subsystem: :agent,
                      text: ^expected,
                      lifecycle?: true
                    }}

    assert MingaAgent.DraftImages.empty?(editor_state(ctx).workspace.agent_ui.panel.draft_images)
    assert buffer_content(ctx) == "document"
  end

  @tag :tmp_dir
  test "Ctrl+V in CUA mode inside a focused agent composer pastes clipboard images with clipboard provenance and falls back to text",
       %{tmp_dir: dir} do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    tiny_png = retina_noisy_png(2, 2)
    stub(Minga.Clipboard.Mock, :read, fn -> nil end)

    cua_clipboard =
      start_supervised!(
        Supervisor.child_spec(
          {Minga.Clipboard,
           name: nil,
           image_reader: fn ->
             {:ok,
              %{
                media_type: "image/png",
                suggested_name: "cua-clip.png",
                source_label: "clipboard",
                data: tiny_png
              }}
           end},
          id: make_ref()
        )
      )

    Mox.allow(Minga.Clipboard.Mock, self(), cua_clipboard)
    manager = MingaAgent.ArtifactRuntimeCase.start_session_manager()

    ctx =
      start_editor("document",
        project_root: dir,
        clipboard_server: cua_clipboard,
        editing_model: :cua,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_session_manager: manager
      )

    assert :ok = Call.call(ctx.editor, {:api_execute_command, :toggle_agent_split})

    wait_until(ctx, fn state ->
      session = MingaEditor.State.Conversations.session(state)

      is_pid(session) and
        match?(
          %{
            connection: %{provider_phase: :running, target: %{session: ^session}},
            draft_save: %{target: {^session, _}, request: {:ready, _, _}}
          },
          state.workspace.agent_ui
        )
    end)

    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)

    # Ctrl+V with image-only clipboard attaches with clipboard provenance.
    send_key_sync(ctx, ?v, 0x02)

    wait_until(ctx, fn state ->
      not MingaAgent.DraftImages.empty?(state.workspace.agent_ui.panel.draft_images)
    end)

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      level: :info,
                      text: "[agent/info] Attached cua-clip.png (clipboard image) as Image 1" <> _
                    }}

    assert buffer_content(ctx) == "document"

    # Ctrl+V with plain text on the clipboard inserts the text normally.
    stub(Minga.Clipboard.Mock, :read, fn -> "plain text" end)
    send_key_sync(ctx, ?v, 0x02)

    wait_until(ctx, fn state ->
      PromptBuffer.input_text(state.workspace.agent_ui) =~ "plain text"
    end)

    assert buffer_content(ctx) == "document"
  end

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

  # The project-add command seeds the prompt from the shared project's active root.
  defp open_empty_project_prompt(state), do: PromptUI.open(state, ProjectAdd)

  defp hold_reads do
    test_pid = self()

    stub(Minga.Clipboard.Mock, :read, fn ->
      send(test_pid, {:read_started, self()})

      receive do
        {:release, text} -> text
      end
    end)
  end

  defp paste(ctx), do: command(ctx, "paste_system_clipboard")

  defp command(ctx, name) do
    payload =
      <<Opcodes.gui_action(), Opcodes.gui_action_execute_command(), byte_size(name)::16,
        name::binary>>

    assert {:ok, event} = Protocol.decode_event(payload)
    send(ctx.editor, {:minga_input, event})
  end

  defp barrier(ctx, sequence, events) do
    ref = HeadlessPort.prepare_await(ctx.port, sequence)
    events.()
    send(ctx.editor, {:minga_input, {:input_barrier, sequence}})
    ref
  end
end
