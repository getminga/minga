defmodule MingaEditor.Journeys.ComposerImageMarkersTest do
  @moduledoc """
  Pasting image file paths into the agent composer attaches the images as numbered markers (#5296).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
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

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)
    send_keys_sync(ctx, "<SPC>av")
    session = await_session(ctx)
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)
    configure_model(ctx)
    %{editor_ctx: ctx, session: session, dir: dir}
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

  test "a path that names no file stays ordinary pasted text", %{editor_ctx: ctx, dir: dir} do
    missing = Path.join(dir, "missing.png")
    paste(ctx, missing)

    wait_until(ctx, fn _state -> prompt(ctx) == missing end,
      message: "expected the paste to go in as text"
    )

    assert DraftImages.empty?(draft_images(ctx))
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
        max_attempts: 500,
        interval_ms: 20,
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

    if session, do: :sys.replace_state(session, &%{&1 | model_selection: selection})

    :sys.replace_state(editor, fn state ->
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
      max_attempts: 500,
      interval_ms: 20,
      message: "expected #{count} image markers in the composer"
    )
  end

  # *Messages* lines arrive as log events; other tests log too, so look for this one.
  defp assert_logged(level, expected) do
    receive do
      {:minga_event, :log_message, %LogMessageEvent{text: text, level: ^level}} ->
        if String.contains?(text, expected), do: text, else: assert_logged(level, expected)
    after
      2_000 -> flunk("expected a #{level} *Messages* line containing #{inspect(expected)}")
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
        max_attempts: 500,
        interval_ms: 20,
        message: "expected SPC a v to attach a running session with its draft loaded"
      )

    MingaEditor.State.Conversations.session(state)
  end

  defp configure_model(%{editor: editor}) do
    :sys.replace_state(editor, fn state ->
      ui = UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp draft_images(ctx), do: editor_state(ctx).workspace.agent_ui.panel.draft_images
  defp prompt(ctx), do: PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)
end
