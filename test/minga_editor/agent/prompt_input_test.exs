defmodule MingaEditor.Agent.PromptInputTest do
  use ExUnit.Case, async: true

  import Mox, only: [stub: 3]

  alias Minga.Buffer
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Frontend.Adapter.GUI
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.Project.FileTree, as: ProjectFileTree
  alias Minga.Protocol.Opcodes
  alias Minga.Test.ClipboardFixture
  alias Minga.Test.HeadlessPort
  alias Minga.Test.PickerProjectFixture
  alias MingaAgent.ArtifactRuntimeCase
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaAgent.EventLog
  alias MingaAgent.ImageInput
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaAgent.Test.NullEventLogBackend
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.PromptInput
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.View.PromptFrame
  alias MingaEditor.Agent.View.PromptProjection
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.AgentPanel
  alias MingaEditor.MinibufferData
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.TextPresentations
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Render
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.Window

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "pixels">>
  @drop_result Opcodes.gui_drop_result()
  @drop_capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}

  describe "image pastes and drops that do not store an image" do
    @describetag :tmp_dir

    setup do
      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
      Events.subscribe(:log_message)
      %{scheduler: scheduler}
    end

    test "a file over 25 MB inserts nothing and says why", %{scheduler: scheduler, tmp_dir: dir} do
      path = oversized_image(dir)
      state = paste_image_paths(image_input_state(scheduler), path)

      refute MinibufferData.from_state(state).visible

      assert NoticeWorkflow.message(state) ==
               "Not attached: big.png is 25.1 MB, the limit is 25 MB"

      message = "[agent/warning] Not attached: #{path} is 25.1 MB, the limit is 25 MB"

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{level: :warning, text: ^message}}

      assert composer_text(state) == ""
    end

    test "an unsupported image refuses the entire paste and reports each path in order", %{
      scheduler: scheduler,
      tmp_dir: dir
    } do
      bmp = Path.join(dir, "notes.bmp")
      good = Path.join(dir, "fine.png")
      File.write!(bmp, "BM......")
      File.write!(good, @png)

      state = paste_image_paths(image_input_state(scheduler), "#{good} #{bmp}")

      refute MinibufferData.from_state(state).visible

      assert NoticeWorkflow.message(state) ==
               "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"

      skipped =
        "[agent/warning] Not attached: #{good}, because another file in the same paste could not be attached"

      refused = "[agent/warning] Not attached: #{bmp} isn't a PNG, JPEG, GIF or WebP image"
      {:messages, messages} = Process.info(self(), :messages)

      assert [^skipped, ^refused] =
               for(
                 {:minga_event, :log_message, %LogMessageEvent{level: :warning, text: text}} <-
                   messages,
                 text in [skipped, refused],
                 do: text
               )

      assert composer_text(state) == ""
    end

    test "a path that names no file stays ordinary pasted text", %{
      scheduler: scheduler,
      tmp_dir: dir
    } do
      missing = Path.join(dir, "missing.png")
      state = paste_image_paths(image_input_state(scheduler), missing)

      assert composer_text(state) == missing
      assert DraftImages.empty?(state.workspace.agent_ui.panel.draft_images)
    end

    test "a mixed drop with one valid image and one oversized image attaches the valid image and reports the skipped one",
         %{
           scheduler: scheduler,
           tmp_dir: dir
         } do
      fine = Path.join(dir, "fine.png")
      File.write!(fine, @png)
      big = oversized_image(dir)
      {state, port} = image_drop_state(scheduler)
      owner = state.last_conversation
      {state, session} = attach_draft_session(state, owner, dir)

      state = drop_image_paths(state, 5, [fine, big])
      assert_receive {:composer_images_read, %{paths: [^fine, ^big]}, {:mixed, _}} = reply
      assert {:noreply, state} = MingaEditor.handle_info(reply, state)
      state = finish_image_attach(state, session, owner, 1)

      notice = "Attached fine.png as Image 1 · skipped big.png (is 25.1 MB, the limit is 25 MB)"
      assert_drop_reply(port, 5, 0, notice)
      refute MinibufferData.from_state(state).visible
      assert NoticeWorkflow.message(state) == notice

      assert_drop_warning(
        "[agent/warning] Not attached: #{big}, because is 25.1 MB, the limit is 25 MB"
      )

      images = state.workspace.agent_ui.panel.draft_images
      assert [_] = DraftImages.live_ids(images, composer_text(state))
    end

    test "a drop with nothing attachable inserts nothing and says why", %{
      scheduler: scheduler,
      tmp_dir: dir
    } do
      binary = Path.join(dir, "archive.bin")
      File.write!(binary, <<1, 2, 0, 3>>)
      {state, port} = image_drop_state(scheduler)

      state = drop_image_paths(state, 6, [binary])
      assert_receive {:composer_images_read, %{paths: [^binary]}, {:mixed, _}} = reply
      assert {:noreply, state} = MingaEditor.handle_info(reply, state)

      notice =
        "Not attached: archive.bin, because only PNG, JPEG, GIF or WebP images and UTF-8 text files can be attached"

      assert_drop_reply(port, 6, 1, notice)
      refute MinibufferData.from_state(state).visible
      assert NoticeWorkflow.message(state) == notice

      assert_drop_warning(
        "[agent/warning] Not attached: #{binary}, because only PNG, JPEG, GIF or WebP images and UTF-8 text files can be attached"
      )

      assert composer_text(state) == ""
    end

    test "a drop whose conversation closed while its files were read is still answered", %{
      scheduler: scheduler,
      tmp_dir: dir
    } do
      image = Path.join(dir, "late.png")
      File.write!(image, @png)
      {state, port} = image_drop_state(scheduler)
      owner = state.last_conversation

      state = drop_image_paths(state, 8, [image])
      closed = Conversations.close(state, owner)

      assert_receive {:composer_images_read, %{owner: ^owner},
                      {:mixed, [{:image, ^image, {:ok, _image}}]}} = reply

      assert {:noreply, _state} = MingaEditor.handle_info(reply, closed)

      assert_drop_reply(
        port,
        8,
        1,
        "Not attached: late.png, because the composer is not ready to save attachments. Try again in a moment"
      )
    end
  end

  describe "dropping files on an editor pane" do
    @describetag :tmp_dir

    test "the file opens as a buffer and nothing attaches", %{tmp_dir: dir} do
      notes = Path.join(dir, "notes.txt")
      File.write!(notes, "notes")
      {state, port, target} = file_drop_state()

      on_exit(fn ->
        case Buffer.registered_file_buffer(notes) do
          {:ok, pid} -> Buffer.close_if_clean(pid)
          :not_found -> :ok
        end
      end)

      opened = GuiActionHandler.dispatch(state, {:drop_files, 3, target, [notes]})

      assert [buffer] =
               Enum.filter(opened.workspace.buffers.list, &(Buffer.file_path(&1) == notes))

      assert Buffer.content(buffer) == "notes"
      assert_drop_reply(port, 3, 2, "Opened notes.txt")
      assert DraftImages.empty?(opened.workspace.agent_ui.panel.draft_images)
    end

    test "a missing file is answered as refused and no buffer opens", %{tmp_dir: dir} do
      missing = Path.join(dir, "gone.txt")
      {state, port, target} = file_drop_state()

      refused = GuiActionHandler.dispatch(state, {:drop_files, 7, target, [missing]})

      refute Enum.any?(refused.workspace.buffers.list, &(Buffer.file_path(&1) == missing))
      assert_drop_reply(port, 7, 1, "Could not open #{missing}")
      assert NoticeWorkflow.message(refused) == "Could not open #{missing}"
    end

    test "raw image data dropped when no composer is open refuses with provenance" do
      :ok = Events.subscribe(:log_message)
      {state, port, _target} = file_drop_state()
      no_composer = %{state | workspace: %{state.workspace | agent_ui: %UIState{}}}

      refused =
        GuiActionHandler.dispatch(
          no_composer,
          {:drop_image_data, 8, :transcript,
           %{media_type: "image/png", suggested_name: "", source_label: "Firefox", data: @png}}
        )

      expected_notice =
        "Not attached: image.png, because the composer is not ready to save attachments. Try again in a moment"

      assert_drop_reply(port, 8, 1, expected_notice)
      assert NoticeWorkflow.message(refused) == expected_notice

      assert_drop_warning(
        "[agent/warning] Not attached: image.png from Firefox, because the composer is not ready to save attachments. Try again in a moment"
      )
    end
  end

  @tag :tmp_dir
  test "a mixed drop with one image names the attached and skipped files", %{tmp_dir: dir} do
    shot = Path.join(dir, "shot.png")
    notes = Path.join(dir, "notes.bmp")
    File.write!(shot, @png)
    File.write!(notes, "BMfake")
    :ok = Events.subscribe(:log_message)

    {attached, port} = attach_drop(dir, 4, [notes, shot], [shot])
    images = attached.workspace.agent_ui.panel.draft_images
    [id] = DraftImages.live_ids(images, composer_text(attached))
    assert {:ok, %{number: 1, name: ^shot}} = DraftImages.fetch(images, id)
    assert composer_text(attached) == DraftImages.marker(id) <> " "

    notice =
      "Attached shot.png as Image 1 · skipped notes.bmp (only PNG, JPEG, GIF or WebP images can be attached)"

    assert_drop_reply(port, 4, 0, notice)
    assert NoticeWorkflow.message(attached) == notice

    log = "[agent/info] Attached #{shot} as Image 1 · PNG · 14 bytes"
    assert_received {:minga_event, :log_message, %LogMessageEvent{level: :info, text: ^log}}

    assert_drop_warning(
      "[agent/warning] Not attached: #{notes}, because only PNG, JPEG, GIF or WebP images can be attached"
    )
  end

  @tag :tmp_dir
  test "a mixed drop attaches images in input order and lists skipped files in that order", %{
    tmp_dir: dir
  } do
    second = Path.join(dir, "second.png")
    first = Path.join(dir, "first.png")
    z_notes = Path.join(dir, "z.bmp")
    a_notes = Path.join(dir, "a.bmp")
    for image <- [second, first], do: File.write!(image, @png)
    for notes <- [z_notes, a_notes], do: File.write!(notes, "BMfake")
    :ok = Events.subscribe(:log_message)

    {attached, port} =
      attach_drop(dir, 4, [z_notes, second, a_notes, first], [second, first])

    images = attached.workspace.agent_ui.panel.draft_images
    [one, two] = DraftImages.live_ids(images, composer_text(attached))
    assert {:ok, %{number: 1, name: ^second}} = DraftImages.fetch(images, one)
    assert {:ok, %{number: 2, name: ^first}} = DraftImages.fetch(images, two)
    assert composer_text(attached) == DraftImages.marker(one) <> DraftImages.marker(two) <> " "

    reason = "only PNG, JPEG, GIF or WebP images can be attached"

    assert_drop_reply(
      port,
      4,
      0,
      "Attached 2 images · skipped z.bmp (#{reason}), a.bmp (#{reason})"
    )

    assert NoticeWorkflow.message(attached) ==
             "Attached 2 images as Image 1 to Image 2 · skipped z.bmp (#{reason}), a.bmp (#{reason})"

    for {path, number} <- [{second, 1}, {first, 2}] do
      text = "[agent/info] Attached #{path} as Image #{number} · PNG · 14 bytes"
      assert_received {:minga_event, :log_message, %LogMessageEvent{level: :info, text: ^text}}
    end

    for notes <- [z_notes, a_notes] do
      assert_drop_warning("[agent/warning] Not attached: #{notes}, because #{reason}")
    end
  end

  defp attach_drop(dir, id, paths, expected_images) do
    {state, port} = image_drop_state(nil)
    owner = state.last_conversation
    {state, session} = attach_draft_session(state, owner, dir)
    state = drop_image_paths(state, id, paths)

    assert_receive {:composer_images_read, %{owner: ^owner, drop: %{id: ^id}}, {:mixed, entries}} =
                     reply

    valid_images = for {:image, path, {:ok, _image}} <- entries, do: path
    assert valid_images == expected_images
    assert {:noreply, state} = MingaEditor.handle_info(reply, state)
    {finish_image_attach(state, session, owner, 1), port}
  end

  @tag :tmp_dir
  test "a Normal-mode paste inserts ordered image markers after the character under the cursor",
       %{tmp_dir: dir} do
    {state, _regular} = prompt_state("abcd", rendering: :disabled)
    owner = state.last_conversation
    {state, session} = attach_draft_session(state, owner, dir)
    state = panel_keys(state, [27, ?0, ?l])
    assert Minga.Editing.mode(state) == :normal
    assert composer_cursor(state) == {0, 1}

    first = Path.join(dir, "first.png")
    second = Path.join(dir, "second.png")
    File.write!(first, @png)
    File.write!(second, @png)

    attached =
      state
      |> paste_image_paths("#{first}\n#{second}")
      |> finish_image_attach(session, owner, 1)

    images = attached.workspace.agent_ui.panel.draft_images
    [one, two] = DraftImages.live_ids(images, composer_text(attached))
    assert {:ok, %{number: 1, name: ^first}} = DraftImages.fetch(images, one)
    assert {:ok, %{number: 2, name: ^second}} = DraftImages.fetch(images, two)

    assert composer_text(attached) ==
             "ab" <> DraftImages.marker(one) <> DraftImages.marker(two) <> " cd"

    assert Minga.Editing.mode(attached) == :normal
    assert composer_text(panel_keys(attached, ~c"u")) == "abcd"
  end

  @tag :tmp_dir
  test "an image-path paste keeps its whitespace-only spacing rule before punctuation", %{
    tmp_dir: dir
  } do
    {state, _regular} = prompt_state("a,b", rendering: :disabled)
    owner = state.last_conversation
    {state, session} = attach_draft_session(state, owner, dir)
    state = panel_keys(state, [27, ?0])
    assert Minga.Editing.mode(state) == :normal
    assert composer_cursor(state) == {0, 0}

    image = Path.join(dir, "shot.png")
    File.write!(image, @png)

    attached =
      state
      |> paste_image_paths(image)
      |> finish_image_attach(session, owner, 1)

    [one] =
      DraftImages.live_ids(
        attached.workspace.agent_ui.panel.draft_images,
        composer_text(attached)
      )

    assert composer_text(attached) == "a" <> DraftImages.marker(one) <> " ,b"
    assert Minga.Editing.mode(attached) == :normal
  end

  @tag :tmp_dir
  test "an image pasted during draft save attaches after the matching save result", %{
    tmp_dir: dir
  } do
    state = image_input_state(nil)
    owner = state.last_conversation
    {state, session} = attach_draft_session(state, owner, dir)

    state = panel_keys(state, ~c"see ")
    buffer = state.workspace.agent_ui.panel.prompt_buffer
    state = DraftWorkflow.edited(state, buffer)
    assert %DraftSave{timer: token} = state.workspace.agent_ui.draft_save
    assert is_reference(token)
    saving = DraftWorkflow.due(state, owner, token)
    assert %DraftSave{request: {:saving, ref, 0, _, _}} = saving.workspace.agent_ui.draft_save
    assert_receive {:composer_draft_result, ^session, ^owner, {^owner, ^ref}, {:ok, 1}} = saved

    image = Path.join(dir, "late.png")
    File.write!(image, @png)
    waiting = paste_image_paths(saving, image)

    assert composer_text(waiting) == "see "
    assert [_held] = waiting.workspace.agent_ui.panel.held_image_attaches
    refute (NoticeWorkflow.message(waiting) || "") =~ "Not attached"

    assert {:noreply, ready} = MingaEditor.handle_info(saved, waiting)
    assert_receive {:composer_images_read, %{text: ^image}, _result} = retry
    assert {:noreply, attaching} = MingaEditor.handle_info(retry, ready)
    attached = finish_image_attach(attaching, session, owner, 2)

    assert attached.workspace.agent_ui.panel.held_image_attaches == []

    assert DraftImages.labelled(
             attached.workspace.agent_ui.panel.draft_images,
             composer_text(attached)
           ) ==
             "see [Image 1] "
  end

  defp finish_image_attach(state, session, owner, revision) do
    assert_receive {:composer_draft_result, ^session, ^owner, {^owner, _ref},
                    {:ok, ^revision, {:images, _}}} = ack

    assert {:noreply, attached} = MingaEditor.handle_info(ack, state)
    attached
  end

  defp attach_draft_session(state, owner, dir) do
    options = start_supervised!({Minga.Config.Options, name: nil})
    runtime = ArtifactRuntimeCase.start_artifact_runtime(Path.join(dir, "artifacts"))

    journal =
      start_supervised!(
        {EventLog,
         name: nil,
         db_dir: Path.join(dir, "journal"),
         retention_days: 30,
         retention_sweep?: false,
         health_check: :none,
         store_backend: NullEventLogBackend}
      )

    session =
      Minga.Test.SessionCase.start_test_session(
        session_id: owner,
        session_store_dir: Path.join(dir, "sessions"),
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [project_root: dir],
        options_server: options,
        artifact_runtime: runtime,
        event_log_server: journal,
        persist?: true,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    ui = state.workspace.agent_ui
    buffer = ui.panel.prompt_buffer
    marker = Buffer.inspection_marker(buffer)

    save =
      DraftSave.loading({session, owner}, buffer, make_ref(), marker)
      |> DraftSave.loaded(0, marker, nil)

    state =
      state
      |> Conversations.update(owner, &Conversation.attach(&1, session))
      |> Workflow.install_agent_ui(UIState.project_draft_save(ui, save))

    {state, session}
  end

  defp image_input_state(scheduler, opts \\ []) do
    {state, _regular} =
      prompt_state("", [effect_scheduler: scheduler, rendering: :disabled] ++ opts)

    state
  end

  defp oversized_image(dir) do
    path = Path.join(dir, "big.png")

    :ok =
      File.open!(path, [:write, :binary], fn file ->
        :ok = IO.binwrite(file, @png)
        {:ok, _offset} = :file.position(file, ImageInput.max_raw_bytes() + byte_size(@png) - 1)
        IO.binwrite(file, <<0>>)
      end)

    path
  end

  defp image_drop_state(scheduler) do
    port = start_drop_port()
    {image_input_state(scheduler, port_manager: port, capabilities: @drop_capabilities), port}
  end

  defp file_drop_state do
    port = start_drop_port()
    project = PickerProjectFixture.start()

    state =
      TestHelpers.base_state(
        rendering: :disabled,
        port_manager: port,
        capabilities: @drop_capabilities,
        events_registry: project.events_registry
      )
      |> PickerProjectFixture.attach(project)

    position = %{
      window_id: state.workspace.windows.active,
      presentation_id: 1,
      row_index: 0,
      row_id: 1,
      utf16_offset: 0
    }

    {state, port, {:text, position}}
  end

  defp start_drop_port do
    start_supervised!(
      {HeadlessPort, capabilities: @drop_capabilities, record_packets: true, record_only: true}
    )
  end

  defp drop_image_paths(state, id, paths) do
    assert {:noreply, state} =
             MingaEditor.handle_info(
               {:minga_input, {:gui_action, {:drop_files, id, :transcript, paths}}},
               state
             )

    state
  end

  defp assert_drop_reply(port, id, outcome, notice) do
    drop_packets =
      for <<@drop_result, _::binary>> = packet <- HeadlessPort.packets(port), do: packet

    assert [
             <<@drop_result, _length::32, ^id::32, ^outcome, size::16,
               ^notice::binary-size(size)>>
           ] =
             drop_packets
  end

  defp assert_drop_warning(text) do
    assert_received {:minga_event, :log_message, %LogMessageEvent{level: :warning, text: ^text}}
  end

  defp paste_image_paths(state, paths) do
    assert {:noreply, state} =
             MingaEditor.handle_info({:minga_input, {:paste_event, paths}}, state)

    assert_receive {:composer_images_read, %{text: ^paths}, _result} = reply
    assert {:noreply, state} = MingaEditor.handle_info(reply, state)
    state
  end

  describe "editing an attached image marker" do
    setup tags do
      clipboard = ClipboardFixture.start!()
      stub(Minga.Clipboard.Mock, :write, fn _text -> :ok end)
      stub(Minga.Clipboard.Mock, :read, fn -> nil end)

      {state, regular} = prompt_state("", rendering: :disabled)
      state = %{state | interaction: %{state.interaction | clipboard_server: clipboard}}
      ui = state.workspace.agent_ui

      assert {:ok, :none} =
               Minga.Buffer.Process.set_option(ui.panel.prompt_buffer, :clipboard, :none)

      {[id], ui} = UIState.reserve_draft_images(ui, 1)
      {:ok, token} = Reference.token("fixture-agent", String.duplicate("a", 32))

      {:ok, reference} =
        Reference.new(
          token: token,
          media_type: "image/png",
          bytes: 3,
          sha256: Reference.digest("png")
        )

      marker = DraftImages.marker(id)

      ui =
        ui
        |> UIState.put_draft_images([{id, Image.new(1, reference, "shot.png")}])
        |> PromptBuffer.set_prompt_text(Map.get(tags, :marker_prefix, "ab") <> marker <> " ")

      state = Workflow.install_agent_ui(state, ui)
      %{state: panel_keys(state, [27]), marker: marker, id: id, regular: regular}
    end

    test "h and l traverse the entire marker", %{state: state, marker: marker} do
      state = panel_keys(state, ~c"0l")
      assert composer_cursor(state) == {0, 1}
      state = panel_keys(state, ~c"l")
      assert composer_cursor(state) == {0, 2}
      state = panel_keys(state, ~c"l")
      assert composer_cursor(state) == {0, 2 + byte_size(marker)}
      assert composer_cursor(panel_keys(state, ~c"h")) == {0, 2}
    end

    test "x takes the whole marker and u brings it back", %{
      state: state,
      marker: marker,
      regular: regular
    } do
      state = panel_keys(state, ~c"0llx")
      assert composer_text(state) == "ab "
      assert composer_text(panel_keys(state, ~c"u")) == "ab" <> marker <> " "
      assert Buffer.content(regular) == "regular source"
    end

    test "Visual delete removes a selected marker whole", %{state: state} do
      assert composer_text(panel_keys(state, ~c"0lvld")) == "a "
    end

    test "dw from the marker removes it", %{state: state} do
      refute DraftImages.markers?(composer_text(panel_keys(state, ~c"0lldw")))
    end

    test "putting a marker already in the message keeps one and reports why", %{
      state: state,
      marker: marker
    } do
      state = panel_keys(state, ~c"0llvyp")
      assert composer_text(state) == "ab" <> marker <> " "
      assert NoticeWorkflow.message(state) =~ "Image 1 is already in this message"
    end

    test "deleting a marker and putting it elsewhere moves the image", %{
      state: state,
      marker: marker
    } do
      state = panel_keys(state, ~c"0llx0P")
      assert composer_text(state) == marker <> "ab "
      refute (NoticeWorkflow.message(state) || "") =~ "already in this message"
    end

    test "Visual delete writes the label to the clipboard and put restores the same image", %{
      state: state,
      marker: marker,
      id: id
    } do
      contents = start_supervised!({Agent, fn -> nil end})
      test_pid = self()

      stub(Minga.Clipboard.Mock, :write, fn text ->
        Agent.update(contents, fn _ -> text end)
        send(test_pid, {:clipboard_written, text})
        :ok
      end)

      stub(Minga.Clipboard.Mock, :read, fn -> Agent.get(contents, & &1) end)

      assert {:ok, :unnamedplus} =
               Minga.Buffer.Process.set_option(
                 state.workspace.agent_ui.panel.prompt_buffer,
                 :clipboard,
                 :unnamedplus
               )

      cut = panel_keys(state, ~c"0llvd")
      assert_receive {:clipboard_written, "[Image 1]"}
      assert composer_text(cut) == "ab "

      put = panel_keys(cut, ~c"0P")
      assert composer_text(put) == marker <> "ab "

      assert [^id] =
               DraftImages.live_ids(put.workspace.agent_ui.panel.draft_images, composer_text(put))

      refute (NoticeWorkflow.message(put) || "") =~ "already in this message"
    end

    test "image actions remove an attached marker in one edit and leave unknown markers alone", %{
      state: state,
      id: id,
      marker: marker
    } do
      state = GuiActionHandler.dispatch(state, {:inline_object_action, id + 1, :remove})
      state = GuiActionHandler.dispatch(state, {:inline_object_action, id + 1, :open})
      assert composer_text(state) == "ab" <> marker <> " "
      assert NoticeWorkflow.message(state) == nil

      removed = GuiActionHandler.dispatch(state, {:inline_object_action, id, :remove})
      assert composer_text(removed) == "ab "

      restored = panel_keys(removed, ~c"u")
      assert composer_text(restored) == "ab" <> marker <> " "

      assert DraftImages.labelled(
               restored.workspace.agent_ui.panel.draft_images,
               composer_text(restored)
             ) ==
               "ab[Image 1] "

      menu_state = GuiActionHandler.dispatch(restored, {:inline_object_action, id, :menu})
      model = menu_state |> ActMenuWorkflow.current() |> ActMenu.model()
      assert model.title == "Image 1"
      assert Enum.map(model.lead ++ model.rows, & &1.label) == ["Open image", "Remove image"]

      assert menu_state
             |> GuiActionHandler.dispatch({:act_menu_action, model.id, 2})
             |> composer_text() == "ab "
    end

    @tag marker_prefix: "ab cd"
    test "dragging moves the marker in one undo step and keeps the image identity", %{
      state: state,
      id: id,
      marker: marker
    } do
      {state, _output, model, _lease, _registry} = present(state, 60, 51)
      [row | _] = model.rows
      landing = presented_position(model, row, 2)
      images = state.workspace.agent_ui.panel.draft_images
      assert {:ok, image} = DraftImages.fetch(images, id)

      moved = GuiActionHandler.dispatch(state, {:inline_object_action, id, {:move, landing}})
      assert composer_text(moved) == "ab" <> marker <> " cd "
      assert {:ok, ^image} = DraftImages.fetch(moved.workspace.agent_ui.panel.draft_images, id)
      assert DraftImages.labelled(images, composer_text(moved)) == "ab[Image 1] cd "
      assert composer_text(panel_keys(moved, ~c"u")) == "ab cd" <> marker <> " "
    end

    @tag marker_prefix: "ab cd"
    test "dragging within the presented capsule leaves the marker in place", %{
      state: state,
      id: id,
      marker: marker
    } do
      {state, _output, model, _lease, _registry} = present(state, 60, 61)
      [row | _] = model.rows
      [object] = row.inline_objects
      # The text before and inside this capsule label is ASCII, so columns equal UTF-16 offsets.
      inside = presented_position(model, row, object.start_col + 3)
      assert {:ok, _buffer, edge} = PromptInput.composer_position(state, inside)
      assert edge in [{0, 5}, {0, 5 + byte_size(marker)}]

      moved = GuiActionHandler.dispatch(state, {:inline_object_action, id, {:move, inside}})
      assert composer_text(moved) == "ab cd" <> marker <> " "
    end

    @tag marker_prefix: "ab cd"
    test "Shift-click inside a capsule selects to its edge without splitting the marker", %{
      state: state,
      marker: marker
    } do
      {state, _output, model, _lease, _registry} = present(state, 60, 71)
      [row | _] = model.rows
      [object] = row.inline_objects

      # The text before and inside the capsule label is ASCII, so columns equal UTF-16 offsets.
      first = event(model, 0, row.row_id, 0)
      inside = event(model, 0, row.row_id, object.start_col + 4)
      shifted = %{inside | mods: Protocol.mod_shift()}

      selected = state |> click_presented_text(first) |> click_presented_text(shifted)

      assert Minga.Editing.mode(selected) == :visual
      assert composer_cursor(selected) in [{0, 5}, {0, 5 + byte_size(marker)}]

      assert {:noreply, deleted} =
               MingaEditor.handle_info({:minga_input, {:key_press, ?d, 0}}, selected)

      remaining = composer_text(deleted)
      assert String.valid?(remaining)
      assert remaining in [" ", marker <> " "]
    end

    test "prompt history stores the label instead of the marker", %{state: state} do
      ui = PromptBuffer.save_to_history(state.workspace.agent_ui)
      assert ui.panel.prompt_history == ["ab[Image 1] "]
    end
  end

  defp click_presented_text(state, press) do
    assert {:noreply, pressed} =
             MingaEditor.handle_info({:minga_input, {:editor_text_event, press}}, state)

    release = %{press | event_type: :release}

    assert {:noreply, released} =
             MingaEditor.handle_info({:minga_input, {:editor_text_event, release}}, pressed)

    released
  end

  defp panel_keys(state, keys) do
    Enum.reduce(keys, state, fn key, acc ->
      assert {:handled, next} = AgentPanel.handle_key(acc, key, 0)
      next
    end)
  end

  defp presented_position(model, row, utf16_offset) do
    %{
      window_id: 65_534,
      presentation_id: model.text_presentation_id,
      row_index: 0,
      row_id: row.row_id,
      utf16_offset: utf16_offset
    }
  end

  defp composer_text(state), do: PromptBuffer.input_text(state.workspace.agent_ui)
  defp composer_cursor(state), do: PromptBuffer.input_cursor(state.workspace.agent_ui)

  test "an absent renderer reader admits neither prompt observations nor focus" do
    {state, _regular} = prompt_state("retained draft")
    assert state.render.text_interaction_reader == nil
    assert PromptInput.fit(state, 65_534, 101, 4, 2) == state
    assert PromptInput.scroll(state, 65_534, 101, 1) == state
    assert PromptInput.focus_presentation(state, 65_534, 101) == state
  end

  test "proportional agent_prompt_fit decodes, validates, and wraps by measured width while preserving display columns" do
    advances =
      for code <- 0x20..0x7E do
        cond do
          code in [?i, ?l, ?I] -> 35
          code in [?W, ?M] -> 125
          code == ?\s -> 36
          true -> 70
        end
      end

    ascii_bin = for a <- advances, into: <<>>, do: <<a::big-unsigned-16>>

    packet =
      <<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16, 1::8, 500::16, 85::16, 135::16,
        ascii_bin::binary>>

    assert {:ok, {:gui_action, {:agent_prompt_fit, 65_534, 123, 12, 3, metrics}}} =
             Protocol.decode_event(packet)

    assert metrics.width == 500

    # Reject unknown metric kind, truncated advances, and zero advance.
    assert {:error, :malformed} =
             Protocol.decode_event(
               <<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16, 2::8, 500::16, 85::16, 135::16,
                 ascii_bin::binary>>
             )

    assert {:error, :malformed} =
             Protocol.decode_event(
               <<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16, 1::8, 500::16, 85::16, 135::16,
                 binary_part(ascii_bin, 0, 188)::binary>>
             )

    zero_adv = <<0::big-unsigned-16, binary_part(ascii_bin, 2, 188)::binary>>

    assert {:error, :malformed} =
             Protocol.decode_event(
               <<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16, 1::8, 500::16, 85::16, 135::16,
                 zero_adv::binary>>
             )

    # Apply proportional fit and confirm W wraps at 4 chars (500 dpt) while i stays on 1 row
    # and display columns remain Unicode columns.
    {wide_state, _} = prompt_state("WWWWWW")
    {wide_state, _output, _model, _lease, _registry} = present(wide_state, 12, 901)

    wide_state =
      GuiActionHandler.dispatch(wide_state, {:agent_prompt_fit, 65_534, 901, 12, 3, metrics})

    wide_projection = PromptProjection.build(wide_state.workspace.agent_ui.panel, 12)
    assert Enum.map(wide_projection.rows, & &1.text) == ["WWWW", "WW"]
    assert wide_projection.columns == 12
    assert {1, 2} == PromptProjection.position(wide_projection, {0, 6})

    {narrow_state, _} = prompt_state(String.duplicate("i", 14))
    {narrow_state, _output, _model, _lease, _registry} = present(narrow_state, 12, 902)

    narrow_state =
      GuiActionHandler.dispatch(narrow_state, {:agent_prompt_fit, 65_534, 902, 12, 3, metrics})

    narrow_projection = PromptProjection.build(narrow_state.workspace.agent_ui.panel, 12)
    assert [_] = narrow_projection.rows
    assert narrow_projection.columns == 12
    assert {0, 14} == PromptProjection.position(narrow_projection, {0, 14})

    # Verify invalid /slash diagnostic stays in exact display columns after proportional wrap.
    {slash_state, _} = prompt_state("/bogus WWWWW")
    {slash_state, _output, _model, _lease, _registry} = present(slash_state, 12, 903)

    slash_state =
      GuiActionHandler.dispatch(slash_state, {:agent_prompt_fit, 65_534, 903, 12, 3, metrics})

    slash_proj = PromptProjection.build(slash_state.workspace.agent_ui.panel, 12)

    {slash_model, _lease} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(slash_state), 12, nil,
        projection: slash_proj,
        submission_owner: PromptInput.current_owner(slash_state),
        presentation_id: 904,
        project_files: [],
        project_root: nil
      )

    assert [%{start_col: 0, end_col: 6}] = slash_model.diagnostic_ranges
  end

  test "fit and scroll decode exact positive retained-presentation targets" do
    assert Protocol.decode_event(<<0x07, 0x66, 65_534::16, 123::64, 12::16, 3::16>>) ==
             {:ok, {:gui_action, {:agent_prompt_fit, 65_534, 123, 12, 3}}}

    assert Protocol.decode_event(<<0x07, 0x67, 65_534::16, 123::64, -9::signed-32>>) ==
             {:ok, {:gui_action, {:agent_prompt_scroll, 65_534, 123, -9}}}

    for payload <- [
          <<1::16, 123::64, 12::16, 3::16>>,
          <<65_534::16, 0::64, 12::16, 3::16>>,
          <<65_534::16, 123::64, 0::16, 3::16>>,
          <<65_534::16, 123::64, 12::16, 0::16>>,
          <<65_534::16, 123::64, 12::16, 3::16, 0>>
        ] do
      assert {:error, :malformed} = Protocol.decode_event(<<0x07, 0x66, payload::binary>>)
    end

    assert {:error, :malformed} =
             Protocol.decode_event(<<0x07, 0x67, 1::16, 123::64, 1::signed-32>>)
  end

  test "queue controls carry the exact displayed draft and active turn into the editor" do
    for {code, kind, offer, expected} <- [{0, :steering, 0, nil}, {1, :follow_up, 76, 76}] do
      packet = <<0x07, 0x6E, 201::64, offer::64, code, 6::16, "record", 7::16, "request", 39::64>>

      assert Protocol.decode_event(packet) ==
               {:ok,
                {:gui_action,
                 {:agent_composer_queue, 201, expected, kind, {"record", "request", 39}}}}
    end

    for {generation, kind, sequence} <- [{0, 0, 39}, {201, 2, 39}, {201, 0, 0}] do
      packet =
        <<0x07, 0x6E, generation::64, 0::64, kind, 6::16, "record", 7::16, "request",
          sequence::64>>

      assert Protocol.decode_event(packet) == {:error, :malformed}
    end
  end

  test "the encoded prompt source lease is registered without a fake WindowTree buffer" do
    {state, regular} = prompt_state("é界abcdef")
    {state, output, model, lease, registry} = present(state, 4, 101)
    refute Map.has_key?(output.windows.map, 65_534)
    assert {:windowed, _rows} = lease.rows
    assert model.text_presentation_id == 101

    assert WindowEncoder.encode_text_presentation(model) ==
             <<Opcodes.gui_text_presentation(), 65_534::16, 101::64>>

    {commands, _cache} = GUI.encode_windows([model], Caches.new())
    assert WindowEncoder.encode_text_presentation(model) in commands
    assert {:ok, registry} = TextPresentations.activate(registry, 65_534, 101)
    reader = TextPresentations.reader(registry)
    assert {:ok, {owner, version}} = Reader.source(reader, 65_534, 101)
    assert owner == state.workspace.agent_ui.panel.prompt_buffer
    assert version == Buffer.version(owner)

    row = Enum.at(model.rows, 1)
    event = event(model, 1, row.row_id, 1)
    assert {:ok, target} = Reader.resolve(reader, event)
    state = Mouse.handle_text_event(state, event, target)
    assert state.workspace.buffers.active == nil
    assert {:handled, state} = AgentPanel.handle_key(state, ?i, 0)
    assert {:handled, state} = AgentPanel.handle_key(state, ?X, 0)
    assert String.contains?(PromptBuffer.input_text(state.workspace.agent_ui), "X")
    assert Buffer.content(regular) == "regular source"
    assert Buffer.cursor(regular) == {0, 0}
  end

  test "a plain GUI click inside the composer keeps Insert and Normal, and collapses Visual" do
    for {before, expected} <- [insert: :insert, normal: :normal, visual: :normal] do
      {state, _regular} = prompt_state("first line\nsecond line")
      {state, _output, model, _lease, registry} = present(state, 20, 301)
      {:ok, registry} = TextPresentations.activate(registry, 65_534, 301)
      reader = TextPresentations.reader(registry)

      state = %{
        state
        | workspace: SessionState.transition_mode(state.workspace, before, mode_state(before))
      }

      row = Enum.at(model.rows, 1)
      event = event(model, 1, row.row_id, 2)
      assert {:ok, target} = Reader.resolve(reader, event)
      clicked = Mouse.handle_text_event(state, event, target)

      assert Minga.Editing.mode(clicked) == expected, "#{before} click"
    end
  end

  test "Send refuses an older displayed conversation even when it reuses the same draft process" do
    {state, _regular} = prompt_state("draft to send")
    {state, runtime, connection, ui} = with_send_owner(state)

    {state, _output, _model, _lease, _registry} = present(state, 20, 201)

    submit = fn accepted ->
      Buffer.insert_text(accepted.workspace.agent_ui.panel.prompt_buffer, "!")
      accepted
    end

    replaced = %{
      connection
      | target: ConnectionTarget.new(self(), "replacement", nil, make_ref())
    }

    replaced_ui = UIState.project_connection(ui, replaced)
    replaced_state = %{state | workspace: SessionState.set_agent_ui(state.workspace, replaced_ui)}

    rejected = PromptInput.submit_displayed(replaced_state, 201, nil, submit)
    assert PromptBuffer.input_text(rejected.workspace.agent_ui) == "draft to send"

    running_agent =
      runtime.state
      |> MingaEditor.Shell.Traditional.State.agent()
      |> MingaEditor.State.Agent.set_status(:thinking)

    running_shell =
      MingaEditor.Shell.Traditional.State.replace_agent(runtime.state, running_agent)

    running_runtime = MingaEditor.Shell.Runtime.install_traditional_state(runtime, running_shell)

    running =
      PromptInput.submit_displayed(%{state | shell_runtime: running_runtime}, 201, nil, submit)

    assert PromptBuffer.input_text(running.workspace.agent_ui) == "draft to send"

    accepted = PromptInput.submit_displayed(state, 201, nil, submit)
    assert PromptBuffer.input_text(accepted.workspace.agent_ui) =~ "!"

    rejected_again = PromptInput.submit_displayed(state, 201, nil, submit)

    assert [_] = :binary.matches(PromptBuffer.input_text(rejected_again.workspace.agent_ui), "!")
  end

  test "Send and Queue reject a presentation after edit+undo aliases Buffer.version" do
    {state, _regular} = prompt_state("draft to send")
    {state, _runtime, _connection, ui} = with_send_owner(state)
    {state, _output, _model, _lease, _registry} = present(state, 20, 201)
    buffer = ui.panel.prompt_buffer
    {version, seq0} = Buffer.sync_revision(buffer)

    :ok = Buffer.break_undo_coalescing(buffer)
    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.undo(buffer)
    {^version, seq_after} = Buffer.sync_revision(buffer)
    assert seq_after > seq0

    dispatch = fn accepted ->
      send(self(), :dispatched)
      accepted
    end

    rejected_send = PromptInput.submit_displayed(state, 201, nil, dispatch)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(rejected_send) ==
             "The draft changed. Review it and send again."

    rejected_queue = PromptInput.queue_displayed(state, 201, nil, dispatch)

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(rejected_queue) ==
             "The draft changed. Review it and send again."

    refute_receive :dispatched
  end

  test "a late parent IME commit can neither refocus a transcript nor write into a different pane" do
    {state, _regular} = prompt_state("parent draft")
    {state, _runtime, _connection, _ui} = with_send_owner(state)
    {state, _output, _model, _lease, _registry} = present(state, 20, 201)
    buffer = state.workspace.agent_ui.panel.prompt_buffer
    Buffer.move_to(buffer, {0, byte_size("parent draft")})
    action = {:subagent_peek_action, :insert_text, 65_534, "201", "日本", {0, 0}}

    blurred_ui = PromptBuffer.set_input_focused(state.workspace.agent_ui, false)
    blurred = %{state | workspace: SessionState.set_agent_ui(state.workspace, blurred_ui)}
    _ = GuiActionHandler.dispatch(blurred, action)
    assert Buffer.content(buffer) == "parent draft"

    opened = GuiActionHandler.dispatch(state, action)
    assert PromptBuffer.input_text(opened.workspace.agent_ui) == "parent draft日本"

    key = "child-1"
    {:ok, %Window{viewport: viewport}} = Windows.fetch(state.workspace.windows, 1)
    peek = Window.new_subagent_peek(2, {1, {state.last_conversation, key}}, viewport)
    {:ok, tree} = MingaEditor.WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)
    windows = Windows.new(tree, 2, 3, Map.put(state.workspace.windows.map, 2, peek))

    inspecting = %{
      state
      | workspace:
          state.workspace
          |> SessionState.set_windows(windows)
          |> SessionState.set_keymap_scope(:subagent_peek)
    }

    _ = GuiActionHandler.dispatch(inspecting, action)
    assert Buffer.content(buffer) == "parent draft日本"
  end

  test "Send refuses absent or obsolete attachment offers before running a slash command" do
    {state, _regular} = prompt_state("/help")
    {state, _runtime, connection, ui} = with_send_owner(state)
    {state, _output, _model, _lease, _registry} = present(state, 20, 201)
    buffer = ui.panel.prompt_buffer
    marker = Buffer.inspection_marker(buffer)

    loading =
      DraftSave.loading({self(), connection.target.session_id}, buffer, make_ref(), marker)

    ready = DraftSave.loaded(loading, 1, marker, nil)
    updated = UIState.project_draft_save(ui, ready)
    state = %{state | workspace: SessionState.set_agent_ui(state.workspace, updated)}
    offer = DraftSave.attachment_offer(ready)

    for stale_offer <- [nil, offer + 1] do
      rejected = GuiActionHandler.dispatch(state, {:agent_composer_submit, 201, stale_offer})
      assert PromptBuffer.input_text(rejected.workspace.agent_ui) == "/help"
      assert Buffer.inspection_marker(buffer) == marker
    end

    accepted = GuiActionHandler.dispatch(state, {:agent_composer_submit, 201, offer})
    assert PromptBuffer.input_text(accepted.workspace.agent_ui) == ""
  end

  test "native Send and Queue reject an earlier presentation even when undo restores its draft version" do
    {state, _regular} = prompt_state("/help")
    {state, _runtime, _connection, ui} = with_send_owner(state)
    {state, _output, _model, _lease, _registry} = present(state, 20, 201)
    buffer = ui.panel.prompt_buffer
    offer = DraftSave.attachment_offer(ui.draft_save)
    version = Buffer.version(buffer)

    :ok = Buffer.break_undo_coalescing(buffer)
    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.undo(buffer)
    assert Buffer.version(buffer) == version

    for action <- [
          {:agent_composer_submit, 201, offer},
          {:agent_composer_queue, 201, offer, :steering, {"fixture-agent", "request", 1}}
        ] do
      rejected = GuiActionHandler.dispatch(state, action)

      assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(rejected) ==
               "The draft changed. Review it and send again."

      assert Buffer.content(buffer) == "/help"
    end

    {fresh, _, _, _, _} = present(state, 20, 202)
    accepted = GuiActionHandler.dispatch(fresh, {:agent_composer_submit, 202, offer})
    assert PromptBuffer.input_text(accepted.workspace.agent_ui) == ""
  end

  test "native Insert and Send accept a fresh receipt but not A after B or after a PID replacement" do
    {a, _source} = prompt_state("/help", rendering: :disabled)
    {a, _runtime, snapshot, a_ui} = with_send_owner(a)
    {a, _output, _model, _lease, _registry} = present(a, 20, 201)
    prior = snapshot.target.session
    a_buffer = a_ui.panel.prompt_buffer
    replacement = start_supervised!(Minga.Test.StubServer)

    insert = fn state, receipt, text ->
      GuiActionHandler.dispatch(
        state,
        {:subagent_peek_action, :insert_text, 65_534, "#{receipt}", text, {0, 0}}
      )
    end

    send_draft = fn state, receipt ->
      GuiActionHandler.dispatch(state, {:agent_composer_submit, receipt, nil})
    end

    reopened =
      Conversations.update(
        a,
        a.last_conversation,
        &Conversation.refresh_session_pid(&1, prior, replacement)
      )

    assert Buffer.content(a_buffer) == "/help"
    assert PromptBuffer.input_text(insert.(reopened, 201, "stale").workspace.agent_ui) == "/help"
    assert PromptBuffer.input_text(send_draft.(reopened, 201).workspace.agent_ui) == "/help"

    b_ui =
      a_ui |> UIState.attach_prompt_buffer(start_supervised!({Buffer, content: "/help"}, id: :b))

    b_snapshot = %{snapshot | target: ConnectionTarget.new(replacement, "b", nil, make_ref())}
    b_ui = UIState.project_connection(b_ui, b_snapshot)
    b_entry = Conversation.new("b", b_ui) |> Conversation.attach(replacement)
    b_window = Window.new_agent_chat(1, "b", a.frontend.terminal_viewport, nil)

    b =
      a
      |> Map.update!(:workspace, &SessionState.replace_window(&1, 1, b_window))
      |> Conversations.open(b_entry)
      |> Conversations.remember("b")
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(b_ui)

    assert PromptBuffer.input_text(insert.(b, 201, "stale").workspace.agent_ui) == "/help"
    assert PromptBuffer.input_text(send_draft.(b, 201).workspace.agent_ui) == "/help"
    assert Buffer.content(a_buffer) == "/help"

    {b, _output, _model, _lease, _registry} = present(b, 20, 203)
    inserted = insert.(b, 203, "fresh")
    assert PromptBuffer.input_text(inserted.workspace.agent_ui) =~ "fresh"

    reset = PromptBuffer.set_prompt_text(inserted.workspace.agent_ui, "/help")
    b = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(inserted, reset)
    {b, _output, _model, _lease, _registry} = present(b, 20, 204)
    assert PromptBuffer.input_text(send_draft.(b, 204).workspace.agent_ui) == ""
    assert Buffer.content(a_buffer) == "/help"
  end

  defp with_send_owner(state) do
    id = state.last_conversation

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(self(), id, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    ui = UIState.project_connection(state.workspace.agent_ui, connection)

    state =
      state
      |> Conversations.update(id, &Conversation.attach(&1, self()))
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)

    {state, state.shell_runtime, connection, ui}
  end

  test "a delayed native focus cannot reclaim a disconnected conversation's retained draft" do
    {state, _} = prompt_state("retained draft")
    {state, _output, model, _lease, registry} = present(state, 8, 101)
    pointer = event(model, 0, hd(model.rows).row_id, 0)
    assert {:ok, target} = Reader.resolve(TextPresentations.reader(registry), pointer)
    id = state.last_conversation
    remote = MingaEditor.State.Conversation.RemoteSession.new("studio", id, :disconnected)

    state =
      state
      |> Conversations.update(id, &Conversation.set_remote_session(&1, remote))
      |> MingaEditor.Commands.Agent.scope_unfocus_input()

    assert PromptInput.focus_presentation(state, 65_534, 101) == state
    assert {:error, :target_mismatch} = PromptInput.focus(state, target)
    refute PromptInput.current_source?(state, target)
    assert PromptBuffer.input_text(state.workspace.agent_ui) == "retained draft"
  end

  test "both prompt focus paths reclaim agent keybindings from a focused tree without replacing the draft" do
    for focus_path <- [:pointer, :presentation] do
      {state, regular} = prompt_state("draft")
      Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 0})
      tree = FileTreeState.open(%FileTreeState{}, ProjectFileTree.new("/project"), nil)

      workspace =
        state.workspace
        |> SessionState.set_file_tree(tree)
        |> SessionState.set_keymap_scope(:file_tree)
        |> SessionState.transition_mode(:normal)

      {state, _output, model, _lease, registry} = present(%{state | workspace: workspace}, 8, 101)

      state =
        case focus_path do
          :pointer ->
            pointer = event(model, 0, hd(model.rows).row_id, 0)
            assert {:ok, target} = Reader.resolve(TextPresentations.reader(registry), pointer)
            Mouse.handle_text_event(state, pointer, target)

          :presentation ->
            PromptInput.focus_presentation(state, 65_534, 101)
        end

      assert state.workspace.keymap_scope == :agent
      refute FileTreeState.focused?(state.workspace.file_tree), "#{focus_path} focus"
      assert FileTreeState.visible?(state.workspace.file_tree)
      assert state.workspace.editing.mode == :normal
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "draft"
      state = MingaEditor.Input.Router.route_key(state, ?i, 0)
      state = MingaEditor.Input.Router.route_key(state, ?X, 0)
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "Xdraft"
      assert Buffer.content(regular) == "regular source"
    end
  end

  test "prompt focus switches to the chat pane and preserves the outgoing cursor error" do
    {state, regular} = prompt_state("draft")
    {:ok, tree} = MingaEditor.WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)

    windows =
      Windows.new(tree, 1, 3, %{
        1 => Window.new(1, regular, 24, 80),
        2 => Window.new_agent_chat(2, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      })

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_buffers(Buffers.set_active_override(state.workspace.buffers, regular))

    {state, _output, model, _lease, registry} = present(%{state | workspace: workspace}, 8, 102)
    pointer = event(model, 0, hd(model.rows).row_id, 0)
    assert {:ok, target} = Reader.resolve(TextPresentations.reader(registry), pointer)

    assert {:ok, %{workspace: %{windows: %{active: 2}}}} = PromptInput.focus(state, target)
    focused = PromptInput.focus_presentation(state, 65_534, 102)
    assert focused.workspace.windows.active == 2

    buffers = Buffers.set_active_override(state.workspace.buffers, nil)
    mismatched = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    assert PromptInput.focus(mismatched, target) == {:error, :cursor_source_mismatch}
    assert PromptInput.focus_presentation(mismatched, 65_534, 102) == mismatched
  end

  test "initial fit accepts a retained generation that cannot scroll, focus, or hit text" do
    {state, _regular} = prompt_state("long enough to wrap")
    ui = UIState.set_input_focused(state.workspace.agent_ui, false)
    state = %{state | workspace: SessionState.set_agent_ui(state.workspace, ui)}

    {model, lease} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), 10, nil,
        presentation_id: 701,
        project_files: [],
        project_root: nil
      )

    registry = TextPresentations.acknowledge(TextPresentations.new(), [lease])
    reader = TextPresentations.reader(registry)
    state = %{state | render: Render.connect_renderer(state.render, self(), reader)}
    assert {:error, :inactive} = Reader.source(reader, 65_534, 701)
    assert {:ok, {owner, _version}} = Reader.retained_source(reader, 65_534, 701)
    assert owner == state.workspace.agent_ui.panel.prompt_buffer
    fitted = PromptInput.fit(state, 65_534, 701, 3, 2)
    assert fitted.workspace.agent_ui.panel.prompt_viewport.fit == {3, 2}
    assert PromptInput.scroll(state, 65_534, 701, 1) == state
    assert PromptInput.focus_presentation(state, 65_534, 701) == state
    pointer = event(model, 0, hd(model.rows).row_id, 1)
    assert {:error, :inactive} = Reader.resolve(reader, pointer)
    registry = TextPresentations.discard(registry, 65_534, 701)

    assert {:error, :unknown} =
             Reader.retained_source(TextPresentations.reader(registry), 65_534, 701)

    assert PromptInput.fit(state, 65_534, 701, 3, 2) == state
  end

  test "unknown, discarded and replacement-owner observations cannot alter a prompt; inactive scrolling remains rejected" do
    {state, _regular} = prompt_state(String.duplicate("x", 60))
    {state, _output, model, lease, registry} = present(state, 10, 201)
    assert PromptInput.fit(state, 65_534, 999, 2, 2) == state
    assert PromptInput.fit(state, 2, 201, 2, 2) == state
    assert PromptInput.scroll(state, 65_534, 999, 20) == state

    replacement = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.set_input_focused(true)
    replaced = %{state | workspace: SessionState.set_agent_ui(state.workspace, replacement)}
    assert PromptInput.fit(replaced, 65_534, 201, 2, 2) == replaced
    assert PromptInput.scroll(replaced, 65_534, 201, 20) == replaced
    row = hd(model.rows)
    pointer = event(model, 0, row.row_id, 1)
    assert {:ok, old_target} = Reader.resolve(TextPresentations.reader(registry), pointer)
    assert PromptInput.focus(replaced, old_target) == {:error, :target_mismatch}
    assert Mouse.handle_text_event(replaced, pointer, old_target) == replaced

    {_model, pending} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), 5, nil,
        presentation_id: 202,
        project_files: [],
        project_root: nil
      )

    registry = TextPresentations.acknowledge(registry, [pending])
    assert {:error, :inactive} = Reader.source(TextPresentations.reader(registry), 65_534, 202)
    fitted = PromptInput.fit(state, 65_534, 202, 2, 2)
    assert fitted.workspace.agent_ui.panel.prompt_viewport.fit == {2, 2}
    assert PromptInput.scroll(state, 65_534, 202, 20) == state

    registry = TextPresentations.discard(registry, 65_534, lease.presentation_id)

    discarded = %{
      state
      | render: Render.connect_renderer(state.render, self(), TextPresentations.reader(registry))
    }

    assert PromptInput.fit(discarded, 65_534, 201, 2, 2) == discarded
    assert PromptInput.scroll(discarded, 65_534, 201, 20) == discarded
  end

  test "advertised row overflow rejects the observation without changing learned fit, live draft or cursor" do
    {state, _regular} = prompt_state("é界 retained draft")
    {state, _output, _model, _lease, _registry} = present(state, 10, 801)
    policy = MingaEditor.Frontend.ResourcePolicy.new(1, 0, 0, 2)
    capabilities = %{state.frontend.capabilities | resource_policy: policy}

    state = %{
      state
      | frontend: MingaEditor.State.Frontend.accept_capabilities(state.frontend, capabilities)
    }

    fitted = GuiActionHandler.dispatch(state, {:agent_prompt_fit, 65_534, 801, 4, 2})
    assert fitted.workspace.agent_ui.panel.prompt_viewport.fit == {4, 2}
    prompt = fitted.workspace.agent_ui.panel.prompt_buffer
    content = Buffer.content(prompt)
    cursor = Buffer.cursor(prompt)
    rejected = GuiActionHandler.dispatch(fitted, {:agent_prompt_fit, 65_534, 801, 3, 3})
    assert rejected == fitted
    assert Buffer.content(prompt) == content
    assert Buffer.cursor(prompt) == cursor
  end

  test "zero or version-zero row policy dimensions remain unadvertised" do
    {state, _regular} = prompt_state("draft")
    {state, _output, _model, _lease, _registry} = present(state, 10, 802)

    for policy <- [
          MingaEditor.Frontend.ResourcePolicy.unadvertised(),
          MingaEditor.Frontend.ResourcePolicy.new(0, 0, 0, 1),
          MingaEditor.Frontend.ResourcePolicy.new(1, 0, 0, 0)
        ] do
      capabilities = %{state.frontend.capabilities | resource_policy: policy}

      scoped = %{
        state
        | frontend: MingaEditor.State.Frontend.accept_capabilities(state.frontend, capabilities)
      }

      fitted = GuiActionHandler.dispatch(scoped, {:agent_prompt_fit, 65_534, 802, 4, 8})
      assert fitted.workspace.agent_ui.panel.prompt_viewport.fit == {4, 8}
    end
  end

  test "redundant agent_prompt_fit with unchanged columns, rows, and wrap metrics queues no render snapshot" do
    {state, _regular} = prompt_state("draft")
    {state, _output, _model, _lease, _registry} = present(state, 10, 305)

    state = %{
      state
      | frontend: %{state.frontend | backend: :port},
        render:
          Render.connect_renderer(
            state.render,
            self(),
            state.render.text_interaction_reader
          )
    }

    assert {:noreply, fitted} =
             MingaEditor.handle_info(
               {:minga_input, {:gui_action, {:agent_prompt_fit, 65_534, 305, 41, 27}}},
               state
             )

    assert fitted.workspace.agent_ui.panel.prompt_viewport.fit == {41, 8}
    assert_received {:"$gen_cast", _snapshot}

    # Repeating the exact same fit through MingaEditor.handle_info/2 leaves state
    # unchanged and queues no renderer snapshot.
    assert {:noreply, ^fitted} =
             MingaEditor.handle_info(
               {:minga_input, {:gui_action, {:agent_prompt_fit, 65_534, 305, 41, 27}}},
               fitted
             )

    refute_received {:"$gen_cast", _snapshot}

    # A changed fit still queues a renderer snapshot.
    assert {:noreply, resized} =
             MingaEditor.handle_info(
               {:minga_input, {:gui_action, {:agent_prompt_fit, 65_534, 305, 50, 27}}},
               fitted
             )

    assert resized.workspace.agent_ui.panel.prompt_viewport.fit == {50, 8}
    assert_received {:"$gen_cast", _snapshot}
  end

  test "fit survives edits to its owner and scrolling is bounded without draft or cursor writes" do
    {state, _regular} = prompt_state(String.duplicate("x", 61))
    prompt = state.workspace.agent_ui.panel.prompt_buffer
    Buffer.move_to(prompt, {0, 61})
    {state, _output, _model, _lease, _registry} = present(state, 10, 301)
    state = GuiActionHandler.dispatch(state, {:agent_prompt_fit, 65_534, 301, 4, 2})
    assert state.workspace.agent_ui.panel.prompt_viewport.fit == {4, 2}
    content = Buffer.content(prompt)
    cursor = Buffer.cursor(prompt)
    reading = GuiActionHandler.dispatch(state, {:agent_prompt_scroll, 65_534, 301, -0x7FFFFFFF})
    assert PromptProjection.build(reading.workspace.agent_ui.panel, 80).scroll == 0
    bottom = GuiActionHandler.dispatch(reading, {:agent_prompt_scroll, 65_534, 301, 0x7FFFFFFF})
    projection = PromptProjection.build(bottom.workspace.agent_ui.panel, 80)
    assert projection.scroll == length(projection.rows) - 2
    assert Buffer.content(prompt) == content
    assert Buffer.cursor(prompt) == cursor
    assert {:handled, edited} = AgentPanel.handle_key(reading, ?Z, 0)
    projection = PromptProjection.build(edited.workspace.agent_ui.panel, 80)
    assert projection.columns == 4
    assert projection.visible_rows == 2
    assert projection.scroll > 0
    assert edited.workspace.agent_ui.panel.prompt_viewport.reading == nil
  end

  test "both frontend horizontal arrow encodings move the prompt and restore follow without inserting private-use characters" do
    for {left, right} <- [{0xF702, 0xF703}, {57_350, 57_351}] do
      text = "é界" <> String.duplicate("x", 40)
      {state, regular} = prompt_state(text)
      prompt = state.workspace.agent_ui.panel.prompt_buffer
      Buffer.move_to(prompt, {0, byte_size(text)})
      {state, _output, _model, _lease, _registry} = present(state, 4, 501)
      state = PromptInput.fit(state, 65_534, 501, 4, 2)
      reading = PromptInput.scroll(state, 65_534, 501, -100)
      assert PromptProjection.build(reading.workspace.agent_ui.panel, 80).scroll == 0
      assert {:handled, moved} = AgentPanel.handle_key(reading, left, 0)
      assert Buffer.cursor(prompt) == {0, byte_size(text) - 1}
      assert moved.workspace.agent_ui.panel.prompt_viewport.reading == nil
      assert PromptProjection.build(moved.workspace.agent_ui.panel, 80).scroll > 0
      assert {:handled, moved} = AgentPanel.handle_key(moved, right, 0)
      assert Buffer.cursor(prompt) == {0, byte_size(text)}
      assert moved.workspace.buffers.active == nil
      assert Buffer.content(prompt) == text
      assert Buffer.content(regular) == "regular source"
    end
  end

  test "drag edge scrolling retains the final source cursor and reveals overflow in either direction" do
    for {direction, row_index, cursor_byte, expected_top} <- [{1, 1, 21, 5}, {-1, 0, 17, 2}] do
      text = String.duplicate("x", 48)
      {state, regular} = prompt_state(text)
      prompt = state.workspace.agent_ui.panel.prompt_buffer
      Buffer.move_to(prompt, {0, 23})
      {state, _output, _model, _lease, _registry} = present(state, 4, 901)
      state = PromptInput.fit(state, 65_534, 901, 4, 2)
      {state, _output, model, _lease, registry} = present(state, 4, 902)
      assert Enum.map(model.rows, & &1.visual_index) == [4, 5]
      reader = TextPresentations.reader(registry)
      press = event(model, 1, Enum.at(model.rows, 1).row_id, 3)
      assert {:ok, target} = Reader.resolve(reader, press)
      state = Mouse.handle_text_event(state, press, target)

      drag = %{
        event(model, row_index, Enum.at(model.rows, row_index).row_id, 1)
        | event_type: :drag,
          scroll_y: direction
      }

      assert {:ok, target} = Reader.resolve(reader, drag)
      state = Mouse.handle_text_event(state, drag, target)
      assert Buffer.cursor(prompt) == {0, cursor_byte}
      assert state.workspace.editing.mode_state.visual_anchor == {0, 23}
      panel = state.workspace.agent_ui.panel

      assert panel.prompt_viewport.reading ==
               {{Buffer.version(prompt), {0, cursor_byte}}, {0, expected_top}}

      projection = PromptProjection.build(panel, 4)
      assert projection.scroll == expected_top

      {next, _lease} =
        PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), 4, nil,
          projection: projection,
          project_files: [],
          project_root: nil
        )

      assert Enum.map(next.rows, & &1.visual_index) == [expected_top, expected_top + 1]
      assert next.geometry.viewport.top == 0
      assert next.geometry.viewport.rows == 2
      assert Buffer.content(prompt) == text
      assert Buffer.content(regular) == "regular source"
    end
  end

  test "retained drag, context and shift selection use the prompt source rather than the active editor buffer" do
    {state, regular} = prompt_state("abcdefghijklm")
    {state, _output, model, _lease, registry} = present(state, 4, 601)
    reader = TextPresentations.reader(registry)
    press = event(model, 0, hd(model.rows).row_id, 1)
    assert {:ok, target} = Reader.resolve(reader, press)
    state = Mouse.handle_text_event(state, press, target)

    drag = %{event(model, 2, Enum.at(model.rows, 2).row_id, 2) | event_type: :drag}
    assert {:ok, target} = Reader.resolve(reader, drag)
    state = Mouse.handle_text_event(state, drag, target)
    assert state.workspace.editing.mode == :visual
    assert state.workspace.editing.mode_state.visual_anchor == {0, 1}
    prompt = state.workspace.agent_ui.panel.prompt_buffer
    assert Buffer.cursor(prompt) == {0, 10}

    context = %{event(model, 1, Enum.at(model.rows, 1).row_id, 1) | button: :right}
    assert {:ok, target} = Reader.resolve(reader, context)
    state = Mouse.handle_text_event(state, context, target)
    assert Buffer.cursor(prompt) == {0, 10}
    assert state.workspace.editing.mode_state.visual_anchor == {0, 1}
    shift = %{context | button: :left, mods: 0x01}
    state = Mouse.handle_text_event(state, shift, target)
    assert Buffer.cursor(prompt) == {0, 5}
    assert state.workspace.editing.mode_state.visual_anchor == {0, 1}

    {selected, _lease} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), 4, nil,
        project_files: [],
        project_root: nil
      )

    assert {selected.selection.start_row, selected.selection.start_col} == {0, 1}
    assert {selected.selection.end_row, selected.selection.end_col} == {1, 2}
    assert state.workspace.buffers.active == nil
    assert Buffer.content(regular) == "regular source"
  end

  test "committed picker ownership suppresses the canonical prompt caret, not its selection" do
    {state, _regular} = prompt_state("composer")
    Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, 4})
    visual = %Minga.Mode.VisualState{visual_type: :char, visual_anchor: {0, 1}}
    state = %{state | workspace: SessionState.transition_mode(state.workspace, :visual, visual)}

    {:ok, opened, _revision} =
      MingaEditor.PickerUI.open_loading(state, MingaEditor.UI.Picker.AgentModelSource)

    assert opened.workspace.agent_ui.panel.input_focused
    input = opened |> Input.from_editor_state() |> MingaEditor.Layout.put()

    {[content], nil, output} =
      MingaEditor.RenderPipeline.Content.build_agent_chat_content(
        input,
        MingaEditor.Layout.get(input)
      )

    [model] = content.models
    assert output.intent.frame.focus_owner.surface == :picker
    refute model.cursor_visible
    assert model.rows != []
    assert model.selection != nil
    assert model.text_presentation_id > 0
  end

  test "model picker activation cannot restore an inactive regular buffer index" do
    {state, regular} = prompt_state("", rendering: :disabled)
    source = MingaEditor.UI.Picker.AgentModelSource
    target = ConnectionTarget.new(self(), "fixture-agent", nil, make_ref())

    connection = %ConnectionSnapshot{
      target: target,
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    ui = UIState.project_connection(state.workspace.agent_ui, connection)

    state =
      state
      |> Conversations.update("fixture-agent", &Conversation.attach(&1, self()))
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)

    {:ok, opened, revision} = MingaEditor.PickerUI.open_loading(state, source)
    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.restore == nil
    selection = MingaAgent.Test.ModelSelectionFixture.selection()

    item = %MingaEditor.UI.Picker.Item{
      id: "selected-route",
      label: "Selected model",
      meta: %{conversation_id: "fixture-agent", target: target, intent: {:model, selection}}
    }

    candidates = MingaEditor.UI.Picker.Candidate.from_items([item])

    assert {:ok, loaded} =
             MingaEditor.PickerUI.apply_fetch_result(
               opened,
               source,
               revision,
               picker.fetch_identity,
               {:ok, [item], candidates, nil}
             )

    selected = MingaEditor.PickerUI.handle_key(loaded, 13, 0)
    assert selected.workspace.keymap_scope == :agent
    assert selected.workspace.buffers.active == nil
    assert selected.shell_runtime.state.modal == :none

    assert selected.shell_runtime.state.notice.message =~
             "Connection action is busy or unavailable"

    assert {:handled, typed} = AgentPanel.handle_key(selected, ?X, 0)
    assert PromptBuffer.input_text(typed.workspace.agent_ui) == "X"
    assert Buffer.content(regular) == "regular source"
  end

  describe "collapsed paste characterwise Visual commands" do
    setup do
      stub(Minga.Clipboard.Mock, :write, fn _ -> :ok end)
      :ok
    end

    test "Esc 0 l v d deletes the whole collapsed paste placeholder, keeps surrounding text intact, and undo restores Tab expansion" do
      state = pasted_prompt_state("before", "one\ntwo\nthree")
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "before\n\0PASTE:0"

      state = press_keys(state, [27, ?0, ?l, ?v])
      {_state, _output, model, _lease, _registry} = present(state, 80, 701)
      assert model.selection.type == :char
      assert {model.selection.start_row, model.selection.start_col} == {1, 0}
      assert {model.selection.end_row, model.selection.end_col} == {1, 18}

      state = press_keys(state, [?d])
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "before\n"
      assert PromptBuffer.prompt_text(state.workspace.agent_ui) == "before\n"

      # Undo restores the intact placeholder at column 0 so Tab still expands it.
      state = press_keys(state, [?u])
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "before\n\0PASTE:0"
      assert {:handled, expanded} = MingaEditor.Input.Scoped.handle_key(state, 9, 0)
      assert PromptBuffer.input_text(expanded.workspace.agent_ui) == "before\none\ntwo\nthree"
    end

    test "Visual delete on a middle paste leaves both before and after text intact and cross-line delete never leaves a broken placeholder" do
      state = pasted_prompt_state("before", "one\ntwo\nthree", "\nafter")
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "before\n\0PASTE:0\nafter"

      # Delete only the middle collapsed paste line via Esc k 0 l v d.
      deleted_middle = press_keys(state, [27, ?k, ?0, ?l, ?v, ?d])
      assert PromptBuffer.input_text(deleted_middle.workspace.agent_ui) == "before\n\nafter"

      # Cross-line Visual delete starting inside the paste and extending up to 'e' in "before".
      up_state = pasted_prompt_state("before", "one\ntwo\nthree", "\nafter")
      deleted_up = press_keys(up_state, [27, ?k, ?0, ?l, ?v, ?k, ?l, ?d])
      assert PromptBuffer.input_text(deleted_up.workspace.agent_ui) == "b\nafter"
      refute String.contains?(PromptBuffer.input_text(deleted_up.workspace.agent_ui), "\0")
    end

    test "Visual change, yank, wrap, and cmd_copy all operate on the whole paste placeholder" do
      # Visual change (Esc 0 l v c + type "fixed") replaces the entire placeholder cleanly.
      changed =
        pasted_prompt_state("before", "one\ntwo\nthree")
        |> press_keys([27, ?0, ?l, ?v, ?c, ?f, ?i, ?x, ?e, ?d])

      assert PromptBuffer.input_text(changed.workspace.agent_ui) == "before\nfixed"

      # Visual yank (Esc 0 l v y) puts the entire placeholder in the unnamed register.
      yanked =
        pasted_prompt_state("before", "one\ntwo\nthree")
        |> press_keys([27, ?0, ?l, ?v, ?y])

      assert MingaEditor.State.Registers.get(yanked.workspace.editing.reg, "") ==
               {"\0PASTE:0", :charwise}

      # cmd_copy over a characterwise Visual selection inside the placeholder copies the whole placeholder.
      selected_for_copy =
        pasted_prompt_state("before", "one\ntwo\nthree")
        |> press_keys([27, ?0, ?l, ?v])

      copied =
        AgentPanel.with_prompt_buffer(selected_for_copy, fn scoped ->
          MingaEditor.Commands.Editing.execute(scoped, :cmd_copy)
        end)

      assert MingaEditor.State.Registers.get(copied.workspace.editing.reg, "") ==
               {"\0PASTE:0", :charwise}

      # Visual wrap (Esc 0 l v ") wraps around the whole placeholder rather than splitting it.
      wrapped =
        pasted_prompt_state("before", "one\ntwo\nthree")
        |> press_keys([27, ?0, ?l, ?v, ?"])

      assert PromptBuffer.input_text(wrapped.workspace.agent_ui) == "before\n\"\0PASTE:0\""
    end

    test "pasting digits right after a collapsed paste falls back without emitting an out-of-range inline object id" do
      state = pasted_prompt_state("", "one\ntwo\nthree", "5551234567")
      assert PromptBuffer.input_text(state.workspace.agent_ui) == "\0PASTE:05551234567"

      {_state, _output, model, _lease, _registry} = present(state, 80, 702)
      assert [row] = model.rows
      assert row.text == "󰆏 [pasted 0 lines]"
      assert row.inline_objects == []

      # Encoding the rendered window must succeed without overflowing the 32-bit inline_object_id field.
      {commands, _cache} = GUI.encode_windows([model], Caches.new())
      assert commands != []
    end
  end

  defp pasted_prompt_state(prefix, paste, suffix \\ nil) do
    {state, _regular} = prompt_state(prefix)
    Buffer.move_to(state.workspace.agent_ui.panel.prompt_buffer, {0, byte_size(prefix)})
    assert {:handled, state} = AgentPanel.handle_paste(state, paste)

    if is_binary(suffix) do
      assert {:handled, state} = AgentPanel.handle_paste(state, suffix)
      state
    else
      state
    end
  end

  defp press_keys(state, keys) do
    Enum.reduce(keys, state, fn cp, acc ->
      assert {:handled, next} = AgentPanel.handle_key(acc, cp, 0)
      next
    end)
  end

  test "chat metadata reads the same immutable prompt projection even after a later source edit" do
    {state, _regular} = prompt_state("a\nb\nc\n")
    {state, output, model, _lease, _registry} = present(state, 4, 401)
    Buffer.insert_text(state.workspace.agent_ui.panel.prompt_buffer, "later edit")

    chat =
      output
      |> MingaEditor.Frontend.Emit.Context.from_input()
      |> MingaEditor.RenderModel.UI.AgentChatBuilder.build()

    assert chat.visible?
    assert chat.prompt == "a\nb\nc\n"
    assert chat.prompt_visible_rows == model.geometry.viewport.rows
    assert chat.prompt_line_count == length(output.prompt.projection.lines)
    assert {chat.prompt_cursor_line, chat.prompt_cursor_col} == output.prompt.projection.cursor
  end

  test "composer_position rejects stale presentation after an edit-and-undo cycle with matching Buffer.version" do
    {state, _regular} = prompt_state("hello world")
    {state, _output, model, _lease, _registry} = present(state, 20, 401)
    prompt_buf = state.workspace.agent_ui.panel.prompt_buffer
    {version, seq1} = Buffer.sync_revision(prompt_buf)
    [row | _] = model.rows

    position = %{
      window_id: 65_534,
      presentation_id: model.text_presentation_id,
      row_index: 0,
      row_id: row.row_id,
      utf16_offset: 3
    }

    assert PromptInput.composer_position(state, position) == {:ok, prompt_buf, {0, 3}}

    :ok = Buffer.break_undo_coalescing(prompt_buf)
    :ok = Buffer.insert_text(prompt_buf, "!")
    :ok = Buffer.undo(prompt_buf)

    assert Buffer.content(prompt_buf) == "hello world"
    assert {^version, seq2} = Buffer.sync_revision(prompt_buf)
    assert seq2 > seq1

    assert PromptInput.composer_position(state, position) == :error

    refused = GuiActionHandler.dispatch(state, {:drop_files, 1, {:text, position}, ["image.png"]})

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(refused) ==
             "The draft position changed. Drop the files again."

    :ok = Events.subscribe(:log_message)
    on_exit(fn -> Events.unsubscribe(:log_message) end)

    refused_data =
      GuiActionHandler.dispatch(
        state,
        {:drop_image_data, 2, {:text, position},
         %{
           media_type: "image/png",
           suggested_name: "shot.png",
           source_label: "Firefox",
           data: @png
         }}
      )

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(refused_data) ==
             "The draft position changed. Drop the image again."

    assert_drop_warning(
      "[agent/warning] Not attached: shot.png from Firefox, because the draft position changed. Drop the image again"
    )

    {fresh_state, _fresh_output, fresh_model, _fresh_lease, _fresh_registry} =
      present(state, 20, 402)

    [fresh_row | _] = fresh_model.rows

    fresh_position = %{
      position
      | presentation_id: fresh_model.text_presentation_id,
        row_id: fresh_row.row_id
    }

    assert PromptInput.composer_position(fresh_state, fresh_position) == {:ok, prompt_buf, {0, 3}}
  end

  defp prompt_state(text, opts \\ []) do
    state = TestHelpers.base_state([content: "regular source"] ++ opts)
    regular = state.workspace.buffers.active
    Buffer.move_to(regular, {0, 0})

    ui =
      %UIState{}
      |> PromptBuffer.ensure()
      |> UIState.toggle()
      |> PromptBuffer.set_prompt_text(text)
      |> PromptBuffer.set_input_focused(true)

    windows =
      Windows.set_map(state.workspace.windows, %{
        1 => Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      })

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_buffers(Buffers.set_active_override(state.workspace.buffers, nil))
      |> SessionState.set_agent_ui(ui)
      |> SessionState.set_keymap_scope(:agent)
      |> SessionState.transition_mode(:insert)

    state = %{state | workspace: workspace}

    state =
      state
      |> Conversations.open(Conversation.new("fixture-agent", ui))
      |> Conversations.remember("fixture-agent")

    {state, regular}
  end

  defp present(state, columns, generation) do
    projection = PromptProjection.build(state.workspace.agent_ui.panel, columns)

    {model, lease} =
      PromptRenderWindow.build_presented(ViewContext.from_editor_state(state), columns, nil,
        projection: projection,
        submission_owner: PromptInput.current_owner(state),
        presentation_id: generation,
        project_files: [],
        project_root: nil
      )

    frame = %PromptFrame{window: model, presentation: lease, projection: projection}
    output = Input.from_editor_state(state) |> Input.record_prompt(frame)
    registry = TextPresentations.acknowledge_output(TextPresentations.new(), output)
    assert {:ok, registry} = TextPresentations.activate(registry, 65_534, generation)

    state = %{
      state
      | render: Render.connect_renderer(state.render, self(), TextPresentations.reader(registry))
    }

    {state, output, model, lease, registry}
  end

  defp mode_state(:visual), do: %Minga.Mode.VisualState{visual_anchor: {0, 0}, visual_type: :char}
  defp mode_state(_mode), do: nil

  defp event(model, index, row_id, utf16) do
    TextEvent.new(%{
      window_id: 65_534,
      presentation_id: model.text_presentation_id,
      row_index: index,
      row_id: row_id,
      utf16_offset: utf16,
      button: :left,
      mods: 0,
      event_type: :press,
      click_count: 1,
      scroll_x: 0,
      scroll_y: 0
    })
  end
end
