defmodule MingaEditor.Extension.SidebarTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CodeLease, InvocationContext, Publication}
  alias MingaEditor.Agent.Tasks.Entry, as: TaskEntry
  alias MingaEditor.Extension.{EditorAPI, PanelOffers, Sidebar, VirtualBuffer}
  alias MingaEditor.Extension.Sidebar.{Entry, Snapshot, View}
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Sidebar, as: SidebarInput
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.{SessionsSidebarWorkflow, SidebarWorkflow}
  alias MingaEditor.State
  alias MingaEditor.Test.SidebarActionProbe
  alias MingaEditor.UI.Picker.{Item, SidebarSource}

  @source {:extension, :sidebar_sdk_test}
  @other {:extension, :sidebar_sdk_other}

  setup do
    pid = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(pid)
    lease = start_supervised!({CodeLease, name: nil})
    modules = [__MODULE__, SidebarActionProbe]
    {:ok, origin} = CodeLease.prepare_publication(@source, modules, host, server: lease)
    :ok = CodeLease.activate_source(@source, modules, server: lease)
    {:ok, other} = CodeLease.prepare_publication(@other, modules, host, server: lease)
    :ok = CodeLease.activate_source(@other, modules, server: lease)
    %{host: host, origin: origin, other: other}
  end

  @doc false
  @spec choose(State.t(), String.t(), map()) :: State.t() | :unhandled
  def choose(state, "activate", %{sidebar_id: id}) do
    :ok = Sidebar.focus(@source, id)
    state
  end

  def choose(state, "toggle", %{sidebar_id: id}) do
    :ok = Sidebar.set_visible(@source, id, false)
    state
  end

  def choose(_state, _action, _context), do: :unhandled

  test "registration, priority, per-source updates and cleanup respect exact ownership", %{
    host: host,
    origin: origin,
    other: other
  } do
    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "outline",
                 display_name: "Outline",
                 visible?: true,
                 priority: 20
               })
    end)

    in_context(other, fn ->
      assert :ok =
               Sidebar.register(@other, %{
                 id: "bookmarks",
                 display_name: "Bookmarks",
                 visible?: true,
                 priority: 10
               })

      assert {:error, {:owned_by, @source}} = Sidebar.set_badge_count(@other, "outline", 2)
      assert {:error, {:owned_by, @source}} = Sidebar.unregister(@other, "outline")
    end)

    assert Enum.map(Sidebar.visible(host), & &1.id) == ["bookmarks", "outline"]
    assert %{id: "bookmarks", focused?: false} = Sidebar.active_left(state(host))

    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "outline",
                 display_name: "Symbols",
                 visible?: true,
                 priority: 20,
                 focused?: true
               })

      assert {:ok, %{visible?: true, focused?: true, badge_count: nil}} =
               Sidebar.state(@source, "outline")

      assert :ok = Sidebar.set_badge_count(@source, "outline", 3)

      assert {:ok, %{visible?: true, focused?: true, badge_count: 3}} =
               Sidebar.state(@source, "outline")

      assert :ok =
               Sidebar.publish_snapshot(@source, "outline",
                 rows: [%{id: "symbol", text: "Symbol", selected?: true}]
               )
    end)

    assert %{display_name: "Symbols", badge_count: 3, snapshot: %{selected_id: "symbol"}} =
             Sidebar.get(host, "outline")

    assert %{id: "outline", focused?: true} = Sidebar.active_left(state(host))

    assert :ok = Publication.retire(origin)
    assert Sidebar.get(host, "outline") == nil
    assert %{id: "bookmarks"} = Sidebar.active_left(state(host))
  end

  test "withdraws a source family and retires its configured replacements", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "provider",
                 display_name: "Provider",
                 visible?: true,
                 action_handler: {__MODULE__, :choose}
               })
    end)

    assert :ok = Sidebar.register(host, :config, %{id: "stock", display_name: "Stock"})
    assert :ok = Sidebar.replace(host, "sessions", "provider")
    assert :ok = Sidebar.unregister_source(host, :config)
    assert Sidebar.get(host, "stock") == nil
    assert %{visible?: false} = Sidebar.get(host, "provider")
    assert Sidebar.replacement(host, "sessions") == nil

    in_context(origin, fn -> assert :ok = Sidebar.unregister_source(@source) end)
    assert Sidebar.get(host, "provider") == nil
  end

  test "validates sidebar metadata and normalizes older SDK snapshot structs", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      for id <- ["file_tree", "sessions", "observatory"] do
        assert {:error, {:reserved_sidebar_id, ^id}} =
                 Sidebar.register(@source, %{id: id, display_name: id})
      end

      assert {:error, {:invalid, :id}} =
               Sidebar.register(@source, %{id: <<"bad", 255>>, display_name: "OK"})

      assert {:error, {:invalid, :display_name}} =
               Sidebar.register(@source, %{id: "bad", display_name: <<"bad", 255>>})

      assert {:error, {:invalid, :preferred_width}} =
               Sidebar.register(@source, %{id: "bad", display_name: "OK", preferred_width: 65_536})

      callback = fn state, _action, _context -> state end

      assert {:error, {:extension_action_handler_requires_mfa, ^callback}} =
               Sidebar.register(@source, %{
                 id: "bad",
                 display_name: "OK",
                 action_handler: callback
               })

      assert {:error, {:action_handler_not_owned, State}} =
               Sidebar.register(@source, %{
                 id: "bad",
                 display_name: "OK",
                 action_handler: {State, :new}
               })

      assert :ok =
               Sidebar.register(@source, %{
                 id: "legacy",
                 display_name: "Legacy",
                 preferred_width: 65_535
               })

      snapshot = Snapshot.new(rows: [%{id: "a", text: "A"}]) |> Map.delete(:controls)
      assert :ok = Sidebar.publish_snapshot(@source, "legacy", snapshot)

      for field <- [:rows, :structural_fingerprint, :selection_fingerprint] do
        assert {:error, {:invalid, :snapshot}} =
                 Sidebar.publish_snapshot(@source, "legacy", Map.delete(snapshot, field))
      end
    end)

    assert %{snapshot: %{rows: [%{id: "a"}], controls: []}} = Sidebar.get(host, "legacy")
  end

  test "preserves action provenance and distinguishes core failure from extension failure", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "outline",
                 display_name: "Outline",
                 visible?: true,
                 action_handler: {SidebarActionProbe, :handle}
               })

      assert :ok =
               Sidebar.register(@source, %{
                 id: "invalid",
                 display_name: "Invalid",
                 action_handler: {SidebarActionProbe, :invalid}
               })
    end)

    assert :ok =
             Sidebar.register(host, :config, %{
               id: "core",
               display_name: "Core",
               action_handler: {SidebarActionProbe, :raise_error}
             })

    state = state(host)

    assert Sidebar.dispatch_action(host, state, "outline", "open", %{row: 1, test_pid: self()}) ==
             state

    assert_received {:sidebar_action_called, "open", %{row: 1, sidebar_id: "outline"},
                     {:ok, @source}}

    assert InvocationContext.current_source() == :none
    assert {:ok, ^state} = Sidebar.invoke(Sidebar.get(host, "invalid"), state, "open", %{})

    assert_raise RuntimeError, "sidebar callback failed", fn ->
      Sidebar.invoke(Sidebar.get(host, "core"), state, "open", %{})
    end
  end

  test "same fingerprints do not alias rows or discard selection-only changes" do
    a = %Snapshot{
      rows: [%{id: "a", text: "Alpha"}, %{id: "b", text: "Beta"}],
      selected_id: "a",
      structural_fingerprint: 42,
      selection_fingerprint: 42
    }

    entry = %Entry{
      source: :config,
      id: "collision",
      display_name: "Collision",
      semantic_kind: "generic"
    }

    first = Entry.publish_snapshot(entry, a)
    second = Entry.publish_snapshot(first, %{a | selected_id: "b"})
    assert first.offer == second.offer
    assert first.row_revision == second.row_revision
    refute first.revision == second.revision
    assert {2, 0} = second.selection

    reordered = Entry.publish_snapshot(second, %{a | rows: Enum.reverse(a.rows)})
    refute reordered.offer == second.offer
    refute reordered.row_revision == second.row_revision
    assert {2, 0} = reordered.selection
  end

  test "retaking the visible rail invalidates its earlier displayed offer", %{host: host} do
    for {id, priority} <- [{"outline", 20}, {"bookmarks", 10}] do
      assert :ok =
               Sidebar.register(host, :config, %{
                 id: id,
                 display_name: id,
                 visible?: true,
                 priority: priority
               })
    end

    assert :ok = Sidebar.focus(host, :config, "outline")
    first = host |> state() |> present()
    {outline, _target} = View.frame(first)
    assert outline.id == "outline"
    assert :ok = Sidebar.focus(host, :config, "bookmarks")
    switched = first |> View.capture() |> present()
    assert %{id: "bookmarks", focused?: true} = Sidebar.active_left(switched)
    assert :ok = Sidebar.focus(host, :config, "outline")
    returned = switched |> View.capture() |> present()
    {entry, _target} = View.frame(returned)
    refute entry.offer == outline.offer

    assert GuiActionHandler.dispatch(returned, {:surface_action, 7, outline.offer, "close", 0}) ==
             returned

    assert %{visible?: true} = Sidebar.get(host, "outline")
    closed = GuiActionHandler.dispatch(returned, {:surface_action, 7, entry.offer, "close", 0})
    assert %{id: "bookmarks", focused?: false} = Sidebar.active_left(closed)
    assert %{visible?: false, focused?: false} = Sidebar.get(host, "outline")
  end

  test "the picker reselects unfocused Sessions and switches to a pointer-only extension", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "outline",
                 display_name: "Outline",
                 pointer_only?: true,
                 action_handler: {__MODULE__, :choose}
               })
    end)

    opened = SessionsSidebarWorkflow.open(state(host))
    released = SessionsSidebarWorkflow.release(opened)
    assert %{id: "sessions", focused?: false} = Sidebar.active_left(released)

    sessions = %Item{id: {:builtin, "sessions"}, label: "Sessions"}
    opened_again = SidebarSource.on_select(sessions, released)
    assert SessionsSidebarWorkflow.focused?(opened_again)

    outline = %Item{id: {@source, "outline"}, label: "Outline"}
    switched = SidebarSource.on_select(outline, opened_again)
    assert %{id: "outline", focused?: true} = Sidebar.active_left(switched)
    refute SessionsSidebarWorkflow.focused?(switched)

    assert {:passthrough, ^switched} =
             MingaEditor.Input.SessionsSidebar.handle_key(switched, ?j, 0)

    assert {:passthrough, ^switched} = SidebarInput.handle_key(switched, ?j, 0)
    assert {:passthrough, ^switched} = SidebarInput.handle_key(switched, ?\s, 0)

    closed = SidebarSource.on_select(outline, switched)
    assert SidebarWorkflow.active_id(closed) == nil
    assert %{visible?: false} = Sidebar.get(host, "outline")
  end

  test "a configured Sessions replacement can delegate a notification to stock", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "project_sessions",
                 display_name: "Project Sessions",
                 action_handler: {__MODULE__, :choose}
               })
    end)

    assert :ok = Sidebar.replace(host, "sessions", "project_sessions")
    alert = <<42::128>>

    task = %TaskEntry{
      pid: self(),
      seq: 1,
      task_id: "other-project",
      title: "Edit in another project",
      started_at: 1,
      changed_at: 1,
      status: :running,
      alert: {:posted, alert}
    }

    state = state(host)
    state = put_in(state.agent_connection.tasks.entries[self()], task)
    after_notification = GuiActionHandler.dispatch(state, {:agent_notification_open, alert})
    assert SessionsSidebarWorkflow.focused?(after_notification)

    assert SessionsSidebarWorkflow.state(after_notification).selected_key ==
             "session:other-project"

    assert %{visible?: false} = Sidebar.get(host, "project_sessions")
  end

  @tag :tmp_dir
  test "opening a file or virtual buffer releases keyboard focus without hiding the rail", %{
    host: host,
    origin: origin,
    tmp_dir: dir
  } do
    path = Path.join(dir, "opened.ex")
    File.write!(path, "one\ntwo\n")

    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: "outline",
                 display_name: "Outline",
                 visible?: true,
                 focused?: true
               })
    end)

    after_open = EditorAPI.open_file(state(host), path)
    assert %{id: "outline", visible?: true, focused?: false} = Sidebar.active_left(after_open)
    assert {:passthrough, ^after_open} = SidebarInput.handle_key(after_open, ?j, 0)

    spec = %VirtualBuffer.Spec{
      key: :diff_view,
      title: "Diff",
      content: "-old\n+new\n",
      activate?: true
    }

    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, "outline") end)

    assert {:ok, updated, diff} =
             in_context(origin, fn -> VirtualBuffer.open(View.capture(after_open), spec) end)

    assert updated.workspace.buffers.active == diff
    assert %{id: "outline", visible?: true, focused?: false} = Sidebar.active_left(updated)
  end

  defp in_context(origin, fun), do: InvocationContext.with_publication(origin.source, origin, fun)

  defp state(host),
    do: TestHelpers.base_state(rendering: :disabled, panel_publication: host) |> View.capture()

  defp present(state) do
    {_entry, target} = View.frame(state)
    PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target))
  end
end
