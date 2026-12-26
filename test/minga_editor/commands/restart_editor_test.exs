defmodule MingaEditor.Commands.RestartEditorTest do
  @moduledoc false

  # Mutates Application env (:minga, :shutdown_fn and :restart_supported_fn); must not run concurrently.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Command.Parser
  alias Minga.Keymap.Defaults
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.MinibufferData
  alias MingaEditor.State.QuitPrompt

  @moduletag :tmp_dir

  setup do
    previous_shutdown_fn = Application.get_env(:minga, :shutdown_fn)
    previous_restart_supported_fn = Application.get_env(:minga, :restart_supported_fn)
    test_pid = self()

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :shutdown_fn, fn status -> send(test_pid, {:shutdown, status}) end)

    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :restart_supported_fn, fn -> true end)

    on_exit(fn ->
      case previous_shutdown_fn do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        nil -> Application.delete_env(:minga, :shutdown_fn)
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        fun -> Application.put_env(:minga, :shutdown_fn, fun)
      end

      case previous_restart_supported_fn do
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        nil -> Application.delete_env(:minga, :restart_supported_fn)
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        fun -> Application.put_env(:minga, :restart_supported_fn, fun)
      end
    end)

    :ok
  end

  test "SPC q r binds to :restart_editor under quit and :restart parses cleanly" do
    assert Enum.any?(Defaults.all_bindings(), fn
             {[{?q, 0}, {?r, 0}], :restart_editor, "Restart editor"} -> true
             _other -> false
           end)

    assert Parser.parse("restart") == {:restart_editor, []}
  end

  test "clean :restart_editor stops with exit status 75" do
    ctx = start_editor("clean")
    send_keys_sync(ctx, "<SPC>qr")
    assert_received {:shutdown, 75}
  end

  test "clean :restart ex command stops with exit status 75" do
    ctx = start_editor("clean")
    state = editor_state(ctx)
    _state = BufferManagement.execute(state, {:execute_ex_command, {:restart_editor, []}})
    assert_received {:shutdown, 75}
  end

  test "unsupported launcher publishes a notice and does not exit" do
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.put_env(:minga, :restart_supported_fn, fn -> false end)

    ctx = start_editor("clean")
    state = editor_state(ctx)
    updated = BufferManagement.execute(state, :restart_editor)

    refute_received {:shutdown, _status}
    assert status_message(updated) =~ "cannot restart Minga automatically"
    assert status_message(updated) =~ "SPC q q"
  end

  test "dirty buffer opens Restart Minga? prompt with restart choices and click/key actions", %{
    tmp_dir: root
  } do
    path = Path.join(root, "dirty.txt")
    File.write!(path, "original\n")
    ctx = start_editor("original\n", file_path: path)
    send_keys_sync(ctx, "iX<Esc>")

    state = editor_state(ctx)
    prompted = BufferManagement.execute(state, :restart_editor)

    assert %QuitPrompt{origin: :restart, unsaved: 1} = prompt = prompted.session.pending_quit
    assert QuitPrompt.question(prompt) == "Restart Minga? 1 unsaved file"

    data = MinibufferData.from_state(prompted)
    assert data.prompt == "Restart Minga? 1 unsaved file"

    assert Enum.map(data.candidates, & &1.label) == [
             "Save all and restart",
             "Discard and restart",
             "Cancel"
           ]

    assert {:ok, :save} =
             QuitPrompt.resolve_activation(prompt, prompt.generation, "Save all and restart")

    assert {:ok, :discard} =
             QuitPrompt.resolve_activation(prompt, prompt.generation, "Discard and restart")

    assert {:ok, :cancel} = QuitPrompt.resolve_activation(prompt, prompt.generation, "Cancel")

    refute_received {:shutdown, _status}

    cancelled = BufferManagement.execute(prompted, :quit_prompt_cancel)
    assert cancelled.session.pending_quit == nil
    refute_received {:shutdown, _status}

    reprompted = BufferManagement.execute(cancelled, :restart_editor)
    assert %QuitPrompt{origin: :restart} = reprompted.session.pending_quit

    _discarded = BufferManagement.execute(reprompted, :quit_prompt_discard)
    assert_received {:shutdown, 75}
    refute File.read!(path) =~ "X"
  end

  test "save and restart saves dirty buffer before exiting with status 75", %{tmp_dir: root} do
    path = Path.join(root, "save_restart.txt")
    File.write!(path, "hello\n")
    ctx = start_editor("hello\n", file_path: path)
    send_keys_sync(ctx, "iZ<Esc>")

    state = editor_state(ctx)
    prompted = BufferManagement.execute(state, :restart_editor)
    assert %QuitPrompt{origin: :restart} = prompted.session.pending_quit

    _saved = BufferManagement.execute(prompted, :quit_prompt_save)
    assert_receive {:shutdown, 75}
    assert File.read!(path) == "Zhello\n"
    refute Buffer.dirty?(state.workspace.buffers.active)
  end

  test "save failure during restart cancels restart with Restart cancelled message", %{
    tmp_dir: root
  } do
    path = Path.join(root, "conflict.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    buffer = active_buffer(ctx)
    :ok = Buffer.insert_text(buffer, " edited")
    File.write!(path, "external")

    state = editor_state(ctx)
    prompted = BufferManagement.execute(state, :restart_editor)
    failed = BufferManagement.execute(prompted, :quit_prompt_save)

    assert_receive_no_shutdown()
    assert status_message(failed) == "Restart cancelled: conflict.txt: file changed outside Minga"
  end

  defp assert_receive_no_shutdown do
    refute_receive {:shutdown, _status}, 100
  end

  defp status_message(state), do: MingaEditor.Shell.Traditional.NoticeWorkflow.message(state)
end
