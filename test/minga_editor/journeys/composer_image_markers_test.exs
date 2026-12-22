defmodule MingaEditor.Journeys.ComposerImageMarkersTest do
  @moduledoc """
  Pasting image file paths into the agent composer attaches the images as numbered markers (#5296).
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Hammox
  import MingaAgent.ArtifactRuntimeCase, only: [start_session_manager: 0]

  alias Minga.Config.Options
  alias Minga.Test.Call
  alias MingaAgent.DraftImages
  alias MingaAgent.Session
  alias Minga.Events.LogMessageEvent
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Traditional.Workflow

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "pixels">>

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    # Clipboard sync is on, the way many people run Vim, so every yank and put
    # below also goes through the system clipboard.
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
        clipboard_server: clipboard
      )

    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)
    send_keys_sync(ctx, "<SPC>av")
    session = await_session(ctx)
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)
    configure_model(ctx)
    %{editor_ctx: ctx, session: session, dir: dir, clipboard: clipboard}
  end

  test "pasting image paths inserts one marker per image, in order, and stores copies", %{
    editor_ctx: ctx,
    dir: dir
  } do
    first = write_png(dir, "first shot.png")
    second = write_png(dir, "second.png")
    send_keys_sync(ctx, "Here is the bug ")

    paste(ctx, "'#{first}'\n#{second}")
    await_markers(ctx, 2)

    images = draft_images(ctx)
    [one, two] = DraftImages.live_ids(images, prompt(ctx))

    assert prompt(ctx) ==
             "Here is the bug " <> DraftImages.marker(one) <> DraftImages.marker(two) <> " "

    assert {:ok, %{number: 1, name: ^first}} = DraftImages.fetch(images, one)
    assert {:ok, %{number: 2, name: ^second}} = DraftImages.fetch(images, two)

    # The copy is what is sent, so the original can go.
    File.rm!(first)
    assert minibuffer(ctx) =~ "Attached 2 images"
    assert_logged(:info, "Attached #{first} as Image 1 · PNG · 14 bytes")
    assert_logged(:info, "Attached #{second} as Image 2 · PNG · 14 bytes")
  end

  test "a file over 5 MB inserts nothing and says why", %{editor_ctx: ctx, dir: dir} do
    big = Path.join(dir, "big.png")
    File.write!(big, @png <> :binary.copy(<<0>>, MingaAgent.ImageInput.max_bytes()))

    paste(ctx, big)

    wait_until(ctx, fn _state -> minibuffer(ctx) =~ "Not attached" end,
      message: "expected the refusal notice"
    )

    assert minibuffer(ctx) =~ "Not attached: big.png is 5.1 MB, the limit is 5 MB"
    assert_logged(:warning, "Not attached: #{big} is 5.1 MB, the limit is 5 MB")
    assert prompt(ctx) == ""
  end

  test "a known image type Minga cannot send inserts nothing and says why", %{
    editor_ctx: ctx,
    dir: dir
  } do
    bmp = Path.join(dir, "notes.bmp")
    File.write!(bmp, "BM......")
    good = write_png(dir, "fine.png")

    paste(ctx, "#{good} #{bmp}")

    wait_until(ctx, fn _state -> minibuffer(ctx) =~ "Not attached" end,
      message: "expected the refusal notice"
    )

    assert minibuffer(ctx) =~ "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image"
    # One line per file, in paste order.
    assert_logged(:warning, "Not attached: #{good}, because another file in the same paste")
    assert_logged(:warning, "Not attached: #{bmp} isn't a PNG, JPEG, GIF or WebP image")
    assert prompt(ctx) == ""
  end

  test "a path that names no file stays ordinary pasted text", %{editor_ctx: ctx, dir: dir} do
    missing = Path.join(dir, "missing.png")
    paste(ctx, missing)

    wait_until(ctx, fn _state -> prompt(ctx) == missing end,
      message: "expected the paste to go in as text"
    )

    assert DraftImages.empty?(draft_images(ctx))
  end

  describe "editing a marker in Normal mode" do
    setup %{editor_ctx: ctx, dir: dir} do
      send_keys_sync(ctx, "ab")
      paste(ctx, write_png(dir, "shot.png"))
      await_markers(ctx, 1)
      [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
      marker = DraftImages.marker(id)
      assert prompt(ctx) == "ab" <> marker <> " "
      send_keys_sync(ctx, "<Esc>")
      %{marker: marker}
    end

    test "h and l step over a marker in one move", %{editor_ctx: ctx, marker: marker} do
      send_keys_sync(ctx, "0l")
      assert cursor(ctx) == {0, 1}
      send_keys_sync(ctx, "l")
      assert cursor(ctx) == {0, 2}
      send_keys_sync(ctx, "l")
      assert cursor(ctx) == {0, 2 + byte_size(marker)}
      send_keys_sync(ctx, "h")
      assert cursor(ctx) == {0, 2}
    end

    test "x takes the whole marker and u brings it back", %{editor_ctx: ctx, marker: marker} do
      send_keys_sync(ctx, "0llx")
      assert prompt(ctx) == "ab "
      send_keys_sync(ctx, "u")
      assert prompt(ctx) == "ab" <> marker <> " "
    end

    test "a Visual selection that touches a marker deletes it whole", %{editor_ctx: ctx} do
      send_keys_sync(ctx, "0lvld")
      assert prompt(ctx) == "a "
    end

    test "dw from the marker takes it", %{editor_ctx: ctx} do
      send_keys_sync(ctx, "0lldw")
      refute DraftImages.markers?(prompt(ctx))
    end

    test "putting a marker already in the message inserts nothing for it", %{
      editor_ctx: ctx,
      marker: marker
    } do
      send_keys_sync(ctx, "0llvyp")
      assert prompt(ctx) == "ab" <> marker <> " "
      assert minibuffer(ctx) =~ "Image 1 is already in this message"
    end

    test "the system clipboard gets the label, and a put still brings the image back", %{
      editor_ctx: ctx,
      clipboard: clipboard,
      marker: marker
    } do
      send_keys_sync(ctx, "0llvd")

      wait_until(ctx, fn _state -> Minga.Clipboard.read(clipboard) == "[Image 1]" end,
        observe: [clipboard],
        message: "expected the clipboard to hold the label"
      )

      send_keys_sync(ctx, "0P")
      assert prompt(ctx) == marker <> "ab "
    end

    test "deleting a marker and putting it elsewhere moves the image", %{
      editor_ctx: ctx,
      marker: marker
    } do
      send_keys_sync(ctx, "0llx0P")
      assert prompt(ctx) == marker <> "ab "
      refute minibuffer(ctx) =~ "already in this message"
    end
  end

  test "an image pasted while the draft is still saving waits and then attaches", %{
    editor_ctx: ctx,
    session: session,
    dir: dir
  } do
    # A save can only start once the saved draft has loaded, and a suspended session never finishes loading it.
    wait_until(ctx, &match?({:ready, _, _}, &1.workspace.agent_ui.draft_save.request),
      message: "expected the saved draft to be loaded"
    )

    :sys.suspend(session)

    try do
      send_keys_sync(ctx, "see ")

      saving? = &match?({:saving, _, _, _, _}, &1.workspace.agent_ui.draft_save.request)
      wait_until(ctx, saving?, message: "expected the typed text to be saving")

      paste(ctx, write_png(dir, "late.png"))

      wait_until(ctx, fn state -> state.workspace.agent_ui.panel.held_image_attaches != [] end,
        message: "expected the image to wait for the save"
      )

      refute minibuffer(ctx) =~ "Not attached"
    after
      :sys.resume(session)
    end

    await_markers(ctx, 1)
    assert DraftImages.labelled(draft_images(ctx), prompt(ctx)) == "see [Image 1] "
  end

  test "a paste in Normal mode goes after the character under the cursor and keeps the rest", %{
    editor_ctx: ctx,
    dir: dir
  } do
    send_keys_sync(ctx, "abcd<Esc>0l")
    paste(ctx, write_png(dir, "middle.png"))
    await_markers(ctx, 1)

    [id] = DraftImages.live_ids(draft_images(ctx), prompt(ctx))
    assert prompt(ctx) == "ab" <> DraftImages.marker(id) <> " cd"
  end

  test "a paste of several images is one undo step", %{editor_ctx: ctx, dir: dir} do
    paste(ctx, "#{write_png(dir, "a.png")} #{write_png(dir, "b.png")}")
    await_markers(ctx, 2)
    send_keys_sync(ctx, "<Esc>u")
    assert prompt(ctx) == ""
  end

  test "the clipboard and history get labels, never the marker character", %{
    editor_ctx: ctx,
    dir: dir
  } do
    send_keys_sync(ctx, "see ")
    paste(ctx, write_png(dir, "a.png"))
    await_markers(ctx, 1)

    ui = editor_state(ctx).workspace.agent_ui
    remembered = PromptBuffer.save_to_history(ui).panel.prompt_history
    assert remembered == ["see [Image 1] "]
  end

  test "a saved draft restores its markers and images", %{editor_ctx: ctx, dir: dir} do
    send_keys_sync(ctx, "see ")
    paste(ctx, write_png(dir, "a.png"))
    await_markers(ctx, 1)

    ui = editor_state(ctx).workspace.agent_ui
    assert {:ok, draft} = PromptBuffer.draft_snapshot(ui, [])
    assert {:ok, encoded} = MingaAgent.DraftSnapshot.encode(draft)
    assert {:ok, decoded} = MingaAgent.DraftSnapshot.decode(encoded)

    fresh = %UIState{}
    assert {:ok, restored} = PromptBuffer.restore_draft(fresh, decoded)
    text = PromptBuffer.input_text(restored)
    assert text == prompt(ctx)
    assert DraftImages.labelled(restored.panel.draft_images, text) == "see [Image 1] "

    # The next image in the restored draft is Image 2, never a reused number.
    assert DraftImages.upcoming_numbers(restored.panel.draft_images, 1) == [2]
  end

  test "a queued message keeps its images and shows their labels", %{
    editor_ctx: ctx,
    session: session,
    dir: dir
  } do
    set_images(ctx, session, true)
    :ok = Session.send_prompt(session, "start")
    await_working(ctx)

    send_keys_sync(ctx, "later ")
    paste(ctx, write_png(dir, "a.png"))
    await_markers(ctx, 1)
    send_key_sync(ctx, 13, 0)

    wait_until(ctx, fn _state -> match?({[], [_]}, Session.get_queued_messages(session)) end,
      observe: [session],
      message: "expected the follow-up to be queued"
    )

    assert {[], [[label, image, _space]]} = Session.get_queued_messages(session)
    assert %ReqLLM.Message.ContentPart{type: :text, text: "later [Image 1]"} = label
    assert %ReqLLM.Message.ContentPart{type: :image, media_type: "image/png"} = image

    Minga.Test.SessionSlowMockProvider.proceed(provider(session))

    wait_until(
      ctx,
      fn _state ->
        Enum.any?(Session.messages(session), &match?({:user, "later [Image 1] ", [_]}, &1))
      end,
      observe: [session],
      message: "expected the queued message to be sent with its image"
    )
  end

  describe "sending" do
    test "a model without image input refuses, names the fix, and keeps the draft", %{
      editor_ctx: ctx,
      dir: dir
    } do
      set_images(ctx, nil, false)
      paste(ctx, write_png(dir, "shot.png"))
      await_markers(ctx, 1)
      draft = prompt(ctx)

      send_key_sync(ctx, 13, 0x08)

      message =
        "Not sent: this model doesn't accept images (1 attached) · SPC a m to change model"

      assert minibuffer(ctx) =~ "Not sent: this model doesn't accept images (1 attached)"
      assert_logged(:warning, message)
      assert prompt(ctx) == draft
    end

    test "the model receives text and images interleaved, and the transcript shows labels", %{
      editor_ctx: ctx,
      session: session,
      dir: dir
    } do
      set_images(ctx, session, true)
      send_keys_sync(ctx, "Compare ")
      paste(ctx, write_png(dir, "a.png"))
      await_markers(ctx, 1)
      send_keys_sync(ctx, "with ")
      paste(ctx, write_png(dir, "b.png"))
      await_markers(ctx, 2)

      send_key_sync(ctx, 13, 0x08)

      wait_until(ctx, fn _state -> prompt(ctx) == "" end,
        message: "expected the message to be sent"
      )

      user =
        Enum.find(Session.messages(session), &match?({:user, _text, _images}, &1)) ||
          flunk("expected a user message with images: #{inspect(Session.messages(session))}")

      assert {:user, "Compare [Image 1] with [Image 2] ", [_, _]} = user
      assert DraftImages.empty?(draft_images(ctx))
    end
  end

  defp set_images(%{editor: editor}, session, images?) do
    selection =
      MingaAgent.Test.ModelSelectionFixture.selection(
        capabilities: %{tools: true, images: images?, streaming: true}
      )

    if session, do: Call.replace_state(session, &%{&1 | model_selection: selection})

    Call.replace_state(editor, fn state ->
      ui = state.workspace.agent_ui
      ui = %{ui | connection: %{ui.connection | model_selection: selection}}
      Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp write_png(dir, name) do
    path = Path.join(dir, name)
    File.write!(path, @png)
    path
  end

  defp paste(%{editor: editor} = ctx, text) do
    send(editor, {:minga_input, {:paste_event, text}})
    _ = editor_state(ctx)
    :ok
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
    state =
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

    MingaEditor.State.Conversations.session(state)
  end

  defp await_working(ctx) do
    wait_until(
      ctx,
      fn state ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

        agent.runtime.status in [:thinking, :tool_executing] and agent.queue_target != nil and
          match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end,
      message: "expected Minga to be working with a saved composer"
    )
  end

  defp provider(session),
    do: Call.state(session).provider |> MingaAgent.Session.ProviderLifecycle.pid()

  defp configure_model(%{editor: editor}) do
    Call.replace_state(editor, fn state ->
      ui = UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp cursor(ctx),
    do: Minga.Buffer.cursor(editor_state(ctx).workspace.agent_ui.panel.prompt_buffer)

  defp draft_images(ctx), do: editor_state(ctx).workspace.agent_ui.panel.draft_images
  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
