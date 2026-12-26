defmodule MingaEditor.Commands.RestartEditorTest do
  @moduledoc false

  # Mutates Application env (:minga, :shutdown_fn and :restart_supported_fn); must not run concurrently.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.CLI
  alias Minga.Command.Parser
  alias Minga.Keymap.Defaults
  alias Minga.Session.RestartTarget
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.MinibufferData
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.Session, as: EditorSessionState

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

  test "Dock launch opening a project from Home restores that project on restart", %{
    tmp_dir: root
  } do
    project_b = Path.join(root, "project_b")
    File.mkdir_p!(Path.join(project_b, ".git"))
    file_b = Path.join(project_b, "hello.txt")
    File.write!(file_b, "hello project b\n")

    session_dir = setup_restart_env!(root, "dock-restart-test")
    ctx = start_editor("hello project b\n", file_path: file_b)
    state = put_project_session(editor_state(ctx), session_dir, project_b)

    _after_restart = BufferManagement.execute(state, :restart_editor)
    assert_received {:shutdown, 75}

    assert {:ok, snapshot} =
             Minga.Session.load(session_dir: session_dir, project_root: project_b)

    assert Enum.any?(snapshot.buffers, &(&1.file == file_b))

    # Simulate the fresh Dock launch restarting with empty args.
    CLI.prepare_startup([], :app)
    assert CLI.startup_directory() == project_b
    assert CLI.startup_project_root() == project_b
    assert CLI.startup_file() == nil
    assert CLI.argv_startup_project_root() == project_b
    assert :none = RestartTarget.take(session_dir: session_dir)
  end

  test "switching from project A to project B reopens project B on restart", %{tmp_dir: root} do
    project_a = Path.join(root, "project_a")
    project_b = Path.join(root, "project_b")
    File.mkdir_p!(Path.join(project_a, ".git"))
    File.mkdir_p!(Path.join(project_b, ".git"))
    file_b = Path.join(project_b, "b.txt")
    File.write!(file_b, "b\n")

    session_dir = setup_restart_env!(root, "switch-restart-test")
    ctx = start_editor("b\n", file_path: file_b)
    state = put_project_session(editor_state(ctx), session_dir, project_b)

    _after_restart = BufferManagement.execute(state, :restart_editor)
    assert_received {:shutdown, 75}

    CLI.prepare_startup([project_a], {:terminal, project_a})
    assert CLI.startup_directory() == project_b
    assert CLI.startup_project_root() == project_b
    assert CLI.argv_startup_project_root() == project_b
  end

  test "restarting from projectless Home clears original CLI project root", %{tmp_dir: root} do
    project_a = Path.join(root, "project_a")
    File.mkdir_p!(Path.join(project_a, ".git"))

    session_dir = setup_restart_env!(root, "home-restart-test")
    ctx = start_editor("")
    state = put_project_session(editor_state(ctx), session_dir, nil)

    _after_restart = BufferManagement.execute(state, :restart_editor)
    assert_received {:shutdown, 75}

    CLI.prepare_startup([project_a], {:terminal, project_a})
    assert CLI.startup_directory() == nil
    assert CLI.startup_project_root() == nil
    assert CLI.startup_file() == nil
    assert CLI.argv_startup_project_root() == nil
  end

  test "source launch via Mix.Tasks.Minga prepares restart target before app.start and preserves it through CLI.main",
       %{tmp_dir: root} do
    project_a = Path.join(root, "project_a")
    project_b = Path.join(root, "project_b")
    File.mkdir_p!(Path.join(project_a, ".git"))
    File.mkdir_p!(Path.join(project_b, ".git"))
    file_b = Path.join(project_b, "b.txt")
    File.write!(file_b, "b\n")

    session_dir = setup_restart_env!(root, "source-restart-test")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("MINGA_LAUNCH_DIR", project_a)

    ctx = start_editor("b\n", file_path: file_b)
    state = put_project_session(editor_state(ctx), session_dir, project_b)

    _after_restart = BufferManagement.execute(state, :restart_editor)
    assert_received {:shutdown, 75}

    test_pid = self()

    assert :ok =
             Mix.Tasks.Minga.run(["+gui", project_a],
               app_start: fn ->
                 send(
                   test_pid,
                   {:before_app_start, CLI.launch(), CLI.startup_project_root(),
                    CLI.startup_directory(), RestartTarget.take(session_dir: session_dir)}
                 )
               end,
               main: &CLI.main/1,
               wait: fn -> :ok end
             )

    assert_received {:before_app_start, {:terminal, ^project_a}, ^project_b, ^project_b, :none}
    assert CLI.startup_directory() == project_b
    assert CLI.startup_project_root() == project_b
    assert CLI.argv_startup_project_root() == project_b
  end

  test "direct CLI.main consumes restart target when prepare_startup did not run", %{
    tmp_dir: root
  } do
    project_a = Path.join(root, "project_a")
    project_b = Path.join(root, "project_b")
    File.mkdir_p!(Path.join(project_a, ".git"))
    File.mkdir_p!(Path.join(project_b, ".git"))

    session_dir = setup_restart_env!(root, "direct-main-restart-test")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    Application.delete_env(:minga, :cli_restart_override)
    assert :ok = RestartTarget.write(project_b, session_dir: session_dir)

    assert :ok = CLI.main([project_a])
    assert CLI.startup_directory() == project_b
    assert CLI.startup_project_root() == project_b
    assert CLI.argv_startup_project_root() == project_b
    assert :none = RestartTarget.take(session_dir: session_dir)
  end

  test "attach launch consumes restart target before app.start while retaining remote attach", %{
    tmp_dir: root
  } do
    project_a = Path.join(root, "project_a")
    project_b = Path.join(root, "project_b")
    File.mkdir_p!(Path.join(project_a, ".git"))
    File.mkdir_p!(Path.join(project_b, ".git"))

    session_dir = setup_restart_env!(root, "attach-restart-test")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("MINGA_LAUNCH_DIR", project_a)
    assert :ok = RestartTarget.write(project_b, session_dir: session_dir)

    test_pid = self()
    attach_args = ["attach", "ssh://devbox/work/app"]

    assert :ok =
             Mix.Tasks.Minga.run(["+gui" | attach_args],
               app_start: fn ->
                 send(
                   test_pid,
                   {:before_app_start, CLI.startup_project_root(), CLI.startup_directory(),
                    RestartTarget.take(session_dir: session_dir)}
                 )
               end,
               main: fn args ->
                 send(
                   test_pid,
                   {:attach_main, args, CLI.startup_project_root(), CLI.startup_directory()}
                 )
               end,
               wait: fn -> :ok end
             )

    assert_received {:before_app_start, ^project_b, ^project_b, :none}
    assert_received {:attach_main, ^attach_args, ^project_b, ^project_b}
    assert {:attach, "ssh://devbox/work/app", _flags} = CLI.parse_args(attach_args)

    assert :ok = RestartTarget.write(nil, session_dir: session_dir)
    assert :ok = CLI.prepare_startup(attach_args, {:terminal, project_a})
    assert CLI.startup_directory() == nil
    assert CLI.startup_project_root() == nil
    assert CLI.argv_startup_project_root() == nil
    assert :none = RestartTarget.take(session_dir: session_dir)
  end

  test "restarting an adopted subfolder inside a Git checkout preserves the subfolder root", %{
    tmp_dir: root
  } do
    repo = Path.join(root, "repo")
    notes = Path.join(repo, "notes")
    File.mkdir_p!(Path.join(repo, ".git"))
    File.mkdir_p!(notes)
    note_file = Path.join(notes, "index.md")
    File.write!(note_file, "notes\n")

    session_dir = setup_restart_env!(root, "subfolder-restart-test")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("MINGA_LAUNCH_DIR", repo)

    ctx = start_editor("notes\n", file_path: note_file)
    state = put_project_session(editor_state(ctx), session_dir, notes)

    _after_restart = BufferManagement.execute(state, :restart_editor)
    assert_received {:shutdown, 75}

    assert {:ok, snapshot} =
             Minga.Session.load(session_dir: session_dir, project_root: notes)

    assert Enum.any?(snapshot.buffers, &(&1.file == note_file))

    test_pid = self()

    assert :ok =
             Mix.Tasks.Minga.run(["+gui", repo],
               app_start: fn ->
                 send(
                   test_pid,
                   {:before_app_start, CLI.startup_directory(), CLI.startup_project_root(),
                    CLI.argv_startup_project_root()}
                 )
               end,
               main: &CLI.main/1,
               wait: fn -> :ok end
             )

    assert_received {:before_app_start, ^notes, ^notes, ^notes}
    assert CLI.startup_directory() == notes
    assert CLI.startup_project_root() == notes
    assert CLI.argv_startup_project_root() == notes

    # Ordinary launches without a restart override still detect the enclosing Git root.
    assert :ok = CLI.prepare_startup([notes], {:terminal, repo})
    assert CLI.startup_directory() == notes
    assert CLI.startup_project_root() == repo
  end

  defp setup_restart_env!(root, instance_id) do
    data_home = Path.join(root, "xdg_data")
    config_home = Path.join(root, "xdg_config")
    File.mkdir_p!(config_home)
    session_dir = Path.join(data_home, "minga/sessions")
    xdg_before = System.get_env("XDG_DATA_HOME")
    xdg_config_before = System.get_env("XDG_CONFIG_HOME")
    launch_dir_before = System.get_env("MINGA_LAUNCH_DIR")
    instance_before = System.get_env("MINGA_RESTART_INSTANCE_ID")
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("XDG_DATA_HOME", data_home)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("XDG_CONFIG_HOME", config_home)
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("MINGA_RESTART_INSTANCE_ID", instance_id)

    cli_keys =
      ~w(start_editor backend minimal_mode safe_mode cli_startup_flags cli_launch cli_restart_override cli_startup_directory cli_startup_file cli_startup_project_root)a

    saved_cli = Map.new(cli_keys, &{&1, Application.fetch_env(:minga, &1)})

    on_exit(fn ->
      restore_env("XDG_DATA_HOME", xdg_before)
      restore_env("XDG_CONFIG_HOME", xdg_config_before)
      restore_env("MINGA_LAUNCH_DIR", launch_dir_before)
      restore_env("MINGA_RESTART_INSTANCE_ID", instance_before)
      restore_app_env(saved_cli)
    end)

    session_dir
  end

  defp put_project_session(state, session_dir, project_root) do
    %FileTreeState{} = current_tree = state.workspace.file_tree
    %EditorSessionState{} = current_session = state.session
    file_tree = %FileTreeState{current_tree | project_root: project_root}

    session = %EditorSessionState{
      current_session
      | session_dir: session_dir,
        project_session?: true
    }

    %{state | session: session, workspace: %{state.workspace | file_tree: file_tree}}
  end

  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_env(key, nil), do: System.delete_env(key)
  # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
  defp restore_env(key, value), do: System.put_env(key, value)

  defp restore_app_env(saved) do
    Enum.each(saved, fn
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      {key, :error} -> Application.delete_env(:minga, key)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      {key, {:ok, value}} -> Application.put_env(:minga, key, value)
    end)
  end

  defp assert_receive_no_shutdown do
    refute_receive {:shutdown, _status}, 100
  end

  defp status_message(state), do: MingaEditor.Shell.Traditional.NoticeWorkflow.message(state)
end
