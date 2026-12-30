defmodule MingaEditor.Extension.SidebarPublicationTest do
  use ExUnit.Case, async: true
  use Minga.Test.EditorCase

  alias Minga.Config.Options
  alias Minga.Extension.{CodeLease, InvocationContext, Publication}
  alias Minga.Test.Call
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.{AsyncJob, PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Entry, View}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Ordered
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.State.FileTree

  @source {:extension, :sidebar_publication_test}
  @id "release_checks"

  defmodule Worker do
    @behaviour AsyncJob.Handler

    @impl true
    def run(encoded_observer) do
      observer = :erlang.binary_to_term(encoded_observer)
      send(observer, {:sidebar_worker_started, self()})

      receive do
        :finish -> {:ok, :done}
      end
    end

    @impl true
    def on_start(state, encoded_observer) do
      :ok =
        Sidebar.publish_snapshot({:extension, :sidebar_publication_test}, "release_checks", %{
          status: :loading,
          selected_id: "A",
          rows: [%{id: "A", text: "Refreshing"}]
        })

      send(:erlang.binary_to_term(encoded_observer), :sidebar_loading_published)
      state
    end

    @impl true
    def on_result(state, _outcome, encoded_observer) do
      observer = :erlang.binary_to_term(encoded_observer)
      send(observer, :sidebar_worker_applied)

      send(
        observer,
        {:sidebar_worker_focus,
         Sidebar.state({:extension, :sidebar_publication_test}, "release_checks")}
      )

      :ok = Sidebar.focus({:extension, :sidebar_publication_test}, "release_checks")

      :ok =
        Sidebar.publish_snapshot({:extension, :sidebar_publication_test}, "release_checks", %{
          selected_id: "A",
          rows: [%{id: "A", text: "Refreshed"}]
        })

      state
    end
  end

  defmodule CloseWorker do
    @behaviour AsyncJob.Handler

    @impl true
    def run(observer), do: Worker.run(observer)

    @impl true
    def on_result(state, _outcome, encoded_observer) do
      source = {:extension, :sidebar_publication_test}
      id = "release_checks"

      send(:erlang.binary_to_term(encoded_observer), {
        :sidebar_cleanup_applied,
        Sidebar.focus(source, id),
        Sidebar.set_visible(source, id, true)
      })

      state
    end
  end

  @doc "Reports a sidebar action and applies the requested focus or visibility change."
  @spec report(MingaEditor.State.t(), String.t(), map(), pid()) :: MingaEditor.State.t()
  def report(state, action, context, observer) do
    send(observer, {:sidebar_action, action, context})

    case action do
      "activate" -> :ok = Sidebar.focus(@source, @id)
      "toggle" -> :ok = Sidebar.set_visible(@source, @id, false)
      _other -> :ok
    end

    state
  end

  @doc "Proposes a sidebar job that waits for the test to let it finish."
  @spec start_work(MingaEditor.State.t(), String.t(), map(), pid()) ::
          {:schedule, MingaEditor.State.t(), AsyncJob.t()}
  def start_work(state, "activate", context, observer) do
    :ok = Sidebar.focus(@source, @id)
    start_work(state, "background", context, observer)
  end

  def start_work(state, "close", _context, observer) do
    {:ok, job} =
      AsyncJob.propose(state, CloseWorker, :erlang.term_to_binary(observer), scope: :none)

    {:schedule, state, job}
  end

  def start_work(state, "background", _context, observer) do
    {:ok, job} = AsyncJob.propose(state, Worker, :erlang.term_to_binary(observer), scope: :none)
    {:schedule, state, job}
  end

  for end_lifetime <- [:close, :close_reopen, :withdraw, :reregister, :replace_provider] do
    test "an outstanding sidebar job is stale after #{end_lifetime}" do
      ctx = start_editor("document")
      host = editor_state(ctx).extension_surfaces.panel_publication
      origin = activate(host, start_lease())
      register_worker_sidebar(origin, "Review")

      state = await_sidebar(ctx, "A")
      {entry, _} = View.frame(state)
      send_gui_action_sync(ctx, {:surface_action, 7, entry.offer, "background", 0})
      assert_receive {:sidebar_worker_started, worker}
      assert_receive :sidebar_loading_published
      loading = await_sidebar(ctx, "A", :loading)
      {loading_entry, _} = View.frame(loading)
      assert loading_entry.snapshot.status == :loading
      refute loading_entry.offer == entry.offer

      end_sidebar_lifetime(unquote(end_lifetime), ctx, origin, loading_entry.offer)

      ref = Process.monitor(worker)
      send(worker, :finish)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
      state = wait_until(ctx, &(not EffectScheduler.active_source?(&1.effect_scheduler, @source)))
      refute_received :sidebar_worker_applied

      assert_sidebar_lifetime_ended(unquote(end_lifetime), state, host)
    end
  end

  test "native close schedules cleanup and its result cannot reopen the sidebar" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    register_worker_sidebar(origin, "Review", true, true)

    state = await_sidebar(ctx, "A")
    {entry, _} = View.frame(state)
    send_gui_action_sync(ctx, {:surface_action, 7, entry.offer, "close", 0})

    assert %{visible?: false, focused?: false} = Sidebar.get(host, @id)
    assert_receive {:sidebar_worker_started, worker}
    send(worker, :finish)

    assert_receive {:sidebar_cleanup_applied, {:error, :sidebar_hidden},
                    {:error, :sidebar_hidden}}

    assert %{visible?: false, focused?: false} = Sidebar.get(host, @id)
  end

  test "reopening a sidebar drops cleanup from its old native close" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    register_worker_sidebar(origin, "Review", true, true)

    state = await_sidebar(ctx, "A")
    {entry, _} = View.frame(state)
    send_gui_action_sync(ctx, {:surface_action, 7, entry.offer, "close", 0})
    assert_receive {:sidebar_worker_started, worker}

    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)
    reopened = await_sidebar(ctx, "A")
    assert %{focused?: true} = Sidebar.active_in_editor(reopened)

    ref = Process.monitor(worker)
    send(worker, :finish)
    assert_receive {:DOWN, ^ref, :process, ^worker, _reason}
    wait_until(ctx, &(not EffectScheduler.active_source?(&1.effect_scheduler, @source)))

    refute_received {:sidebar_cleanup_applied, _, _}
    assert %{visible?: true, focused?: true} = Sidebar.active_in_editor(editor_state(ctx))
  end

  test "native refresh delivers the result after publishing its own loading snapshot" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    register_worker_sidebar(origin, "Review")

    state = await_sidebar(ctx, "A")
    {entry, _} = View.frame(state)
    send_gui_action_sync(ctx, {:surface_action, 7, entry.offer, "background", 0})

    assert_receive {:sidebar_worker_started, worker}
    assert_receive :sidebar_loading_published
    assert %{snapshot: %{status: :loading}} = Sidebar.get(host, @id)

    send(worker, :finish)
    assert_receive {:sidebar_worker_focus, {:ok, %{focused?: true}}}
    refreshed = await_sidebar(ctx, "A")

    assert %{snapshot: %{status: :ready, rows: [%{text: "Refreshed"}]}} =
             Sidebar.get(refreshed, @id)
  end

  test "a picker action can open a hidden sidebar and schedule its first refresh" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    register_worker_sidebar(origin, "Review", false)

    Call.replace_state(ctx.editor, fn state ->
      {:ok, opened} = Sidebar.select(state, @source, @id)
      opened
    end)

    assert_receive {:sidebar_worker_started, worker}
    assert_receive :sidebar_loading_published
    send(worker, :finish)
    assert_receive {:sidebar_worker_focus, {:ok, %{visible?: true, focused?: true}}}
  end

  test "reopening during a result callback rejects its next write and returned state" do
    {host, origin} = start_publication()
    assert :ok = Publication.attach(host, self())
    register_worker_sidebar(origin, "Review")
    slot = Publication.sidebar(host, @id)
    binding = slot |> Publication.sidebar_callback_binding() |> Publication.job_binding()

    assert {:error, :stale_contribution} =
             InvocationContext.with_panel({origin, binding}, :result, fn ->
               Publication.with_panel_result(origin, binding, fn ->
                 Task.async(fn ->
                   in_context(origin, fn ->
                     assert :ok = Sidebar.set_visible(@source, @id, false)
                     assert :ok = Sidebar.focus(@source, @id)
                   end)
                 end)
                 |> Task.await()

                 assert {:error, :stale_contribution} =
                          in_context(origin, fn ->
                            Sidebar.publish_snapshot(@source, @id, %{rows: [%{text: "Stale"}]})
                          end)

                 :stale_editor_return
               end)
             end)

    assert %{visible?: true, snapshot: %{rows: [%{text: "Review"}]}} = Sidebar.get(host, @id)
  end

  test "an ordinary registered command sees the selected sidebar in the Editor" do
    registry = Module.concat(__MODULE__, "Commands#{System.unique_integer([:positive])}")
    start_supervised!({Minga.Command.Registry, name: registry})
    ctx = start_editor("document", command_registry: registry)
    host = editor_state(ctx).extension_surfaces.panel_publication
    observer = self()

    assert :ok =
             Sidebar.register(host, :config, %{
               id: @id,
               display_name: "Release checks",
               visible?: true,
               focused?: true,
               snapshot: %{rows: [%{id: "A", text: "Review"}], selected_id: "A"}
             })

    assert :ok =
             Minga.Command.Registry.register(
               registry,
               :sidebar_focus_probe,
               "Read current focus",
               fn state ->
                 send(observer, {:command_sidebar_focus, Sidebar.state(host, :config, @id)})
                 state
               end
             )

    await_sidebar(ctx, "A")
    send_gui_action_sync(ctx, {:execute_command, "sidebar_focus_probe"})
    assert_receive {:command_sidebar_focus, {:ok, %{focused?: true}}}
  end

  test "accepts valid declarations during editorless setup and rejects unscoped extension writes" do
    editorless = {:editorless_setup, @source, [__MODULE__]}

    InvocationContext.with_publication(@source, editorless, fn ->
      assert :ok = Sidebar.register(@source, %{id: @id, display_name: "Release checks"})
      assert :ok = Sidebar.publish_snapshot(@source, @id, %{rows: [%{id: "A", text: "Review"}]})
      assert {:error, _reason} = Sidebar.publish_snapshot(@source, @id, %{rows: [false]})

      assert {:error, {:action_handler_not_owned, MingaEditor}} =
               Sidebar.register(@source, %{
                 id: @id,
                 display_name: "Wrong",
                 action_handler: {MingaEditor, :render}
               })
    end)

    assert {:error, :publication_context_unavailable} =
             Sidebar.register(@source, %{id: @id, display_name: "Outside setup"})
  end

  test "checks exact native row and control identity across a reordered publication" do
    {host, origin} = start_publication()
    publish(origin, ["A", "B"])
    captured = fixture(host)
    {entry, target} = View.frame(captured)
    assert entry.snapshot.rows |> Enum.map(& &1.id) == ["A", "B"]

    assert [%{id: 1, title: "A"}, %{id: 2, title: "B"}] =
             StructuredListBuilder.build_extension_sidebar(entry).rows

    click = {:surface_action, 7, entry.offer, "run", 1}
    assert GuiActionHandler.dispatch(captured, click) == captured
    refute_received {:sidebar_action, _, _}

    shown = acknowledge(captured, target)
    GuiActionHandler.dispatch(shown, click)
    assert_received {:sidebar_action, "run", %{item_id: "A", row_id: 1, control_value: "A"}}

    publish(origin, ["B", "A"])

    assert GuiActionHandler.dispatch(shown, click) == shown
    refute_received {:sidebar_action, _, _}

    shown = shown |> View.capture() |> acknowledge()
    {entry, _target} = View.frame(shown)
    refute entry.offer == elem(click, 2)

    for event <- [
          click,
          {:surface_action, 7, entry.offer, "run", 0},
          {:surface_action, 7, entry.offer, "run", 3},
          {:surface_action, 7, entry.offer, "disabled", 1},
          {:surface_action, 7, entry.offer, "unknown", 1},
          {:surface_action, 7, entry.offer, "set_query", 0},
          {:surface_action_payload, 7, entry.offer, "run", 1, 0, ""},
          {:surface_action_payload, 7, entry.offer, "set_query", 0, 1, ""},
          {:surface_action_payload, 7, entry.offer, "set_query", 1, 0, ""},
          {:surface_action_payload, 7, entry.offer, "set_query", 0, 0, <<255>>}
        ] do
      assert GuiActionHandler.dispatch(shown, event) == shown
    end

    refute_received {:sidebar_action, _, _}

    GuiActionHandler.dispatch(shown, {:surface_action, 7, entry.offer, "run", 1})
    assert_received {:sidebar_action, "run", %{item_id: "B", row_id: 1}}

    GuiActionHandler.dispatch(
      shown,
      {:surface_action_payload, 7, entry.offer, "set_query", 0, 0, ""}
    )

    assert_received {:sidebar_action, "set_query", %{payload: "", aux_id: 0, row_id: 0}}
  end

  test "supports snapshot-local row identity and declines duplicated logical IDs" do
    {host, origin} = start_publication()

    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: @id,
                 display_name: "Identity",
                 visible?: true,
                 action_handler: {__MODULE__, :report, [self()]},
                 snapshot: %{rows: [%{text: "A"}, %{id: "B", text: "B1"}, %{id: "B", text: "B2"}]}
               })
    end)

    state = host |> fixture() |> acknowledge()
    {entry, _} = View.frame(state)
    GuiActionHandler.dispatch(state, {:surface_action, 7, entry.offer, "visit", 1})
    assert_received {:sidebar_action, "visit", %{row_id: 1}}
    refute_received {:sidebar_action, "visit", %{item_id: _}}

    for row <- [2, 3] do
      assert GuiActionHandler.dispatch(state, {:surface_action, 7, entry.offer, "visit", row}) ==
               state
    end

    refute_received {:sidebar_action, _, _}
  end

  test "a real idle Editor acknowledges selection-only updates and exact native focus" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    publish(origin, ["A", "B"])
    state = await_sidebar(ctx, "A")
    {entry, binding} = View.frame(state)
    assert binding.offer == entry.offer

    publish(origin, ["A", "B"], "B")
    changed = await_sidebar(ctx, "B")
    {updated, _} = View.frame(changed)
    assert updated.offer == entry.offer
    assert updated.row_revision == entry.row_revision
    refute updated.revision == entry.revision
    assert StructuredListBuilder.build_extension_sidebar(updated).selected_id == 2

    send_gui_action_sync(ctx, {:surface_action, 7, updated.offer, "visit", 2})
    assert_received {:sidebar_action, "visit", %{item_id: "B"}}
    assert %{id: @id, focused?: true} = Sidebar.active_left(editor_state(ctx))
  end

  test "SDK focus clears File Tree scope under a picker and dismissal restores the current selection" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    publish(origin, ["A", "B"])

    send_keys_sync(ctx, "<SPC>op")
    state = editor_state(ctx)
    assert FileTree.focused?(state.workspace.file_tree)
    assert state.workspace.keymap_scope == :file_tree

    send_keys_sync(ctx, "<SPC>os")
    assert MingaEditor.FocusOwner.exclusive_modal(editor_state(ctx)) == :picker
    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)

    state = wait_until(ctx, &(SidebarWorkflow.active_id(&1) == @id))
    refute FileTree.focused?(state.workspace.file_tree)
    assert state.workspace.keymap_scope == :editor
    assert MingaEditor.FocusOwner.derive(state).surface == :picker
    send_key_sync(ctx, 27)
    assert %{focused?: true, id: @id} = Sidebar.active_left(editor_state(ctx))

    send_keys_sync(ctx, "<SPC>os")
    in_context(origin, fn -> assert :ok = Sidebar.unregister(@source, @id) end)
    state = wait_until(ctx, &(SidebarWorkflow.active_id(&1) == nil))
    assert state.workspace.keymap_scope == :editor
    send_key_sync(ctx, 27)
    refute match?(%{focused?: true, id: @id}, Sidebar.active_left(editor_state(ctx)))
  end

  for focus <- [:sdk, :sdk_under_picker, :native_pointer] do
    @tag :tmp_dir
    test "#{focus} gives the sidebar the next raw key and preserves the Agent draft", %{
      tmp_dir: dir
    } do
      options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

      ctx =
        start_editor("document",
          project_root: dir,
          shell: :traditional,
          options_server: options,
          agent_provider_module: Minga.Test.StubProvider
        )

      send_keys_sync(ctx, "<SPC>av")

      wait_until(ctx, fn state ->
        match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end)

      unless editor_mode(ctx) == :insert, do: send_keys_sync(ctx, "i")
      composer = send_keys_sync(ctx, "unsent words")
      assert %{surface: :agent} = FocusOwner.derive(composer)
      assert %{input_focused: true} = composer.workspace.agent_ui.panel

      host = composer.extension_surfaces.panel_publication
      origin = activate(host, start_lease())
      publish(origin, ["A"])
      shown = await_sidebar(ctx, "A")
      {entry, _target} = View.frame(shown)

      focus_sidebar(ctx, origin, entry.offer, unquote(focus))

      selected = wait_until(ctx, &(SidebarWorkflow.active_id(&1) == @id))

      if unquote(focus) == :sdk_under_picker do
        assert %{surface: :picker} = FocusOwner.derive(selected)
        send_key_sync(ctx, ?j)
        refute_received {:sidebar_action, "key", _}
        send_key_sync(ctx, 27)
      end

      after_key = send_key_sync(ctx, ?j)
      assert_received {:sidebar_action, "key", %{codepoint: ?j, modifiers: 0}}
      assert %{surface: :sessions_sidebar} = FocusOwner.derive(after_key)
      assert after_key.workspace.keymap_scope == :editor
      assert %{input_focused: false} = after_key.workspace.agent_ui.panel
      assert editor_mode(ctx) == :normal
      assert PromptBuffer.input_text(after_key.workspace.agent_ui) == "unsent words"

      in_context(origin, fn -> assert :ok = Sidebar.set_visible(@source, @id, false) end)
      released = wait_until(ctx, &(SidebarWorkflow.active_id(&1) == nil))
      assert released.workspace.keymap_scope == :agent
      assert %{surface: :agent} = FocusOwner.derive(released)

      reopened = send_keys_sync(ctx, "i")
      assert %{input_focused: true} = reopened.workspace.agent_ui.panel
      assert PromptBuffer.input_text(reopened.workspace.agent_ui) == "unsent words"
    end
  end

  test "a re-registered sidebar with the same ID cannot inherit focus under a picker" do
    ctx = start_editor("document")
    host = editor_state(ctx).extension_surfaces.panel_publication
    origin = activate(host, start_lease())
    publish(origin, ["A"])
    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)
    wait_until(ctx, &(SidebarWorkflow.active_id(&1) == @id))
    old = Publication.sidebar(host, @id)

    covered = send_gui_action_sync(ctx, {:execute_command, "sidebar_picker"})
    assert %{surface: :picker} = FocusOwner.derive(covered)

    Call.replace_state(ctx.editor, fn editor ->
      in_context(origin, fn -> :ok = Sidebar.unregister(@source, @id) end)
      publish(origin, ["Replacement"], "Replacement")
      editor
    end)

    replacement = Publication.sidebar(host, @id)
    assert replacement.key == old.key
    refute replacement.card_id == old.card_id

    updated = await_sidebar(ctx, "Replacement")
    assert %{surface: :picker} = FocusOwner.derive(updated)
    assert %{id: @id, visible?: true, focused?: false} = Sidebar.active_in_editor(updated)

    dismissed = send_key_sync(ctx, 27)
    assert %{surface: :editor} = FocusOwner.derive(dismissed)
    send_key_sync(ctx, ?i)
    assert editor_mode(ctx) == :insert
  end

  test "an external focus switch retires queued sidebar keys while selection updates preserve them" do
    {host, origin} = start_publication()
    publish(origin, ["A", "B"])

    in_context(origin, fn ->
      assert :ok = Sidebar.focus(@source, @id)

      assert :ok =
               Sidebar.register(@source, %{id: "another_sidebar", display_name: "Another sidebar"})
    end)

    observer = self()
    wait = {:navigation, make_ref()}

    dispatch = fn
      {:key_press, ?x, 0}, state ->
        Ordered.await(state, wait, 10_000, fn state, reason ->
          send(observer, {:wait_abandoned, reason})
          state
        end)

      {:key_press, key, 0}, state ->
        send(observer, {:key_routed, key})
        state
    end

    parked =
      host
      |> fixture()
      |> Ordered.admit({:key_press, ?x, 0}, dispatch)
      |> Ordered.admit({:key_press, ?j, 0}, dispatch)

    publish(origin, ["A", "B"], "B")
    selected = parked |> View.capture() |> Ordered.observe_focus()
    assert Ordered.waiting_for(selected) == wait
    refute_received {:wait_abandoned, _}

    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, "another_sidebar") end)

    switched = selected |> View.capture() |> Ordered.observe_focus() |> Ordered.drain(dispatch)
    assert %{id: "another_sidebar", focused?: true} = Sidebar.active_in_editor(switched)
    assert Ordered.idle?(switched)
    assert_received {:wait_abandoned, :stale}
    refute_received {:key_routed, ?j}
  end

  test "close notifies once and a hide, reopen or new activation cannot reuse an offer" do
    {host, origin} = start_publication()
    publish(origin, ["A"], "A", notify_on_close?: true)
    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)

    shown = host |> fixture() |> acknowledge()
    {entry, _target} = View.frame(shown)
    close = {:surface_action, 7, entry.offer, "close", 0}
    hidden = GuiActionHandler.dispatch(shown, close)
    assert_received {:sidebar_action, "close", %{row_id: 0, sidebar_id: @id}}
    assert Sidebar.active_left(hidden) == nil
    assert GuiActionHandler.dispatch(hidden, close) == hidden
    refute_received {:sidebar_action, _, _}

    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)
    reopened = hidden |> View.capture() |> acknowledge()
    assert GuiActionHandler.dispatch(reopened, close) == reopened
    refute_received {:sidebar_action, _, _}

    retire(origin)
    replacement = activate(host, origin.admission)
    publish(replacement, ["B"])
    reactivated = reopened |> View.capture() |> acknowledge()

    assert GuiActionHandler.dispatch(reactivated, close) == reactivated
    assert {:error, :stale_activation} = in_context(origin, fn -> Sidebar.focus(@source, @id) end)
    refute_received {:sidebar_action, _, _}
  end

  test "rejects foreign IDs and malformed replacement snapshots without disturbing a good offer" do
    {host, origin} = start_publication()
    publish(origin, ["A", "B"])
    offered = host |> fixture() |> acknowledge()
    {entry, _target} = View.frame(offered)

    other = activate(host, origin.admission, {:extension, :other_sidebar_publication})

    assert {:error, {:duplicate_sidebar_id, @id, @source}} =
             in_context(other, fn ->
               Sidebar.register(other.source, %{id: @id, display_name: "Foreign"})
             end)

    for malformed <- [
          %{rows: [%{text: <<0xFF>>}]},
          %{rows: [%{indent: 256}]},
          %{rows: [%{git_status: :unknown}]},
          %{rows: [%{git_status: "unknown"}]},
          %{rows: [%{actions: [:not_a_control]}]},
          %{controls: [%{__struct__: Minga.RenderModel.UI.StructuredList.Control}]},
          %{rows: [%{actions: [%{kind: :unknown}]}]},
          %{controls: [%{tone: :unknown}]},
          %{controls: [%{flags: 4}]},
          %{controls: List.duplicate(%{}, 256)},
          %{rows: List.duplicate(%{}, 4097)},
          %{status: :unknown}
        ] do
      assert {:error, _reason} =
               in_context(origin, fn -> Sidebar.publish_snapshot(@source, @id, malformed) end)

      {unchanged, _binding} = offered |> View.capture() |> View.frame()
      assert unchanged == entry
    end

    assert :ok =
             in_context(origin, fn ->
               Sidebar.publish_snapshot(@source, @id, %{
                 status: :error,
                 message: "Refresh failed",
                 rows: List.duplicate(%{indent: 255}, 4096),
                 controls: List.duplicate(%{action_id: String.duplicate("a", 255)}, 255)
               })
             end)

    {entry, _} = offered |> View.capture() |> View.frame()

    assert %{status: :error, footer_caption: "Refresh failed", rows: rows, controls: controls} =
             StructuredListBuilder.build_extension_sidebar(entry)

    assert Enum.count_until(controls, 256) == 255
    assert Enum.count_until(rows, 4097) == 4096
    assert %{id: 4096} = Enum.at(rows, 4095)
  end

  test "publishes both legacy conflict spellings as conflicted rows" do
    {host, origin} = start_publication()
    publish(origin, ["A"])

    rows = [
      %{id: "legacy_atom", git_status: :conflict},
      %{id: "legacy_string", git_status: "conflict"}
    ]

    in_context(origin, fn ->
      assert :ok = Sidebar.publish_snapshot(@source, @id, %{rows: rows})
    end)

    {entry, _} = host |> fixture() |> View.frame()
    assert [%{git_status: :conflicted}, %{git_status: :conflicted}] = entry.snapshot.rows

    assert %{rows: [%{glyph: :git_conflicted}, %{glyph: :git_conflicted}]} =
             StructuredListBuilder.build_extension_sidebar(entry)
  end

  test "enforces inclusive wire and snapshot limits before publication" do
    {host, origin} = start_publication()
    long = String.duplicate("x", 65_535)
    tiny = String.duplicate("x", 255)

    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: @id,
                 display_name: String.duplicate("x", 65_529),
                 description: long,
                 icon: tiny,
                 preferred_width: 65_535,
                 badge_count: 0xFFFFFFFF,
                 visible?: true
               })

      for attrs <- [
            %{display_name: String.duplicate("x", 65_530)},
            %{description: long <> "x"},
            %{icon: tiny <> "x"},
            %{preferred_width: 0},
            %{preferred_width: 65_536},
            %{badge_count: 0x100000000}
          ] do
        assert {:error, {:invalid, _field}} =
                 Sidebar.register(@source, Map.merge(%{id: @id, display_name: "Title"}, attrs))
      end

      control = %{key: tiny, action_id: tiny, label: long}
      row = %{id: "row", meta: long, icon: tiny, diagnostic_count: 0xFFFFFFFF, actions: [control]}
      assert :ok = Sidebar.publish_snapshot(@source, @id, %{rows: [row]})

      for malformed <- [
            %{rows: [%{row | diagnostic_count: 0x100000000}]},
            %{rows: [%{row | icon: tiny <> "x"}]},
            %{rows: [%{row | meta: long <> "x"}]},
            %{controls: [%{control | key: tiny <> "x"}]},
            %{controls: [%{control | action_id: tiny <> "x"}]},
            %{controls: [%{control | label: long <> "x"}]}
          ] do
        assert {:error, {:invalid, _field}} = Sidebar.publish_snapshot(@source, @id, malformed)
      end

      rows = List.duplicate(%{text: long}, 15)
      remaining = 1_048_576 - :erlang.external_size(%{rows: [%{text: ""} | rows]})

      boundary = %{rows: [%{text: String.duplicate("x", remaining)} | rows]}

      assert :erlang.external_size(boundary) == 1_048_576
      assert :ok = Sidebar.publish_snapshot(@source, @id, boundary)

      above = %{rows: [%{text: String.duplicate("x", remaining + 1)} | rows]}

      assert {:error, :publication_too_large} = Sidebar.publish_snapshot(@source, @id, above)
    end)

    assert %{snapshot: %{rows: [_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _]}} =
             Sidebar.get(host, @id)
  end

  test "a replacement host and a sibling Editor cannot accept each other’s writes or old offers" do
    {host, origin} = start_publication()
    {sibling, sibling_origin} = start_publication()
    publish(origin, ["First"])
    publish(sibling_origin, ["Sibling"])

    first = host |> fixture() |> acknowledge()
    second = sibling |> fixture() |> acknowledge()
    {old, _} = View.frame(first)
    {sibling_entry, _} = View.frame(second)
    old_click = {:surface_action, 7, old.offer, "visit", 1}

    assert {:error, :publication_context_unavailable} =
             in_context(origin, fn ->
               Sidebar.publish_snapshot(sibling, @source, @id, %{rows: []})
             end)

    Process.unlink(host.owner)
    Process.exit(host.owner, :shutdown)
    ref = Process.monitor(host.owner)
    assert_receive {:DOWN, ^ref, :process, _, _}
    {replacement, replacement_origin} = start_publication()
    publish(replacement_origin, ["Replacement"])

    assert {:error, :publication_host_unavailable} =
             in_context(origin, fn ->
               Sidebar.register(@source, %{id: @id, display_name: "Delayed"})
             end)

    replacement_state = replacement |> fixture() |> acknowledge()
    assert GuiActionHandler.dispatch(replacement_state, old_click) == replacement_state
    assert GuiActionHandler.dispatch(second, old_click) == second
    refute_received {:sidebar_action, _, _}

    GuiActionHandler.dispatch(second, {:surface_action, 7, sibling_entry.offer, "visit", 1})
    assert_received {:sidebar_action, "visit", %{item_id: "Sibling"}}
  end

  defp end_sidebar_lifetime(:close, ctx, _origin, offer),
    do: send_gui_action_sync(ctx, {:surface_action, 7, offer, "close", 0})

  defp end_sidebar_lifetime(:close_reopen, ctx, origin, offer) do
    end_sidebar_lifetime(:close, ctx, origin, offer)
    assert %{visible?: false} = Sidebar.get(origin.host, @id)
    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)
  end

  defp end_sidebar_lifetime(:withdraw, _ctx, origin, _offer) do
    in_context(origin, fn -> assert :ok = Sidebar.unregister(@source, @id) end)
    register_worker_sidebar(origin, "Replacement")
  end

  defp end_sidebar_lifetime(:reregister, _ctx, origin, _offer),
    do: register_worker_sidebar(origin, "Replacement")

  defp end_sidebar_lifetime(:replace_provider, _ctx, origin, _offer),
    do: assert(:ok = Sidebar.replace(origin.host, "sessions", @id))

  defp assert_sidebar_lifetime_ended(:close, state, host) do
    assert %{visible?: false} = Sidebar.get(host, @id)
    assert Sidebar.active_left(state) == nil
  end

  defp assert_sidebar_lifetime_ended(lifetime, _state, host)
       when lifetime in [:close_reopen, :replace_provider] do
    assert %{visible?: true, snapshot: %{status: :loading}} = Sidebar.get(host, @id)
  end

  defp assert_sidebar_lifetime_ended(_lifetime, _state, host) do
    assert %{snapshot: %{rows: [%{text: "Replacement"}]}} = Sidebar.get(host, @id)
  end

  defp register_worker_sidebar(origin, text, visible? \\ true, notify_on_close? \\ false) do
    observer = self()

    in_context(origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{
                 id: @id,
                 display_name: "Release checks",
                 visible?: visible?,
                 notify_on_close?: notify_on_close?,
                 action_handler: {__MODULE__, :start_work, [observer]},
                 snapshot: %{
                   selected_id: "A",
                   rows: [%{id: "A", text: text}],
                   controls: [%{action_id: "background", label: "Refresh"}]
                 }
               })
    end)
  end

  defp fixture(host), do: TestHelpers.base_state(panel_publication: host) |> View.capture()

  defp focus_sidebar(ctx, _origin, offer, :native_pointer) do
    send_gui_action_sync(ctx, {:surface_action, 7, offer, "visit", 1})
    assert_received {:sidebar_action, "visit", %{item_id: "A"}}
  end

  defp focus_sidebar(ctx, origin, offer, :sdk_under_picker) do
    covered = send_gui_action_sync(ctx, {:execute_command, "sidebar_picker"})
    assert %{surface: :picker} = FocusOwner.derive(covered)
    focus_sidebar(ctx, origin, offer, :sdk)
  end

  defp focus_sidebar(_ctx, origin, _offer, :sdk) do
    in_context(origin, fn -> assert :ok = Sidebar.focus(@source, @id) end)
  end

  defp acknowledge(state, target \\ nil) do
    target = target || elem(View.frame(state), 1)
    PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target))
  end

  defp await_sidebar(ctx, selected_id, status \\ :ready) do
    wait_until(ctx, fn state ->
      case state.extension_surfaces do
        %{displayed_sidebar_offer: %{slot: %{value: %Entry{snapshot: snapshot}}}} ->
          snapshot.selected_id == selected_id and snapshot.status == status

        _pending ->
          false
      end
    end)
  end

  defp start_publication do
    pid =
      start_supervised!(
        Supervisor.child_spec({Publication, name: nil}, id: make_ref(), restart: :temporary)
      )

    {:ok, host} = Publication.host(pid)
    {host, activate(host, start_lease())}
  end

  defp start_lease,
    do: start_supervised!(Supervisor.child_spec({CodeLease, name: nil}, id: make_ref()))

  defp activate(host, admission, source \\ @source) do
    {:ok, origin} =
      CodeLease.prepare_publication(source, [__MODULE__, Worker, CloseWorker], host,
        server: admission
      )

    :ok = CodeLease.activate_source(source, [__MODULE__, Worker, CloseWorker], server: admission)
    origin
  end

  defp retire(origin) do
    {:ok, token} = CodeLease.quiesce_source(origin.source, server: origin.admission)
    :ok = CodeLease.complete_unload(token, server: origin.admission)
    assert :ok = Publication.retire(origin)
  end

  defp in_context(origin, fun), do: InvocationContext.with_publication(origin.source, origin, fun)

  defp publish(origin, ids, selected \\ "A", opts \\ []) do
    rows =
      Enum.map(ids, fn id ->
        %{
          id: id,
          text: id,
          actions: [
            %{action_id: "run", label: "Run", value: id},
            %{action_id: "disabled", label: "Disabled", disabled?: true}
          ]
        }
      end)

    snapshot = %{
      rows: rows,
      selected_id: selected,
      controls: [%{kind: :filter, action_id: "set_query", label: "Filter", active?: true}]
    }

    in_context(origin, fn ->
      if Publication.sidebar(origin.host, @id) do
        assert :ok = Sidebar.publish_snapshot(@source, @id, snapshot)
      else
        assert :ok =
                 Sidebar.register(@source, %{
                   id: @id,
                   display_name: "Release checks",
                   visible?: true,
                   notify_on_close?: Keyword.get(opts, :notify_on_close?, false),
                   action_handler: {__MODULE__, :report, [self()]},
                   snapshot: snapshot
                 })
      end
    end)
  end
end
