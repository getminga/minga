defmodule MingaEditor.Extension.VirtualBufferTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.SourceFinalizer
  alias MingaEditor.Extension.VirtualBuffer
  alias MingaEditor.Extension.VirtualBuffer.Decoration
  alias MingaEditor.Extension.VirtualBuffer.Spec
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.BufferLifecycle
  alias MingaEditor.State.Frontend
  alias MingaEditor.Viewport

  setup do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor},
          id: make_ref()
        )
      )

    state = %EditorState{
      effect_scheduler: scheduler,
      frontend: %Frontend{
        port_manager: nil,
        terminal_viewport: Viewport.new(40, 120),
        capabilities: Capabilities.for_backend(:gui)
      },
      workspace: %SessionState{}
    }

    source_a = {:extension, unique_name(:ext_a)}
    source_b = {:extension, unique_name(:ext_b)}

    %{state: state, source_a: source_a, source_b: source_b}
  end

  test "EditorAPI.viewport_cols/1 and gui?/1 reflect frontend state", %{state: state} do
    assert EditorAPI.viewport_cols(state) == 120
    assert EditorAPI.gui?(state)

    tui_state = %{
      state
      | frontend: %Frontend{
          port_manager: nil,
          terminal_viewport: Viewport.new(24, 90),
          capabilities: Capabilities.default()
        }
    }

    assert EditorAPI.viewport_cols(tui_state) == 90
    refute EditorAPI.gui?(tui_state)
  end

  test "open/2 requires an extension source", %{state: state} do
    spec = %Spec{title: "Unowned", content: "hello\n"}
    assert {:error, :source_unavailable} = VirtualBuffer.open(state, spec)
  end

  test "open/2 creates a read-only virtual buffer with compiled decorations and meta", %{
    state: state,
    source_a: source_a
  } do
    spec = %Spec{
      title: "Preview [test]",
      key: :preview,
      filename_hint: "sample.ex",
      content: "added\nremoved\nplain\n",
      decorations: [
        Decoration.highlight({0, 0}, {0, 5}, :diff_added),
        Decoration.highlight({1, 0}, {1, 7}, [fg: 0xFF0000, bold: true], priority: 5),
        Decoration.highlight({2, 0}, {2, 5}, %{fg: 0x00FF00, italic: true}),
        Decoration.annotation(0, "ok", kind: :inline_pill, role: :diff_added),
        Decoration.annotation(1, "!", kind: :gutter_icon, fg: 0xFF5555),
        Decoration.annotation(2, "note", kind: :inline_text, role: :muted),
        Decoration.row_background(0, :diff_added),
        Decoration.row_background(1, 0x112233)
      ],
      cursor: {1, 2},
      meta: %{tag: :initial}
    }

    assert {:ok, updated, pid} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, spec)
             end)

    assert updated.workspace.buffers.active == pid
    assert Buffer.read_only?(pid)
    assert Buffer.buffer_type(pid) == :nofile
    assert Buffer.buffer_name(pid) == "Preview [test]"
    assert Buffer.filetype(pid) == :elixir
    assert Buffer.content(pid) == "added\nremoved\nplain\n"
    assert Buffer.cursor(pid) == {1, 2}

    decs = Buffer.decorations(pid)
    assert Decorations.generated_row_background(decs, 0) != nil
    assert Decorations.generated_row_background(decs, 1) == 0x112233
    assert [_, _, _] = decs.annotations

    assert Enum.any?(decs.annotations, &(&1.kind == :inline_pill and &1.text == "ok"))
    assert Enum.any?(decs.annotations, &(&1.kind == :gutter_icon and &1.text == "!"))
    assert Enum.any?(decs.annotations, &(&1.kind == :inline_text and &1.text == "note"))

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.find(updated, :preview)
           end) == pid

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.get_meta(updated, pid)
           end) == {:ok, %{tag: :initial}}

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.list(updated)
           end) == [{pid, %{tag: :initial}}]
  end

  test "open/2 with activate?: false opens in the background without stealing focus", %{
    state: state,
    source_a: source_a
  } do
    active = start_supervised!({Buffer, content: "user file\n"})
    {state, _reg} = EditorState.register_buffer(state, active, :open)

    spec = %Spec{
      title: "Background",
      key: :bg,
      content: "background content\n",
      activate?: false,
      meta: :bg_meta
    }

    assert {:ok, updated, bg_pid} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, spec)
             end)

    assert updated.workspace.buffers.active == active
    assert bg_pid in updated.workspace.buffers.list
    assert Buffer.content(bg_pid) == "background content\n"
  end

  test "open/2 reuses a keyed buffer when title matches and swaps safely when title changes", %{
    state: state,
    source_a: source_a
  } do
    first_spec = %Spec{
      title: "Report v1",
      key: :report,
      content: "line 1\nline 2\n",
      meta: %{rev: 1}
    }

    assert {:ok, state, pid1} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, first_spec)
             end)

    same_title_spec = %Spec{
      title: "Report v1",
      key: :report,
      content: "line 1 updated\nline 2\n",
      meta: %{rev: 2}
    }

    assert {:ok, state, ^pid1} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, same_title_spec)
             end)

    assert Buffer.content(pid1) == "line 1 updated\nline 2\n"

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.get_meta(state, pid1)
           end) == {:ok, %{rev: 2}}

    renamed_spec = %Spec{
      title: "Report v2",
      key: :report,
      content: "renamed content\n",
      meta: %{rev: 3}
    }

    assert {:ok, state, pid2} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, renamed_spec)
             end)

    refute pid2 == pid1
    refute Process.alive?(pid1)
    assert Process.alive?(pid2)
    assert Buffer.buffer_name(pid2) == "Report v2"
    assert Buffer.content(pid2) == "renamed content\n"

    assert BufferLifecycle.get_owned_virtual_buffer(state.buffer_lifecycle, source_a, pid1) ==
             :error

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.find(state, :report)
           end) == pid2
  end

  test "update/3 preserves cursor and focus when updating in place or swapping title", %{
    state: state,
    source_a: source_a
  } do
    active = start_supervised!({Buffer, content: "active\n"})
    {state, _reg} = EditorState.register_buffer(state, active, :open)

    spec = %Spec{
      title: "Live",
      key: :live,
      content: "alpha\nbeta\ngamma\n",
      cursor: {1, 2},
      activate?: false,
      meta: %{count: 1}
    }

    assert {:ok, state, pid} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, spec)
             end)

    assert {:ok, state, ^pid} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.update(state, :live,
                 content: "alpha\nbeta2\ngamma\n",
                 decorations: [Decoration.row_background(1, :warning)],
                 meta: %{count: 2}
               )
             end)

    assert state.workspace.buffers.active == active
    assert Buffer.cursor(pid) == {1, 2}
    assert Buffer.content(pid) == "alpha\nbeta2\ngamma\n"
    assert Decorations.generated_row_background(Buffer.decorations(pid), 1) != nil

    assert {:ok, state, new_pid} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.update(state, pid, title: "Live Renamed", meta: %{count: 3})
             end)

    refute new_pid == pid
    refute Process.alive?(pid)
    assert state.workspace.buffers.active == active
    assert Buffer.buffer_name(new_pid) == "Live Renamed"
    assert Buffer.content(new_pid) == "alpha\nbeta2\ngamma\n"
    assert Buffer.cursor(new_pid) == {1, 2}

    assert InvocationContext.with_source(source_a, fn ->
             VirtualBuffer.get_meta(state, new_pid)
           end) == {:ok, %{count: 3}}

    assert Decorations.generated_row_background(Buffer.decorations(new_pid), 1) != nil
  end

  test "open/2 and update/3 reject invalid decorations and cursors without crashing or leaking buffers",
       %{state: state, source_a: source_a} do
    invalid_decorations = [
      Decoration.highlight({0, 0}, {0, 1}, :bogus_role),
      Decoration.highlight({0, 0}, {0, 1}, fg: "not_an_rgb_int"),
      Decoration.annotation(0, "x", kind: :bogus_kind),
      Decoration.row_background(0, :bogus_bg),
      {:malformed_decoration}
    ]

    for bad <- invalid_decorations do
      spec = %Spec{title: "Bad", key: :bad, content: "ok\n", decorations: [bad]}

      assert {:error, {:invalid_decoration, _reason}} =
               InvocationContext.with_source(source_a, fn ->
                 VirtualBuffer.open(state, spec)
               end)

      assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.list(state) end) == []
      assert state.workspace.buffers.list == []
    end

    assert {:error, {:invalid_cursor, :bad_cursor}} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, %Spec{
                 title: "BadCursor",
                 content: "ok\n",
                 cursor: :bad_cursor
               })
             end)

    assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.list(state) end) == []

    {:ok, state, pid} =
      InvocationContext.with_source(source_a, fn ->
        VirtualBuffer.open(state, %Spec{
          title: "Good",
          key: :good,
          content: "original\n",
          decorations: [Decoration.row_background(0, 0x223344)]
        })
      end)

    for bad <- invalid_decorations do
      assert {:error, {:invalid_decoration, _reason}} =
               InvocationContext.with_source(source_a, fn ->
                 VirtualBuffer.update(state, pid, content: "changed\n", decorations: [bad])
               end)

      assert Process.alive?(pid)
      assert Buffer.content(pid) == "original\n"
      assert Decorations.generated_row_background(Buffer.decorations(pid), 0) == 0x223344
    end

    assert {:error, {:invalid_cursor, {-1, 0}}} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.update(state, pid, cursor: {-1, 0})
             end)

    assert Process.alive?(pid)
    assert Buffer.content(pid) == "original\n"
  end

  test "open/2 and update/3 reject invalid title and content without crashing caller or leaking buffers",
       %{state: state, source_a: source_a} do
    refute Process.get(:trap_exit)

    for bad_content <- [nil, ["a"], 123] do
      assert {:error, {:invalid_content, ^bad_content}} =
               InvocationContext.with_source(source_a, fn ->
                 VirtualBuffer.open(state, %Spec{title: "BadContent", content: bad_content})
               end)

      assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.list(state) end) == []
      assert state.workspace.buffers.list == []
    end

    for bad_title <- [nil, 123, :bad] do
      assert {:error, {:invalid_title, ^bad_title}} =
               InvocationContext.with_source(source_a, fn ->
                 VirtualBuffer.open(state, %Spec{title: bad_title, content: "ok\n"})
               end)

      assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.list(state) end) == []
      assert state.workspace.buffers.list == []
    end

    {:ok, state, pid} =
      InvocationContext.with_source(source_a, fn ->
        VirtualBuffer.open(state, %Spec{title: "Valid", key: :valid, content: "original\n"})
      end)

    for bad_content <- [5, nil] do
      assert {:error, {:invalid_content, ^bad_content}} =
               InvocationContext.with_source(source_a, fn ->
                 VirtualBuffer.update(state, :valid, content: bad_content)
               end)

      assert Process.alive?(pid)
      assert Buffer.content(pid) == "original\n"
    end

    assert {:error, {:invalid_title, 123}} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.update(state, :valid, title: 123)
             end)

    assert Process.alive?(pid)
    assert Buffer.content(pid) == "original\n"
    assert Buffer.buffer_name(pid) == "Valid"
  end

  test "ownership isolates find/update/close/list across sources", %{
    state: state,
    source_a: source_a,
    source_b: source_b
  } do
    spec = %Spec{title: "Owned by A", key: :shared, content: "a\n", meta: :a}

    assert {:ok, state, pid_a} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.open(state, spec)
             end)

    assert InvocationContext.with_source(source_b, fn -> VirtualBuffer.find(state, :shared) end) ==
             nil

    assert InvocationContext.with_source(source_b, fn -> VirtualBuffer.get_meta(state, pid_a) end) ==
             :error

    assert InvocationContext.with_source(source_b, fn -> VirtualBuffer.list(state) end) == []

    assert {:error, :not_found} =
             InvocationContext.with_source(source_b, fn ->
               VirtualBuffer.update(state, pid_a, content: "hijack\n")
             end)

    assert {:error, :not_found} =
             InvocationContext.with_source(source_b, fn ->
               VirtualBuffer.close(state, pid_a)
             end)

    assert {:ok, state} =
             InvocationContext.with_source(source_a, fn ->
               VirtualBuffer.close(state, :shared)
             end)

    refute Process.alive?(pid_a)

    assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.find(state, :shared) end) ==
             nil
  end

  test "SourceFinalizer.finalize/2 stops and retires only the unloaded source's virtual buffers",
       %{state: state, source_a: source_a, source_b: source_b} do
    {:ok, state, pid_a} =
      InvocationContext.with_source(source_a, fn ->
        VirtualBuffer.open(state, %Spec{title: "A1", key: :one, content: "a\n"})
      end)

    {:ok, state, pid_b} =
      InvocationContext.with_source(source_b, fn ->
        VirtualBuffer.open(state, %Spec{title: "B1", key: :one, content: "b\n"})
      end)

    assert {:ok, finalized} = SourceFinalizer.finalize(state, source_a)

    refute Process.alive?(pid_a)
    assert Process.alive?(pid_b)
    assert InvocationContext.with_source(source_a, fn -> VirtualBuffer.list(finalized) end) == []

    assert [{^pid_b, nil}] =
             InvocationContext.with_source(source_b, fn -> VirtualBuffer.list(finalized) end)
  end

  defp unique_name(prefix),
    do: String.to_atom("#{prefix}_#{System.unique_integer([:positive])}")
end
