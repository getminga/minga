defmodule MingaEditor.FileChangeTest do
  @moduledoc """
  Editor-level file-change behavior.

  These tests assert observable buffer outcomes and the conflict prompt contract. Lower-level save-state and mtime conflict rules live in buffer tests.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled
  alias Minga.FileWatcher
  alias Minga.FileWatcher.ReadyEvent
  alias Minga.Project.FileTree
  alias Minga.Test.Call
  alias Minga.Test.HeadlessPort
  alias MingaEditor.FileWatcherHelpers
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Input.CUA.SpaceLeader
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.TextCommit
  alias MingaEditor.RenderModel.UI.StatusBarBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Conflict
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.Panel.MessageStore

  @tag :tmp_dir
  test "unmodified buffer silently reloads on file change", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "auto.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)

    File.write!(path, "updated externally")
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "updated externally"
    assert notice_message(ctx) =~ "reloaded"
  end

  @tag :tmp_dir
  test "disk notifications reload and report the local file even behind a remote namesake", %{
    tmp_dir: dir
  } do
    path = Path.join(dir, "namesake.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)

    remote =
      start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}},
        id: make_ref()
      )

    Call.replace_state(ctx.editor, fn state ->
      buffers = state.workspace.buffers

      updated = %{buffers | list: [remote | buffers.list], active_index: buffers.active_index + 1}
      %{state | workspace: SessionState.set_buffers(state.workspace, updated)}
    end)

    File.write!(path, "updated externally")
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "updated externally"
    assert BufferProcess.content(remote) == "original"

    assert %{id: id} =
             Enum.find(
               message_store_entries(ctx),
               &(&1.text == "External change detected: namesake.txt")
             )

    assert MessageStore.source(editor_state(ctx).render.message_store, id) == path
  end

  @tag :tmp_dir
  test "clean buffer reloads an atomic same-size replacement with unchanged metadata", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "same-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    atomic_replace(path, "bbbb")
    File.touch!(path, mtime)
    assert %{mtime: ^mtime, size: 4} = File.stat!(path, time: :posix)
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "bbbb"
    assert notice_message(ctx) =~ "reloaded"
  end

  @tag :tmp_dir
  test "clean buffer acknowledges metadata-only drift when content is unchanged", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "same-content.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    File.touch!(path, mtime + 1)
    notify_file_changed(ctx, path)

    assert buffer_content(ctx) == "aaaa"
    assert notice_message(ctx) == nil
    assert Minga.Buffer.State.mtime(Call.state(ctx.buffer)) == mtime + 1
  end

  @tag :tmp_dir
  test "dirty buffer prompts after a metadata-only event when content later changes", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "dirty-after-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)

    File.touch!(path, mtime + 1)
    notify_file_changed(ctx, path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "bbbb")
    notify_file_changed(ctx, path)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
  end

  @tag :tmp_dir
  test "dirty buffer prompts for an atomic same-size replacement with unchanged metadata", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "dirty-same-metadata.txt")
    File.write!(path, "aaaa")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("aaaa", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    atomic_replace(path, "bbbb")
    File.touch!(path, mtime)
    assert %{mtime: ^mtime, size: 4} = File.stat!(path, time: :posix)
    notify_file_changed(ctx, path)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
  end

  # Regression for #3886: a reload that changed the line count left the
  # renderer without line identity, and every later frame was dropped.
  @tag :tmp_dir
  test "a silent reload that changes the line count renders the new lines and undo keeps rendering",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "notes.md")
    File.write!(path, "alpha\nbeta\n")
    ctx = start_editor("alpha\nbeta\n", file_path: path, rendering: :enabled)
    assert_row_contains(ctx, 0, "alpha")

    File.write!(path, "gamma\ndelta\nepsilon\nzeta\n")
    notify_file_changed(ctx, path)

    send_keys_sync(ctx, "u")
    assert_row_contains(ctx, 0, "gamma")
    assert_row_contains(ctx, 3, "zeta")

    send_keys_sync(ctx, "Oinserted<Esc>u")
    assert_row_contains(ctx, 0, "gamma")
  end

  @tag :tmp_dir
  test "a watcher notification renders the conflict with the tree closed and no further input",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "conflict.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, rendering: :enabled)
    send_keys(ctx, "ix<Esc>")
    refute file_tree_open?(ctx)

    File.write!(path, "external change that is longer")
    frame = HeadlessPort.prepare_await(ctx.port)
    send(ctx.editor, {:file_changed_on_disk, path})

    assert {:ok, %{grid: grid}} = HeadlessPort.collect_frame(frame)
    assert Enum.any?(grid, &(Enum.map_join(&1, fn cell -> cell.char end) =~ "[r]eload / [k]eep"))

    assert [%{text: "External change detected: conflict.txt", has_source: true}] =
             Enum.filter(
               message_store_entries(ctx),
               &String.starts_with?(&1.text, "External change detected: ")
             )
  end

  @tag :tmp_dir
  test "pressing r during conflict prompt reloads the buffer", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "resolve_r.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "reloaded content")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?r)

    assert buffer_content(ctx) == "reloaded content"
    assert notice_message(ctx) =~ "reloaded"
    refute conflict_open?(ctx)
  end

  @tag :tmp_dir
  test "pressing k during conflict prompt keeps local edits", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "resolve_k.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ilocal<Esc>")

    File.write!(path, "external modification")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?k)

    assert String.contains?(buffer_content(ctx), "local")
    refute conflict_open?(ctx)
    assert BufferProcess.save(ctx.buffer) == {:error, :file_changed}
  end

  @tag :tmp_dir
  test "missing baseline ignores external create and keeps ordinary save safe", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "created-later.txt")
    ctx = start_editor("", file_path: path)
    send_keys_sync(ctx, "ilocal<Esc>")

    File.write!(path, "external")
    notify_file_changed(ctx, path)

    refute conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "local")
    assert BufferProcess.save(ctx.buffer) == {:error, :file_changed}
    assert File.read!(path) == "external"
  end

  @tag :tmp_dir
  test "failed conflict reload keeps prompt active", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "vanished.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external")
    notify_file_changed(ctx, path)
    File.rm!(path)
    send_key_sync(ctx, ?r)

    assert conflict_open?(ctx)
    assert String.contains?(buffer_content(ctx), "x")
    assert notice_message(ctx) =~ "reload failed"
  end

  @tag :tmp_dir
  test "bulk metadata drift verifies unchanged bytes for clean and dirty buffers", %{
    tmp_dir: tmp_dir
  } do
    clean_path = Path.join(tmp_dir, "bulk-clean.txt")
    File.write!(clean_path, "same")
    %{mtime: clean_mtime} = File.stat!(clean_path, time: :posix)
    clean = start_editor("same", file_path: clean_path)

    File.touch!(clean_path, clean_mtime + 1)
    send(clean.editor, {:file_changed_on_disk, Path.expand(clean_path), :bulk})
    _ = editor_state(clean)

    assert buffer_content(clean) == "same"
    assert notice_message(clean) == nil

    dirty_path = Path.join(tmp_dir, "bulk-dirty.txt")
    File.write!(dirty_path, "same")
    %{mtime: dirty_mtime} = File.stat!(dirty_path, time: :posix)
    dirty = start_editor("same", file_path: dirty_path)
    send_keys_sync(dirty, "ix<Esc>")

    File.touch!(dirty_path, dirty_mtime + 1)
    send(dirty.editor, {:file_changed_on_disk, Path.expand(dirty_path), :bulk})
    _ = editor_state(dirty)

    refute conflict_open?(dirty)
    assert String.contains?(buffer_content(dirty), "x")
  end

  @tag :tmp_dir
  test "delayed hint after newer reload reconciles current disk state", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "stale-reload.txt")
    File.write!(path, "original")
    %{mtime: mtime} = File.stat!(path, time: :posix)
    ctx = start_editor("original", file_path: path)

    atomic_replace(path, "external")
    File.touch!(path, mtime)
    assert File.read!(path) == "external"

    atomic_replace(path, "original")
    File.touch!(path, mtime)
    assert :ok = Minga.Buffer.reload(ctx.buffer)

    send(ctx.editor, {:file_changed_on_disk, Path.expand(path)})
    _ = editor_state(ctx)

    assert buffer_content(ctx) == "original"
    assert notice_message(ctx) == nil
  end

  @tag :tmp_dir
  test "other keys during conflict prompt leave the prompt active", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "ignore.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path)
    send_keys_sync(ctx, "ix<Esc>")

    File.write!(path, "external modification")
    notify_file_changed(ctx, path)
    send_key_sync(ctx, ?j)

    assert conflict_open?(ctx)
  end

  @tag :tmp_dir
  test "a second disk conflict does not overwrite the active conflict modal or its notice", %{
    tmp_dir: tmp_dir
  } do
    path1 = Path.join(tmp_dir, "first.txt")
    path2 = Path.join(tmp_dir, "second.txt")
    File.write!(path1, "one")
    File.write!(path2, "two")

    buf1 = start_supervised!({BufferProcess, file_path: path1}, id: make_ref())
    buf2 = start_supervised!({BufferProcess, file_path: path2}, id: make_ref())
    :ok = Minga.Buffer.insert_text(buf1, " local1")
    :ok = Minga.Buffer.insert_text(buf2, " local2")

    state = %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buf1, list: [buf1, buf2], active_index: 0}
      }
    }

    File.write!(path1, "external one longer")
    File.write!(path2, "external two longer")

    first_state = FileWatcherHelpers.handle_file_change(state, path1)
    assert {:conflict, first_conflict} = first_state.shell_runtime.state.modal
    first_notice = MingaEditor.Shell.Traditional.NoticeWorkflow.message(first_state)
    assert first_notice =~ "first.txt"

    second_state = FileWatcherHelpers.handle_file_change(first_state, path2)
    assert {:conflict, ^first_conflict} = second_state.shell_runtime.state.modal
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(second_state) == first_notice
  end

  @tag :tmp_dir
  test "stale buffer that exits after path lookup leaves state unchanged", %{tmp_dir: tmp_dir} do
    path = Path.expand(Path.join(tmp_dir, "stale.txt"))
    File.write!(path, "external")

    buf =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, :file_path} ->
            GenServer.reply(from, path)
        end
      end)

    state = %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buf, list: [buf], active_index: 0}
      }
    }

    assert ^state = FileWatcherHelpers.handle_file_change(state, path)
  end

  @tag :tmp_dir
  test "authority restore derives open files and expanded project directories", %{tmp_dir: dir} do
    file = Path.join(dir, "open.txt")
    project = Path.join(dir, "project")
    project_file = Path.join(project, "new.ex")
    File.write!(file, "open")
    File.mkdir_p!(project)

    buffer = start_supervised!({BufferProcess, file_path: file}, id: make_ref())
    file_tree = FileTreeState.open(%FileTreeState{}, FileTree.new(project), nil)

    state = %EditorState{
      workspace: %MingaEditor.Session.State{
        buffers: %Buffers{active: buffer, list: [buffer]},
        file_tree: file_tree
      }
    }

    name = :"helper_watcher_#{:erlang.unique_integer([:positive])}"

    watcher =
      start_supervised!(
        {FileWatcher,
         name: name,
         debounce_ms: 10,
         events_registry: :"missing_helper_events_#{:erlang.unique_integer([:positive])}"},
        id: name
      )

    assert ^state =
             EventDispatcher.dispatch(
               state,
               :file_watcher_ready,
               %ReadyEvent{watcher: watcher},
               :message
             )

    watcher_state = Call.state(watcher)
    assert watcher_state.subscriber == self()
    assert watcher_state.intent.files == MapSet.new([file])
    assert watcher_state.intent.project_dirs == MapSet.new([project])

    send(watcher, {:file_event, nil, {project_file, [:created]}})
    Call.state(watcher)
    assert_receive {:file_changed_on_disk, ^project_file}
  end

  @tag :tmp_dir
  test "auto-save file_changed conflict disallows k and resolves on force save", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "autosave-conflict.txt")
    File.write!(path, "before\n")
    ctx = start_editor("before\n", file_path: path)
    send_keys_sync(ctx, "iuser <Esc>")
    File.write!(path, "external\n")

    send(
      ctx.editor,
      {:minga_event, :buffer_save_conflict,
       %Minga.Events.BufferSaveConflictEvent{
         buffer: ctx.buffer,
         path: path,
         reason: :file_changed
       }}
    )

    _ = editor_state(ctx)
    assert conflict_open?(ctx)
    notice = notice_message(ctx)
    assert notice =~ "[f]orce save / [r]eload"
    refute notice =~ "[k]eep"

    send_keys_sync(ctx, "k")
    assert conflict_open?(ctx)
    assert File.read!(path) == "external\n"

    send_keys_sync(ctx, "f")
    refute conflict_open?(ctx)
    assert File.read!(path) == "user before\n"
  end

  @tag :tmp_dir
  test "auto-save deleted conflict allows k without recreating the deleted file on disk", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "autosave-deleted-conflict.txt")
    File.write!(path, "before\n")
    ctx = start_editor("before\n", file_path: path)
    send_keys_sync(ctx, "iuser <Esc>")
    File.rm!(path)

    send(
      ctx.editor,
      {:minga_event, :buffer_save_conflict,
       %Minga.Events.BufferSaveConflictEvent{
         buffer: ctx.buffer,
         path: path,
         reason: :deleted
       }}
    )

    _ = editor_state(ctx)
    assert conflict_open?(ctx)
    assert notice_message(ctx) =~ "[f]orce save / [k]eep"

    send_keys_sync(ctx, "k")
    refute conflict_open?(ctx)
    refute File.exists?(path)
    assert BufferProcess.save_conflict_blocked?(ctx.buffer)
    assert BufferProcess.save(ctx.buffer) == {:error, :file_changed}
    refute File.exists?(path)
  end

  @tag :tmp_dir
  test "a successful force-save command clears its buffer's active conflict", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "forced-save-conflict.txt")
    File.write!(path, "before\n")
    ctx = start_editor("before\n", file_path: path)
    send_keys_sync(ctx, "ilocal <Esc>")
    File.write!(path, "external\n")
    send(ctx.editor, {:file_changed_on_disk, path})
    assert conflict_open?(ctx)

    :ok = Minga.Events.subscribe(:buffer_saved, ctx.events_registry)
    :ok = Minga.API.execute(:force_save, ctx.editor)
    buffer = ctx.buffer
    assert_receive {:minga_event, :buffer_saved, %Minga.Events.BufferEvent{buffer: ^buffer}}

    refute conflict_open?(ctx)
    assert File.read!(path) == "local before\n"
  end

  @tag :tmp_dir
  test "failed reload updates the existing conflict banner in the rendered footer even during macro recording",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "failed-reload-conflict.txt")
    File.write!(path, "before\n")
    ctx = start_editor("before\n", file_path: path)
    send_keys_sync(ctx, "qqilocal <Esc>")
    File.write!(path, "external\n")
    notify_file_changed(ctx, path)
    assert conflict_open?(ctx)
    assert rendered_footer_message(editor_state(ctx)) =~ "[r]eload / [k]eep"

    File.rm!(path)
    send_keys_sync(ctx, "r")
    assert conflict_open?(ctx)

    footer = rendered_footer_message(editor_state(ctx))
    assert footer =~ "reload failed"
    refute footer == "recording @q"

    # Generic agent dismiss cannot hide the live disk conflict.
    unchanged =
      ctx
      |> editor_state()
      |> MingaEditor.Commands.execute(:agent_escape)

    assert {:conflict, _} = unchanged.shell_runtime.state.modal
  end

  test "a live conflict buffer whose call exits keeps the conflict modal and updates its footer" do
    state = "draft" |> start_editor() |> editor_state()

    # Point the conflict at `self()` so `GenServer.call(self(), ...)` exits while `Process.alive?(self())` stays true.
    opened =
      ModalWorkflow.open(state, {:conflict, Conflict.new(self(), "slow.txt")})

    assert {:handled, after_key} = MingaEditor.Input.ConflictPrompt.handle_key(opened, ?f, 0)
    assert {:conflict, %Conflict{buffer: pid}} = after_key.shell_runtime.state.modal
    assert pid == self()
    assert rendered_footer_message(after_key) =~ "conflict check failed"
  end

  @tag :tmp_dir
  test "a second buffer's unresolved conflict waits behind the first conflict and surfaces after it resolves",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "first-conflict.txt")
    path_b = Path.join(tmp_dir, "second-conflict.txt")
    File.write!(path_a, "alpha\n")
    File.write!(path_b, "beta\n")

    ctx = start_editor("alpha\n", file_path: path_a)
    send_keys_sync(ctx, "iA <Esc>")
    assert :ok = MingaEditor.open_file(ctx.editor, path_b)
    buf_b = active_buffer(ctx)
    buf_a = ctx.buffer
    send_keys_sync(ctx, "iB <Esc>")

    # Simulate buffer A hitting external conflict first, then buffer B hitting auto-save conflict.
    File.write!(path_a, "alpha external\n")
    File.write!(path_b, "beta external\n")

    send(
      ctx.editor,
      {:minga_event, :buffer_save_conflict,
       %Minga.Events.BufferSaveConflictEvent{
         buffer: buf_a,
         path: path_a,
         reason: :file_changed
       }}
    )

    state_after_a = editor_state(ctx)
    assert {:conflict, %Conflict{buffer: ^buf_a}} = state_after_a.shell_runtime.state.modal
    assert rendered_footer_message(state_after_a) =~ "first-conflict.txt"

    # Put B into save_conflict_blocked? and emit its BufferSaveConflictEvent while A holds the modal.
    :sys.replace_state(buf_b, &Minga.Buffer.State.block_save_conflict/1)

    send(
      ctx.editor,
      {:minga_event, :buffer_save_conflict,
       %Minga.Events.BufferSaveConflictEvent{
         buffer: buf_b,
         path: path_b,
         reason: :file_changed
       }}
    )

    still_a = editor_state(ctx)
    assert {:conflict, %Conflict{buffer: ^buf_a}} = still_a.shell_runtime.state.modal
    assert rendered_footer_message(still_a) =~ "first-conflict.txt"

    # Resolving A frees the slot and surfaces B's unresolved conflict.
    send_keys_sync(ctx, "f")
    state_after_resolve = editor_state(ctx)
    assert {:conflict, %Conflict{buffer: ^buf_b}} = state_after_resolve.shell_runtime.state.modal
    assert rendered_footer_message(state_after_resolve) =~ "second-conflict.txt"

    # Resolve B cleanly so no conflict remains.
    send_keys_sync(ctx, "f")
    refute conflict_open?(ctx)
  end

  @tag :tmp_dir
  test "retiring a dead conflict with deferred live conflict B consumes keys and pastes without modifying the document or answering B",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "dead-a.txt")
    path_b = Path.join(tmp_dir, "deferred-live-b.txt")
    path_doc = Path.join(tmp_dir, "active-doc.txt")
    File.write!(path_a, "alpha")
    File.write!(path_b, "beta")
    File.write!(path_doc, "doc")

    ctx = start_editor("doc", file_path: path_doc)
    buf_doc = active_buffer(ctx)
    buf_b = start_supervised!({Minga.Buffer.Process, file_path: path_b}, id: :deferred_b)
    doomed_a = start_supervised!({Minga.Buffer.Process, file_path: path_a}, id: :dead_a)

    :ok = Minga.Buffer.insert_text(buf_b, "dirty ")
    File.write!(path_b, "disk beta")
    :sys.replace_state(buf_b, &Minga.Buffer.State.block_save_conflict/1)

    state = editor_state(ctx)

    buffers =
      state.workspace.buffers
      |> Buffers.add_background(buf_b)
      |> Buffers.add_background(doomed_a)

    state = %{
      state
      | workspace:
          state.workspace
          |> SessionState.set_buffers(buffers)
          |> SessionState.transition_mode(:insert)
    }

    state =
      state
      |> ModalWorkflow.open({:conflict, Conflict.new(doomed_a, path_a)})
      |> EditorState.defer_conflict(buf_b, path_b, :file_changed)

    :ok = GenServer.stop(doomed_a)

    # Paste when A is already dead retires A, promotes B, and never leaks pasted text into buf_doc.
    after_paste = Router.route_paste(state, "INJECTED")
    assert {:conflict, %Conflict{buffer: ^buf_b}} = after_paste.shell_runtime.state.modal
    assert rendered_footer_message(after_paste) =~ "deferred-live-b.txt"
    assert Minga.Buffer.content(buf_doc) == "doc"
    assert Minga.Buffer.content(buf_b) == "dirty beta"

    # An insert key or an answer key (?r) meant for A also consumes instead of passing through or reloading B.
    for key <- [?x, ?r] do
      routed = Router.route_key(state, key, 0)
      assert {:conflict, %Conflict{buffer: ^buf_b}} = routed.shell_runtime.state.modal
      assert rendered_footer_message(routed) =~ "deferred-live-b.txt"
      assert Minga.Buffer.content(buf_doc) == "doc"
      assert Minga.Buffer.content(buf_b) == "dirty beta"
    end
  end

  @tag :tmp_dir
  test "when the active conflict buffer dies during an answer key, deferred conflict B takes over without passing through or answering B",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "dying-a.txt")
    path_b = Path.join(tmp_dir, "deferred-b-during-answer.txt")
    path_doc = Path.join(tmp_dir, "doc-during-answer.txt")
    File.write!(path_a, "alpha")
    File.write!(path_b, "beta")
    File.write!(path_doc, "doc")

    ctx = start_editor("doc", file_path: path_doc)
    buf_doc = active_buffer(ctx)
    buf_b = start_supervised!({Minga.Buffer.Process, file_path: path_b}, id: :deferred_b_answer)

    :ok = Minga.Buffer.insert_text(buf_b, "dirty ")
    File.write!(path_b, "disk beta")
    :sys.replace_state(buf_b, &Minga.Buffer.State.block_save_conflict/1)

    # Stay alive past Process.alive?(buf_a) and exit on the first GenServer.call during ?r handling.
    dying_a =
      spawn(fn ->
        receive do
          {:"$gen_call", _from, _req} -> :ok
        end
      end)

    on_exit(fn -> if Process.alive?(dying_a), do: Process.exit(dying_a, :kill) end)

    state = editor_state(ctx)
    buffers = Buffers.add_background(state.workspace.buffers, buf_b)

    state = %{
      state
      | workspace:
          state.workspace
          |> SessionState.set_buffers(buffers)
          |> SessionState.transition_mode(:insert)
    }

    state =
      state
      |> ModalWorkflow.open({:conflict, Conflict.new(dying_a, path_a)})
      |> EditorState.defer_conflict(buf_b, path_b, :file_changed)

    assert Process.alive?(dying_a)

    routed = Router.route_key(state, ?r, 0)
    refute Process.alive?(dying_a)
    assert {:conflict, %Conflict{buffer: ^buf_b}} = routed.shell_runtime.state.modal
    assert rendered_footer_message(routed) =~ "deferred-b-during-answer.txt"
    assert Minga.Buffer.content(buf_b) == "dirty beta"
    assert Minga.Buffer.content(buf_doc) == "doc"

    # A multi-character native text commit stops once ?r promotes B, so ?f never force-saves B.
    committed = TextCommit.handle(state, :ordered, "rf")
    assert {:conflict, %Conflict{buffer: ^buf_b}} = committed.shell_runtime.state.modal
    assert rendered_footer_message(committed) =~ "deferred-b-during-answer.txt"
    assert Minga.Buffer.content(buf_b) == "dirty beta"
    assert File.read!(path_b) == "disk beta"
    assert Minga.Buffer.content(buf_doc) == "doc"
  end

  @tag :tmp_dir
  test "a multi-character native text commit stops at conflict retirement and never force-saves deferred conflict B",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "commit-dead-a.txt")
    path_b = Path.join(tmp_dir, "commit-deferred-b.txt")
    path_doc = Path.join(tmp_dir, "commit-active-doc.txt")
    File.write!(path_a, "alpha")
    File.write!(path_b, "beta")
    File.write!(path_doc, "doc")

    ctx = start_editor("doc", file_path: path_doc)
    buf_doc = active_buffer(ctx)
    buf_b = start_supervised!({Minga.Buffer.Process, file_path: path_b}, id: :commit_deferred_b)
    doomed_a = start_supervised!({Minga.Buffer.Process, file_path: path_a}, id: :commit_dead_a)

    :ok = Minga.Buffer.insert_text(buf_b, "dirty ")
    File.write!(path_b, "disk beta")
    :sys.replace_state(buf_b, &Minga.Buffer.State.block_save_conflict/1)

    state = editor_state(ctx)

    buffers =
      state.workspace.buffers
      |> Buffers.add_background(buf_b)
      |> Buffers.add_background(doomed_a)

    state = %{
      state
      | workspace:
          state.workspace
          |> SessionState.set_buffers(buffers)
          |> SessionState.transition_mode(:insert)
    }

    state =
      state
      |> ModalWorkflow.open({:conflict, Conflict.new(doomed_a, path_a)})
      |> EditorState.defer_conflict(buf_b, path_b, :file_changed)

    :ok = GenServer.stop(doomed_a)

    for text <- ["rf", "xf", "rk"] do
      after_commit = TextCommit.handle(state, :ordered, text)
      assert {:conflict, %Conflict{buffer: ^buf_b}} = after_commit.shell_runtime.state.modal
      assert rendered_footer_message(after_commit) =~ "commit-deferred-b.txt"
      assert Minga.Buffer.content(buf_b) == "dirty beta"
      assert File.read!(path_b) == "disk beta"
      assert Minga.Buffer.content(buf_doc) == "doc"
    end
  end

  @tag :tmp_dir
  test "a multi-character native text commit stops when an open conflict resolves to :none",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "resolve-a.txt")
    path_doc = Path.join(tmp_dir, "resolve-doc.txt")
    File.write!(path_a, "alpha")
    File.write!(path_doc, "doc")

    ctx = start_editor("doc", file_path: path_doc)
    buf_doc = active_buffer(ctx)
    buf_a = start_supervised!({Minga.Buffer.Process, file_path: path_a}, id: :resolve_a)

    :ok = Minga.Buffer.insert_text(buf_a, "dirty ")
    File.write!(path_a, "disk alpha")
    :sys.replace_state(buf_a, &Minga.Buffer.State.block_save_conflict/1)

    state = editor_state(ctx)
    buffers = Buffers.add_background(state.workspace.buffers, buf_a)

    state = %{
      state
      | workspace:
          state.workspace
          |> SessionState.set_buffers(buffers)
          |> SessionState.transition_mode(:insert)
    }

    state = ModalWorkflow.open(state, {:conflict, Conflict.new(buf_a, path_a)})

    after_commit = TextCommit.handle(state, :ordered, "kx")
    assert after_commit.shell_runtime.state.modal == :none
    assert Minga.Buffer.content(buf_a) == "dirty alpha"
    assert File.read!(path_a) == "disk alpha"
    assert Minga.Buffer.content(buf_doc) == "doc"
  end

  @tag :tmp_dir
  test "a space-leader chord stops before replaying its second key when space retires dead conflict A",
       %{tmp_dir: tmp_dir} do
    path_a = Path.join(tmp_dir, "chord-dead-a.txt")
    path_b = Path.join(tmp_dir, "chord-deferred-b.txt")
    path_doc = Path.join(tmp_dir, "chord-active-doc.txt")
    File.write!(path_a, "alpha")
    File.write!(path_b, "beta")
    File.write!(path_doc, "doc")

    ctx = start_editor("doc", file_path: path_doc, editing_model: :cua)
    buf_doc = active_buffer(ctx)
    buf_b = start_supervised!({Minga.Buffer.Process, file_path: path_b}, id: :chord_deferred_b)
    doomed_a = start_supervised!({Minga.Buffer.Process, file_path: path_a}, id: :chord_dead_a)

    :ok = Minga.Buffer.insert_text(buf_b, "dirty ")
    File.write!(path_b, "disk beta")
    :sys.replace_state(buf_b, &Minga.Buffer.State.block_save_conflict/1)

    state =
      ctx
      |> editor_state()
      |> SpaceLeader.handle_gesture(:begin)

    buffers =
      state.workspace.buffers
      |> Buffers.add_background(buf_b)
      |> Buffers.add_background(doomed_a)

    state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    state =
      state
      |> ModalWorkflow.open({:conflict, Conflict.new(doomed_a, path_a)})
      |> EditorState.defer_conflict(buf_b, path_b, :file_changed)

    :ok = GenServer.stop(doomed_a)

    after_chord = SpaceLeader.handle_gesture(state, {:chord, ?f, 0})

    assert {:conflict, %Conflict{buffer: ^doomed_a}} = after_chord.shell_runtime.state.modal
    assert Minga.Buffer.content(buf_b) == "dirty beta"
    assert File.read!(path_b) == "disk beta"
    assert Minga.Buffer.content(buf_doc) == "doc"
  end

  defp rendered_footer_message(state) do
    state
    |> StatusBarData.from_state()
    |> StatusBarBuilder.build(state.appearance.theme)
    |> then(& &1.data.message)
  end

  defp atomic_replace(path, content) do
    replacement = path <> ".replacement"
    File.write!(replacement, content)
    File.rename!(replacement, path)
  end

  defp notify_file_changed(ctx, path) do
    send(ctx.editor, {:file_changed_on_disk, Path.expand(path)})
    _ = editor_state(ctx)
    :ok
  end
end
