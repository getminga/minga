defmodule MingaEditor.Extension.SidebarTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.Snapshot
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.Test.SidebarActionProbe

  defmodule ScheduleWorker do
    @behaviour MingaEditor.Extension.AsyncJob.Handler

    @impl true
    def run(%{notify: bin, tag: tag}) do
      send(:erlang.binary_to_term(bin), {:sidebar_async_job_ran, tag, self()})
      {:ok, tag}
    end

    @impl true
    def on_result(state, _outcome, _args), do: state
  end

  defmodule ScheduleHandler do
    @spec schedule(MingaEditor.State.t(), String.t(), map()) ::
            {:schedule, MingaEditor.State.t(), AsyncJob.t()}
    def schedule(state, "run_job", %{notify: notify, tag: tag}) do
      {:ok, job} =
        AsyncJob.propose(state, ScheduleWorker, %{notify: notify, tag: tag}, scope: :none)

      {:schedule, state, job}
    end

    @spec invalid_schedule(MingaEditor.State.t(), String.t(), map()) ::
            {:schedule, MingaEditor.State.t(), :not_a_job}
    def invalid_schedule(state, "run_job", _context) do
      {:schedule, state, :not_a_job}
    end
  end

  defmodule FocusHandler do
    @spec activate(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
    def activate(state, "activate", %{sidebar_id: id}) do
      table = Sidebar.table_for(state)
      entry = Sidebar.get(table, id)
      :ok = Sidebar.focus(table, entry.source, id)
      state
    end
  end

  defmodule DecliningHandler do
    @spec reveal(MingaEditor.State.t(), String.t(), map()) :: :unhandled
    def reveal(_state, "reveal", %{item_id: "session:other-project", origin: :notification}),
      do: :unhandled

    def reveal(_state, "toggle", _context), do: :unhandled
  end

  setup do
    table = Module.concat(__MODULE__, "Table#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table})
    %{table: table}
  end

  test "a hand-built editor state reads no sidebars and cannot register one without a table" do
    state = %MingaEditor.State{workspace: %MingaEditor.Session.State{}}
    table = Sidebar.table_for(state)

    assert Sidebar.visible(table) == []

    assert_raise ArgumentError, ~r/Pass sidebar_registry: table/, fn ->
      Sidebar.register(table, {:extension, :alpha}, %{id: "outline", display_name: "Outline"})
    end
  end

  test "a restarted registry does not notify its previous recipient", %{table: table} do
    source = {:extension, :alpha}
    attrs = %{id: "outline", display_name: "Outline"}

    assert :ok = stop_supervised(table)
    start_supervised!({Sidebar, name: table, notify: self()})
    assert :ok = Sidebar.register(table, source, attrs)
    assert_received {:sidebar_changed, ^table}

    assert :ok = stop_supervised(table)
    start_supervised!({Sidebar, name: table})
    assert :ok = Sidebar.register(table, source, attrs)
    refute_received {:sidebar_changed, ^table}
  end

  test "registers visible sidebars ordered by priority", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline",
               display_name: "Outline",
               priority: 20,
               preferred_width: 24,
               visible?: true,
               semantic_kind: "generic_tree",
               icon: "list.bullet"
             })

    assert :ok =
             Sidebar.register(table, {:extension, :beta}, %{
               id: "bookmarks",
               display_name: "Bookmarks",
               priority: 10,
               visible?: true
             })

    assert Enum.map(Sidebar.visible(table), & &1.id) == ["bookmarks", "outline"]
  end

  test "rejects a sidebar id that is not valid UTF-8, since frontends refuse a frame carrying one",
       %{table: table} do
    assert {:error, {:invalid, :id}} =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: <<"outline", 0xFF>>,
               display_name: "Outline",
               visible?: true
             })

    assert Sidebar.visible(table) == []

    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline é",
               display_name: <<"Outline", 0xFF>>
             })
  end

  test "rejects reserved built-in sidebar ids from extension sources", %{table: table} do
    assert {:error, {:reserved_sidebar_id, "file_tree"}} =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "file_tree",
               display_name: "File Tree"
             })
  end

  test "rejects duplicate sidebar ids from different sources", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline",
               display_name: "Outline"
             })

    assert {:error, {:duplicate_sidebar_id, "outline", {:extension, :alpha}}} =
             Sidebar.register(table, {:extension, :beta}, %{id: "outline", display_name: "Other"})
  end

  test "allows the owning source to replace and remove its sidebar", %{table: table} do
    source = {:extension, :alpha}
    assert :ok = Sidebar.register(table, source, %{id: "outline", display_name: "Outline"})

    assert :ok =
             Sidebar.register(table, source, %{
               id: "outline",
               display_name: "Symbols",
               visible?: true
             })

    assert %{display_name: "Symbols", visible?: true} = Sidebar.get(table, "outline")
    assert :ok = Sidebar.unregister(table, source, "outline")
    assert Sidebar.get(table, "outline") == nil
  end

  test "publishes snapshots without changing registration metadata", %{table: table} do
    source = {:extension, :alpha}
    rows = [%{id: "a", text: "alpha"}, %{id: "b", text: "beta", selected?: true}]

    assert :ok = Sidebar.register(table, source, %{id: "outline", display_name: "Outline"})
    assert :ok = Sidebar.publish_snapshot(table, source, "outline", rows: rows)

    assert %{display_name: "Outline", snapshot: %Snapshot{rows: ^rows, selected_id: "b"}} =
             Sidebar.get(table, "outline")
  end

  test "active_left prefers focused visible sidebars before priority fallback", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline",
               display_name: "Outline",
               priority: 10,
               visible?: true,
               focused?: false
             })

    assert :ok =
             Sidebar.register(table, {:extension, :beta}, %{
               id: "bookmarks",
               display_name: "Bookmarks",
               priority: 20,
               visible?: true,
               focused?: true
             })

    assert %{id: "bookmarks"} = Sidebar.active_left(table)
  end

  test "focus_left makes one visible left sidebar active", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline",
               display_name: "Outline",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, {:extension, :beta}, %{
               id: "bookmarks",
               display_name: "Bookmarks",
               priority: 20,
               visible?: true,
               focused?: false
             })

    assert :ok = Sidebar.focus_left(table, "bookmarks")

    refute Sidebar.get(table, "outline").focused?
    assert Sidebar.get(table, "bookmarks").focused?
    assert %{id: "bookmarks"} = Sidebar.active_left(table)
  end

  test "source cleanup removes only matching source sidebars", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, :alpha}, %{
               id: "outline",
               display_name: "Outline"
             })

    assert :ok =
             Sidebar.register(table, {:extension, :beta}, %{
               id: "bookmarks",
               display_name: "Bookmarks"
             })

    assert :ok = Sidebar.unregister_source(table, {:extension, :alpha})

    assert Sidebar.get(table, "outline") == nil
    assert %{id: "bookmarks"} = Sidebar.get(table, "bookmarks")
  end

  test "dispatches extension MFAs with the owning source installed", %{table: table} do
    source = activate_source(SidebarActionProbe)
    state = base_state()

    assert :ok =
             Sidebar.register(table, source, %{
               id: "outline",
               display_name: "Outline",
               action_handler: {SidebarActionProbe, :handle}
             })

    assert Sidebar.dispatch_action(table, state, "outline", "open", %{
             row: 1,
             test_pid: self()
           }) == state

    assert_receive {:sidebar_action_called, "open",
                    %{row: 1, sidebar_id: "outline", test_pid: test_pid}, {:ok, ^source}}

    assert test_pid == self()
    assert InvocationContext.current_source() == :none
  end

  test "a Sessions replacement supplied by an extension can delegate a task notification to stock",
       %{table: table} do
    source = activate_source(DecliningHandler)
    alert = <<42::128>>
    pid = self()
    now = System.os_time(:millisecond)

    task = %Entry{
      pid: pid,
      seq: 1,
      task_id: "other-project",
      title: "Edit in another project",
      started_at: now,
      changed_at: now,
      status: :running,
      alert: {:posted, alert}
    }

    state = %{base_state() | extension_surfaces: ExtensionSurfaces.new(sidebar_registry: table)}
    state = put_in(state.agent_connection.tasks.entries[pid], task)

    assert {:error, :unsupported_sidebar_slot} =
             Sidebar.replace(table, "file_tree", "custom_sessions")

    assert :ok = Sidebar.replace(table, "sessions", "custom_sessions")
    assert Sidebar.replacement(table, "sessions") == nil
    assert SessionsSidebarWorkflow.focused?(SessionsSidebarWorkflow.toggle(state))

    assert :ok =
             Sidebar.register(table, source, %{
               id: "custom_sessions",
               display_name: "Custom Sessions",
               action_handler: {DecliningHandler, :reveal}
             })

    assert %{id: "custom_sessions"} = Sidebar.replacement(table, "sessions")

    after_notification = GuiActionHandler.dispatch(state, {:agent_notification_open, alert})

    assert SessionsSidebarWorkflow.focused?(after_notification)

    assert SessionsSidebarWorkflow.state(after_notification).selected_key ==
             "session:other-project"

    after_toggle = SessionsSidebarWorkflow.toggle(after_notification)
    refute SessionsSidebarWorkflow.state(after_toggle).visible?
  end

  test "selecting the Sessions replacement by name after a stock reveal refreshes the visible sidebar",
       %{table: table} do
    parent = self()
    id = "project_sessions"
    state = %{base_state() | extension_surfaces: ExtensionSurfaces.new(sidebar_registry: table)}

    assert :ok =
             Sidebar.register(table, :config, %{
               id: id,
               display_name: "Project Sessions",
               action_handler: fn
                 editor, "activate", _context ->
                   :ok = Sidebar.focus(table, :config, id)
                   editor

                 editor, "refresh", %{origin: origin} ->
                   send(parent, {:refreshed, origin})
                   editor

                 _editor, "reveal", _context ->
                   :unhandled
               end
             })

    assert :ok = Sidebar.replace(table, "sessions", id)
    stock = GuiActionHandler.dispatch(state, {:agent_notification_open, <<37::128>>})
    assert SessionsSidebarWorkflow.focused?(stock)

    assert {:ok, picked} = Sidebar.select(stock, :config, id)
    assert %{id: ^id, focused?: true} = Sidebar.active_left(table)

    assert picked == SessionsSidebarWorkflow.refresh_after_conversation_change(picked)
    assert_received {:refreshed, :conversations}
    refute SessionsSidebarWorkflow.state(picked).visible?
  end

  test "extension action handlers require an MFA", %{table: table} do
    source = {:extension, :closure_rejected}
    handler = fn state, _action, _context -> state end

    assert {:error, {:extension_action_handler_requires_mfa, ^handler}} =
             Sidebar.register(table, source, %{
               id: "closure",
               display_name: "Closure",
               action_handler: handler
             })
  end

  test "extension invalid returns preserve state while core failures propagate", %{table: table} do
    source = activate_source(SidebarActionProbe)
    state = base_state()

    assert :ok =
             Sidebar.register(table, source, %{
               id: "invalid_extension",
               display_name: "Invalid extension",
               action_handler: {SidebarActionProbe, :invalid}
             })

    assert Sidebar.dispatch_action(table, state, "invalid_extension", "open", %{}) == state

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "raising_core",
               display_name: "Raising core",
               action_handler: {SidebarActionProbe, :raise_error}
             })

    assert_raise RuntimeError, "sidebar callback failed", fn ->
      Sidebar.dispatch_action(table, state, "raising_core", "open", %{})
    end
  end

  test "built-in and config actions retain their exact source", %{table: table} do
    state = base_state()

    for source <- [:builtin, :config] do
      id = "#{source}_sidebar"
      test_pid = self()

      assert :ok =
               Sidebar.register(table, source, %{
                 id: id,
                 display_name: id,
                 action_handler: fn current_state, _action, _context ->
                   send(test_pid, {:core_sidebar_source, InvocationContext.current_source()})
                   current_state
                 end
               })

      assert Sidebar.dispatch_action(table, state, id, "open", %{}) == state
      assert_receive {:core_sidebar_source, {:ok, ^source}}
      assert InvocationContext.current_source() == :none
    end
  end

  test "publish_snapshot normalizes legacy SDK structs missing :controls", %{table: table} do
    source = {:extension, unique_name(:legacy_snap)}
    assert :ok = Sidebar.register(table, source, %{id: "legacy", display_name: "Legacy"})

    legacy =
      Map.delete(
        %Snapshot{
          rows: [%{id: "1", text: "Item"}],
          status: :ready,
          structural_fingerprint: 1,
          selection_fingerprint: 2
        },
        :controls
      )

    assert :ok = Sidebar.publish_snapshot(table, source, "legacy", legacy)

    assert %Snapshot{controls: [], rows: [%{id: "1", text: "Item"}]} =
             Sidebar.get(table, "legacy").snapshot
  end

  test "find_by_offer matches only the active_left extension winner", %{table: table} do
    assert :ok =
             Sidebar.register(table, {:extension, unique_name(:low)}, %{
               id: "ext_low",
               display_name: "Low",
               priority: 50,
               visible?: true,
               focused?: false
             })

    assert :ok =
             Sidebar.register(table, {:extension, unique_name(:high)}, %{
               id: "ext_high",
               display_name: "High",
               priority: 10,
               visible?: true,
               focused?: false
             })

    low_offer = Sidebar.get(table, "ext_low").offer
    high_offer = Sidebar.get(table, "ext_high").offer

    assert Sidebar.find_by_offer(table, low_offer) == nil
    assert %{id: "ext_high"} = Sidebar.find_by_offer(table, high_offer)

    assert :ok = Sidebar.focus_left(table, "ext_low")
    focused_low_offer = Sidebar.get(table, "ext_low").offer
    assert focused_low_offer != low_offer
    assert Sidebar.find_by_offer(table, low_offer) == nil
    assert %{id: "ext_low"} = Sidebar.find_by_offer(table, focused_low_offer)
    assert Sidebar.find_by_offer(table, high_offer) == nil
  end

  test "reordering rows on SDK snapshots with default structural_fingerprint bumps offer and rejects stale actions",
       %{table: table} do
    test_pid = self()
    state = base_state()
    source = :config

    assert :ok =
             Sidebar.register(table, source, %{
               id: "reorder_ext",
               display_name: "Reorder",
               visible?: true,
               focused?: true,
               action_handler: fn editor_state, action, context ->
                 send(test_pid, {:reorder_action, action, context})
                 editor_state
               end
             })

    first = %Snapshot{
      rows: [%{id: "a", text: "Alpha"}, %{id: "b", text: "Beta"}],
      structural_fingerprint: 0,
      selection_fingerprint: 0
    }

    reordered = %Snapshot{
      rows: [%{id: "b", text: "Beta"}, %{id: "a", text: "Alpha"}],
      structural_fingerprint: 0,
      selection_fingerprint: 0
    }

    assert :ok = Sidebar.publish_snapshot(table, source, "reorder_ext", first)
    entry_before = Sidebar.get(table, "reorder_ext")

    assert :ok = Sidebar.publish_snapshot(table, source, "reorder_ext", reordered)
    entry_after = Sidebar.get(table, "reorder_ext")

    assert entry_after.offer != entry_before.offer

    assert entry_after.snapshot.structural_fingerprint !=
             entry_before.snapshot.structural_fingerprint

    # Delayed action with the old offer must not dispatch against row 1 ("b").
    assert Sidebar.find_by_offer(table, entry_before.offer) == nil
    refute_receive {:reorder_action, _, _}

    # Verify the core action handler path also ignores the stale offer.
    handler_state = %{
      state
      | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             handler_state,
             {:surface_action, 7, entry_before.offer, "visit", 1}
           ) == handler_state

    refute_receive {:reorder_action, _, _}
  end

  test "Entry.publish_snapshot bumps offer when normalized structure differs despite matching structural_fingerprint" do
    alias MingaEditor.Extension.Sidebar.Entry

    snap_a = %Snapshot{
      rows: [%{id: "a", text: "Alpha"}],
      structural_fingerprint: 42,
      selection_fingerprint: 1
    }

    snap_b = %Snapshot{
      rows: [%{id: "b", text: "Beta"}],
      structural_fingerprint: 42,
      selection_fingerprint: 1
    }

    initial = %Entry{
      source: :config,
      id: "collision_test",
      display_name: "Collision",
      semantic_kind: "collision",
      offer: 10,
      snapshot: snap_a
    }

    updated = Entry.publish_snapshot(initial, snap_b)
    assert updated.offer != initial.offer
  end

  test "reopening a hidden extension sidebar issues a fresh offer and invalidates the old offer",
       %{table: table} do
    assert :ok =
             Sidebar.register(table, :config, %{
               id: "reopen_me",
               display_name: "Reopen Me",
               visible?: true,
               focused?: true,
               snapshot: Snapshot.new(rows: [%{id: "1", text: "Item"}])
             })

    offer1 = Sidebar.get(table, "reopen_me").offer
    assert Sidebar.find_by_offer(table, offer1) != nil

    assert :ok = Sidebar.set_visible(table, :config, "reopen_me", false)
    assert Sidebar.find_by_offer(table, offer1) == nil

    assert :ok = Sidebar.set_visible(table, :config, "reopen_me", true)
    reopened = Sidebar.get(table, "reopen_me")
    assert reopened.offer != offer1
    assert Sidebar.find_by_offer(table, offer1) == nil
    assert Sidebar.find_by_offer(table, reopened.offer).id == "reopen_me"
  end

  test "rotating active left sidebar A -> B -> A rotates A's offer and rejects stale close",
       %{table: table} do
    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ext_a",
               display_name: "Sidebar A",
               priority: 20,
               visible?: true,
               focused?: true,
               snapshot: Snapshot.new(rows: [%{id: "1", text: "A1"}])
             })

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ext_b",
               display_name: "Sidebar B",
               priority: 10,
               visible?: true,
               focused?: false,
               snapshot: Snapshot.new(rows: [%{id: "1", text: "B1"}])
             })

    old_a_offer = Sidebar.get(table, "ext_a").offer
    assert Sidebar.active_left(table).id == "ext_a"

    # Switch A -> B -> A via focus_left.
    assert :ok = Sidebar.focus_left(table, "ext_b")
    assert Sidebar.active_left(table).id == "ext_b"
    assert :ok = Sidebar.focus_left(table, "ext_a")
    assert Sidebar.active_left(table).id == "ext_a"

    rotated_a_offer = Sidebar.get(table, "ext_a").offer
    assert rotated_a_offer != old_a_offer
    assert Sidebar.find_by_offer(table, old_a_offer) == nil
    assert Sidebar.find_by_offer(table, rotated_a_offer).id == "ext_a"

    state = %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:surface_action, 7, old_a_offer, "close", 0}
           ) == state

    assert Sidebar.get(table, "ext_a").visible?

    # Also rotate when switching away via set_focused and returning by unregistering higher-priority B.
    assert :ok = Sidebar.set_focused(table, :config, "ext_a", false)
    assert Sidebar.active_left(table).id == "ext_b"
    assert :ok = Sidebar.unregister(table, :config, "ext_b")
    assert Sidebar.active_left(table).id == "ext_a"

    final_a_offer = Sidebar.get(table, "ext_a").offer
    assert final_a_offer != rotated_a_offer
    assert Sidebar.find_by_offer(table, rotated_a_offer) == nil
    assert Sidebar.find_by_offer(table, final_a_offer).id == "ext_a"
  end

  test "close_by_offer closes only the current active extension offer and rotates the promoted sidebar",
       %{table: table} do
    assert :ok =
             Sidebar.register(table, :config, %{
               id: "close_a",
               display_name: "Close A",
               priority: 10,
               visible?: true,
               focused?: true,
               snapshot: Snapshot.new(rows: [%{id: "1", text: "A1"}])
             })

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "close_b",
               display_name: "Close B",
               priority: 20,
               visible?: true,
               focused?: false,
               snapshot: Snapshot.new(rows: [%{id: "1", text: "B1"}])
             })

    offer_a = Sidebar.get(table, "close_a").offer
    offer_b = Sidebar.get(table, "close_b").offer

    # Inactive sidebar offer returns :stale.
    assert Sidebar.close_by_offer(table, offer_b) == :stale
    assert Sidebar.get(table, "close_b").visible?

    # Stale offer after A -> B -> A returns :stale and leaves A open.
    assert :ok = Sidebar.focus_left(table, "close_b")
    assert :ok = Sidebar.focus_left(table, "close_a")
    assert Sidebar.close_by_offer(table, offer_a) == :stale
    assert Sidebar.get(table, "close_a").visible?

    # Current offer closes A, promotes B, and rotates B's offer.
    current_a_offer = Sidebar.get(table, "close_a").offer
    assert Sidebar.close_by_offer(table, current_a_offer) == :ok
    refute Sidebar.get(table, "close_a").visible?
    assert Sidebar.active_left(table).id == "close_b"
    promoted_b_offer = Sidebar.get(table, "close_b").offer
    assert promoted_b_offer != offer_b
    assert Sidebar.find_by_offer(table, offer_b) == nil
    assert Sidebar.find_by_offer(table, promoted_b_offer).id == "close_b"
  end

  test "dispatch_action_for_entry runs the validated entry handler even after replacement",
       %{table: table} do
    test_pid = self()

    handler_a = fn editor_state, action, context ->
      send(test_pid, {:handler_a, action, context})
      editor_state
    end

    handler_b = fn editor_state, action, context ->
      send(test_pid, {:handler_b, action, context})
      editor_state
    end

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "shared_id",
               display_name: "Sidebar A",
               visible?: true,
               focused?: true,
               action_handler: handler_a,
               snapshot: Snapshot.new(rows: [%{id: "row_from_a", text: "From A"}])
             })

    offer_a = Sidebar.get(table, "shared_id").offer
    entry_a = Sidebar.find_by_offer(table, offer_a)
    assert entry_a != nil

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "shared_id",
               display_name: "Sidebar B",
               visible?: true,
               focused?: true,
               action_handler: handler_b,
               snapshot: Snapshot.new(rows: [%{id: "row_from_b", text: "From B"}])
             })

    state = %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert Sidebar.dispatch_action_for_entry(state, entry_a, "visit", %{item_id: "row_from_a"}) ==
             state

    assert_receive {:handler_a, "visit", %{item_id: "row_from_a"}}
    refute_receive {:handler_b, _, _}

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:surface_action, 7, offer_a, "visit", 1}
           ) == state

    refute_receive {:handler_b, _, _}
  end

  test "state/3 returns visibility, focus, and badge state only to the owner", %{table: table} do
    owner = {:extension, unique_name(:state_owner)}
    other = {:extension, unique_name(:state_other)}

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "owned_state",
               display_name: "Owned",
               visible?: true,
               focused?: false,
               badge_count: 3
             })

    assert Sidebar.state(table, owner, "owned_state") ==
             {:ok, %{visible?: true, focused?: false, badge_count: 3}}

    assert Sidebar.state(table, other, "owned_state") == :error
    assert Sidebar.state(table, owner, "missing") == :error
  end

  test "focus/3 shows and focuses an owned priority-20 sidebar while clearing file_tree focus", %{
    table: table
  } do
    owner = {:extension, unique_name(:focus_owner)}
    other = {:extension, unique_name(:focus_other)}

    assert :ok =
             Sidebar.register(table, :builtin, %{
               id: "file_tree",
               display_name: "Files",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "ext_git",
               display_name: "Git",
               priority: 20,
               visible?: false,
               focused?: false
             })

    old_offer = Sidebar.get(table, "ext_git").offer

    assert {:error, {:owned_by, ^owner}} = Sidebar.focus(table, other, "ext_git")
    assert {:error, :not_found} = Sidebar.focus(table, owner, "missing")
    assert Sidebar.get(table, "file_tree").focused?
    refute Sidebar.get(table, "ext_git").visible?

    assert :ok = Sidebar.focus(table, owner, "ext_git")

    refute Sidebar.get(table, "file_tree").focused?
    assert Sidebar.get(table, "ext_git").visible?
    assert Sidebar.get(table, "ext_git").focused?
    assert Sidebar.get(table, "ext_git").offer != old_offer
    assert Sidebar.active_left(table).id == "ext_git"

    focused_entries = Enum.filter(Sidebar.all(table), & &1.focused?)
    assert Enum.map(focused_entries, & &1.id) == ["ext_git"]
  end

  test "set_badge_count/4 updates badge_count without rotating offer and checks ownership", %{
    table: table
  } do
    owner = {:extension, unique_name(:badge_owner)}
    other = {:extension, unique_name(:badge_other)}

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "badged",
               display_name: "Badged",
               visible?: true,
               focused?: true,
               badge_count: 1
             })

    offer = Sidebar.get(table, "badged").offer

    assert {:error, {:owned_by, ^owner}} = Sidebar.set_badge_count(table, other, "badged", 9)
    assert {:error, :not_found} = Sidebar.set_badge_count(table, owner, "missing", 9)

    assert :ok = Sidebar.set_badge_count(table, owner, "badged", 5)
    assert Sidebar.get(table, "badged").badge_count == 5
    assert Sidebar.get(table, "badged").offer == offer

    assert :ok = Sidebar.set_badge_count(table, owner, "badged", nil)
    assert Sidebar.get(table, "badged").badge_count == nil
    assert Sidebar.get(table, "badged").offer == offer
  end

  test "GuiActionHandler close skips action handler unless notify_on_close? is true", %{
    table: table
  } do
    test_pid = self()

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "close_default",
               display_name: "Close Default",
               visible?: true,
               focused?: true,
               action_handler: fn editor_state, action, context ->
                 send(test_pid, {:sidebar_default_closed, action, context})
                 editor_state
               end
             })

    offer = Sidebar.get(table, "close_default").offer

    state = %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:surface_action, 7, offer, "close", 0}
           ) == state

    refute Sidebar.get(table, "close_default").visible?
    refute Sidebar.get(table, "close_default").focused?
    refute_receive {:sidebar_default_closed, _, _}
  end

  test "GuiActionHandler close closes the active offer and notifies handlers opted into notify_on_close?",
       %{table: table} do
    test_pid = self()

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "close_notify",
               display_name: "Close Notify",
               visible?: true,
               focused?: true,
               notify_on_close?: true,
               action_handler: fn editor_state, action, context ->
                 send(
                   test_pid,
                   {:sidebar_closed, action, context,
                    Sidebar.state(table, :config, "close_notify")}
                 )

                 editor_state
               end
             })

    offer = Sidebar.get(table, "close_notify").offer

    state = %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:surface_action, 7, offer, "close", 0}
           ) == state

    refute Sidebar.get(table, "close_notify").visible?
    refute Sidebar.get(table, "close_notify").focused?

    assert_receive {:sidebar_closed, "close", %{row_id: 0, sidebar_id: "close_notify"},
                    {:ok, %{visible?: false, focused?: false, badge_count: nil}}}
  end

  test "GuiActionHandler close succeeds silently when the sidebar has no action handler", %{
    table: table
  } do
    assert :ok =
             Sidebar.register(table, :config, %{
               id: "close_no_handler",
               display_name: "Close No Handler",
               visible?: true,
               focused?: true,
               notify_on_close?: true
             })

    offer = Sidebar.get(table, "close_no_handler").offer

    state = %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             state,
             {:surface_action, 7, offer, "close", 0}
           ) == state

    refute Sidebar.get(table, "close_no_handler").visible?
  end

  test "extension sidebar action returning {:schedule, state, job} submits the AsyncJob", %{
    table: table
  } do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    source = activate_source([ScheduleHandler, ScheduleWorker])
    state = %{base_state() | effect_scheduler: scheduler}

    assert :ok =
             Sidebar.register(table, source, %{
               id: "sched_ext",
               display_name: "Sched",
               action_handler: {ScheduleHandler, :schedule}
             })

    notify = :erlang.term_to_binary(self())

    assert Sidebar.dispatch_action(table, state, "sched_ext", "run_job", %{
             notify: notify,
             tag: :from_sidebar
           }) == state

    assert_receive {:sidebar_async_job_ran, :from_sidebar, worker}
    refute worker == self()
  end

  test "invalid {:schedule, state, proposal} returns preserve state for extensions and raise for core handlers",
       %{table: table} do
    source = activate_source([ScheduleHandler, ScheduleWorker])
    state = base_state()

    assert :ok =
             Sidebar.register(table, source, %{
               id: "bad_sched_ext",
               display_name: "Bad Sched Ext",
               action_handler: {ScheduleHandler, :invalid_schedule}
             })

    assert Sidebar.dispatch_action(table, state, "bad_sched_ext", "run_job", %{}) == state

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "bad_sched_core",
               display_name: "Bad Sched Core",
               action_handler: fn current_state, _action, _context ->
                 {:schedule, current_state, :not_a_job}
               end
             })

    assert_raise ArgumentError, ~r/sidebar action returned invalid state/, fn ->
      Sidebar.dispatch_action(table, state, "bad_sched_core", "run_job", %{})
    end
  end

  test "focusing an extension sidebar clears file_tree focus and switches keymap_scope to :editor",
       %{table: table} do
    owner = activate_source([FocusHandler])

    assert :ok =
             Sidebar.register(table, :builtin, %{
               id: "file_tree",
               display_name: "Files",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "ext_panel",
               display_name: "Ext",
               priority: 20,
               visible?: false,
               focused?: false,
               action_handler: {FocusHandler, :activate}
             })

    root = Path.join(System.tmp_dir!(), "ext_focus_project")
    tree = Minga.Project.FileTree.new(root)
    file_tree = %MingaEditor.State.FileTree{content: {:ready, tree}, visibility: :focused}

    workspace =
      %MingaEditor.Session.State{}
      |> MingaEditor.Session.State.set_file_tree(file_tree)
      |> MingaEditor.Session.State.set_keymap_scope(:file_tree)

    state = %MingaEditor.State{
      workspace: workspace,
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.State.FileTree.focused?(state.workspace.file_tree)
    assert state.workspace.keymap_scope == :file_tree

    assert {:ok, updated} = Sidebar.select(state, owner, "ext_panel")
    refute MingaEditor.State.FileTree.focused?(updated.workspace.file_tree)
    assert updated.workspace.keymap_scope == :editor
    assert Sidebar.active_left(table).id == "ext_panel"
  end

  test "a command calling Sidebar.focus clears file_tree focus and switches keymap_scope to :editor",
       %{table: table} do
    owner = {:extension, unique_name(:ext_cmd_focus)}
    command_registry = unique_name(:ext_cmd_registry)
    start_supervised!({Minga.Command.Registry, name: command_registry})

    assert :ok =
             Sidebar.register(table, :builtin, %{
               id: "file_tree",
               display_name: "Files",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "git_status",
               display_name: "Git Status",
               priority: 20,
               visible?: false,
               focused?: false
             })

    :ok =
      Minga.Command.Registry.register(
        command_registry,
        owner,
        :git_status_toggle,
        "Toggle Git Status",
        fn current_state ->
          :ok = Sidebar.focus(table, owner, "git_status")
          current_state
        end
      )

    root = Path.join(System.tmp_dir!(), "ext_cmd_focus_project")
    tree = Minga.Project.FileTree.new(root)
    file_tree = %MingaEditor.State.FileTree{content: {:ready, tree}, visibility: :focused}

    workspace =
      %MingaEditor.Session.State{}
      |> MingaEditor.Session.State.set_file_tree(file_tree)
      |> MingaEditor.Session.State.set_keymap_scope(:file_tree)

    base = base_state()

    state = %{
      base
      | workspace: workspace,
        interaction: %{base.interaction | command_registry: command_registry},
        extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert MingaEditor.State.FileTree.focused?(state.workspace.file_tree)
    assert state.workspace.keymap_scope == :file_tree

    updated = MingaEditor.Commands.execute(state, :git_status_toggle)

    assert Sidebar.get(table, "git_status").focused?
    refute Sidebar.get(table, "file_tree").focused?
    refute MingaEditor.State.FileTree.focused?(updated.workspace.file_tree)
    assert updated.workspace.keymap_scope == :editor
  end

  test "registering with focused?: true or set_focused true clears focus on other left sidebars",
       %{table: table} do
    owner = {:extension, unique_name(:ext_focus_exclusive)}

    assert :ok =
             Sidebar.register(table, :builtin, %{
               id: "file_tree",
               display_name: "Files",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "ext_reg",
               display_name: "Ext Reg",
               priority: 20,
               visible?: true,
               focused?: true
             })

    assert Sidebar.get(table, "ext_reg").focused?
    refute Sidebar.get(table, "file_tree").focused?

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "ext_set",
               display_name: "Ext Set",
               priority: 30,
               visible?: true,
               focused?: false
             })

    assert :ok = Sidebar.set_focused(table, owner, "ext_set", true)
    assert Sidebar.get(table, "ext_set").focused?
    refute Sidebar.get(table, "ext_reg").focused?
  end

  test "an out-of-band Sidebar.focus yields File Tree focus on the next key through FileTreeHandler",
       %{table: table} do
    owner = {:extension, unique_name(:ext_oob_focus)}

    assert :ok =
             Sidebar.register(table, :builtin, %{
               id: "file_tree",
               display_name: "Files",
               priority: 10,
               visible?: true,
               focused?: true
             })

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "ext_oob",
               display_name: "Ext OOB",
               priority: 20,
               visible?: false,
               focused?: false
             })

    root = Path.join(System.tmp_dir!(), "ext_oob_focus_project")
    tree = Minga.Project.FileTree.new(root)
    file_tree = %MingaEditor.State.FileTree{content: {:ready, tree}, visibility: :focused}

    workspace =
      %MingaEditor.Session.State{}
      |> MingaEditor.Session.State.set_file_tree(file_tree)
      |> MingaEditor.Session.State.set_keymap_scope(:file_tree)

    state = %MingaEditor.State{
      workspace: workspace,
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert :ok = Sidebar.focus(table, owner, "ext_oob")
    assert {:passthrough, cleared} = MingaEditor.Input.FileTreeHandler.handle_key(state, ?j, 0)
    refute MingaEditor.State.FileTree.focused?(cleared.workspace.file_tree)
    assert cleared.workspace.keymap_scope == :editor
  end

  test "a sidebar row action calling EditorAPI.open_file releases sidebar focus while keeping it visible and lets j reach the editor",
       %{table: table} do
    owner = {:extension, unique_name(:ext_open_file)}
    dir = Path.join(System.tmp_dir!(), "sidebar_open_file_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "opened.ex")
    File.write!(path, "one\ntwo\n")
    on_exit(fn -> File.rm_rf!(dir) end)

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "git_status",
               display_name: "Git Status",
               priority: 20,
               visible?: true,
               focused?: true
             })

    base = base_state()

    state = %{
      base
      | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert {:handled, _} = MingaEditor.Input.Sidebar.handle_key(state, ?j, 0)

    updated = MingaEditor.Extension.EditorAPI.open_file(state, path)

    assert Sidebar.get(table, "git_status").visible?
    refute Sidebar.get(table, "git_status").focused?
    assert {:passthrough, ^updated} = MingaEditor.Input.Sidebar.handle_key(updated, ?j, 0)
  end

  test "a foreground VirtualBuffer.open releases sidebar focus while keeping it visible and lets j reach the editor",
       %{table: table} do
    owner = {:extension, unique_name(:ext_open_diff)}

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "git_status",
               display_name: "Git Status",
               priority: 20,
               visible?: true,
               focused?: true
             })

    base = base_state()

    state = %{
      base
      | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    assert {:handled, _} = MingaEditor.Input.Sidebar.handle_key(state, ?j, 0)

    spec = %MingaEditor.Extension.VirtualBuffer.Spec{
      key: :diff_view,
      title: "Diff [sample.ex]",
      content: "@@ -1 +1 @@\n-old\n+new\n",
      activate?: true
    }

    assert {:ok, updated, diff_pid} =
             Minga.Extension.InvocationContext.with_source(owner, fn ->
               MingaEditor.Extension.VirtualBuffer.open(state, spec)
             end)

    assert updated.workspace.buffers.active == diff_pid
    assert Sidebar.get(table, "git_status").visible?
    refute Sidebar.get(table, "git_status").focused?
    assert {:passthrough, ^updated} = MingaEditor.Input.Sidebar.handle_key(updated, ?j, 0)
  end

  test "a command calling Sidebar.focus releases Sessions sidebar focus so j goes to the new sidebar",
       %{table: table} do
    owner = {:extension, unique_name(:ext_from_sessions)}
    command_registry = unique_name(:ext_from_sessions_registry)
    start_supervised!({Minga.Command.Registry, name: command_registry})

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "git_status",
               display_name: "Git Status",
               priority: 20,
               visible?: false,
               focused?: false
             })

    :ok =
      Minga.Command.Registry.register(
        command_registry,
        owner,
        :git_status_toggle,
        "Toggle Git Status",
        fn current_state ->
          :ok = Sidebar.focus(table, owner, "git_status")
          current_state
        end
      )

    base = base_state()

    state = %{
      base
      | interaction: %{base.interaction | command_registry: command_registry},
        extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    sessions_open = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open(state)
    assert MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(sessions_open)

    after_cmd = MingaEditor.Commands.execute(sessions_open, :git_status_toggle)

    assert Sidebar.active_left(table).id == "git_status"
    assert Sidebar.get(table, "git_status").focused?
    refute MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(after_cmd)

    assert {:passthrough, ^after_cmd} =
             MingaEditor.Input.SessionsSidebar.handle_key(after_cmd, ?j, 0)

    assert {:handled, _} = MingaEditor.Input.Sidebar.handle_key(after_cmd, ?j, 0)
  end

  test "selecting an extension sidebar through SidebarSource releases Sessions focus so j goes to the new sidebar",
       %{table: table} do
    owner = activate_source(FocusHandler)

    assert :ok =
             Sidebar.register(table, owner, %{
               id: "git_status",
               display_name: "Git Status",
               priority: 20,
               visible?: false,
               focused?: false,
               action_handler: {FocusHandler, :activate}
             })

    base = base_state()

    state = %{
      base
      | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
    }

    sessions_open = MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.open(state)
    assert MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(sessions_open)

    item = %MingaEditor.UI.Picker.Item{id: {owner, "git_status"}, label: "Git Status"}
    after_pick = MingaEditor.UI.Picker.SidebarSource.on_select(item, sessions_open)

    assert Sidebar.active_left(table).id == "git_status"
    assert Sidebar.get(table, "git_status").focused?
    refute MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(after_pick)

    assert {:passthrough, ^after_pick} =
             MingaEditor.Input.SessionsSidebar.handle_key(after_pick, ?j, 0)

    assert {:handled, _} = MingaEditor.Input.Sidebar.handle_key(after_pick, ?j, 0)
  end

  defp activate_source(modules) do
    source = {:extension, unique_name(:sidebar_source)}
    :ok = CodeLease.activate_source(source, List.wrap(modules))

    on_exit(fn ->
      case CodeLease.quiesce_source(source) do
        {:ok, token} -> CodeLease.complete_unload(token)
        {:error, _reason} -> :ok
      end
    end)

    source
  end

  defp base_state do
    MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
  end

  defp unique_name(prefix),
    do: String.to_atom("#{prefix}_#{System.unique_integer([:positive])}")
end
