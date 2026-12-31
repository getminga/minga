defmodule MingaEditor.Shell.Traditional.SnapshotDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Layout.SurfaceRegistry
  alias MingaEditor.RenderModel.UI.Builder
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ExtensionsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.GroupedDrawer
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: Shell
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow
  alias MingaEditor.State, as: EditorState

  defmodule RecentPlaces do
    @moduledoc false
    @behaviour SnapshotDrawer
    @behaviour MingaEditor.Input.Handler

    alias Minga.RenderModel.UI.StructuredList.{Control, Row}
    alias MingaEditor.State

    @spec open(State.t()) :: State.t()
    def open(state) do
      data = %{
        offer: 1,
        query_active?: false,
        selected: 2,
        query: "",
        places: [{2, "Lobby"}, {4, "Garden"}]
      }

      GroupedDrawer.update_traditional_state(
        state,
        &Shell.open_snapshot_drawer(&1, __MODULE__, data)
      )
    end

    @impl SnapshotDrawer
    @spec input_handler() :: module()
    def input_handler, do: __MODULE__

    @impl SnapshotDrawer
    @spec same_row_targets?(map(), map()) :: boolean()
    def same_row_targets?(old, next), do: old.places == next.places

    @impl SnapshotDrawer
    @spec project(map(), boolean()) :: StructuredList.t()
    def project(data, focused?) do
      rows =
        for {id, name} <- data.places, String.contains?(name, data.query) do
          %Row{
            id: id,
            title: name,
            actions: [%Control{kind: :row_action, action_id: "choose", label: "Choose"}]
          }
        end

      %{
        StructuredList.hidden(:snapshot_drawer)
        | title: "Recent Places",
          offer: data.offer,
          selected_id: data.selected,
          focused?: focused?,
          controls: [
            %Control{kind: :filter, action_id: "set_query", label: "Filter places"},
            %Control{kind: :toolbar, action_id: "close", label: "Close"}
          ],
          rows: rows
      }
    end

    @impl SnapshotDrawer
    @spec click(State.t(), String.t(), non_neg_integer()) :: State.t()
    def click(state, "choose", id), do: update(state, &%{&1 | selected: id})
    def click(state, "close", 0), do: close(state)
    def click(state, _action, _row), do: state

    @impl SnapshotDrawer
    @spec set_query(State.t(), String.t(), :native | :keyboard) :: State.t()
    def set_query(state, query, origin) do
      update(state, fn data ->
        %{
          data
          | offer: GroupedDrawer.next_offer(),
            query: query,
            query_active?: origin == :native
        }
      end)
    end

    @impl MingaEditor.Input.Handler
    @spec handle_key(State.t(), non_neg_integer(), non_neg_integer()) ::
            MingaEditor.Input.Handler.result()
    def handle_key(state, ?j, 0), do: {:handled, update(state, &%{&1 | selected: 4})}
    def handle_key(state, ?q, 0), do: {:handled, close(state)}
    def handle_key(state, _cp, _mods), do: {:passthrough, state}

    @impl MingaEditor.Input.Handler
    @spec handle_paste(State.t(), String.t()) :: MingaEditor.Input.Handler.result()
    def handle_paste(state, _text), do: {:handled, state}

    defp close(state) do
      GroupedDrawer.update_traditional_state(
        state,
        &Shell.close_snapshot_drawer(&1, __MODULE__, nil)
      )
    end

    defp update(state, fun) do
      GroupedDrawer.update_traditional_state(state, fn shell ->
        Shell.update_snapshot_drawer(
          shell,
          __MODULE__,
          fun.(Shell.snapshot_drawer(shell, __MODULE__))
        )
      end)
    end
  end

  test "a new descriptor gets the same wire slot, focus, actions, and switcher lifetime" do
    ctx = start_editor("test document")
    send_keys_sync(ctx, "<SPC>hel")
    assert %{title: "Extensions", offer: first_offer} = snapshot(editor_state(ctx))

    Minga.Test.Call.replace_state(ctx.editor, &RecentPlaces.open/1)
    state = editor_state(ctx)
    assert %{surface: :snapshot_drawer} = FocusOwner.derive(state)

    assert %StructuredList{title: "Recent Places", instance_id: 0, offer: offer, selected_id: 2} =
             snapshot(state)

    assert offer > first_offer
    assert SurfaceRegistry.rect_for(state, :snapshot_drawer) != nil

    send_gui_action_sync(ctx, {:surface_action, 8, first_offer, "close", 0})
    assert snapshot(editor_state(ctx)).offer == offer
    send_keys_sync(ctx, "j")
    assert %{offer: ^offer, selected_id: 4} = snapshot(editor_state(ctx))

    assert %{filter_offer: filter_offer} = SnapshotDrawer.shown(state)
    refute filter_offer == offer

    assert Enum.any?(
             snapshot(state).controls,
             &(&1.action_id == "filter_offer" and &1.value == "#{filter_offer}")
           )

    send_gui_action_sync(ctx, {:surface_action_payload, 8, offer, "set_query", 0, 0, "Gar"})
    assert snapshot(editor_state(ctx)).offer == offer

    send_gui_action_sync(
      ctx,
      {:surface_action_payload, 8, filter_offer, "set_query", 0, 0, "Gar"}
    )

    assert %{offer: filtered_offer, rows: [%{id: 4}]} = snapshot(editor_state(ctx))
    assert filtered_offer > offer

    send_gui_action_sync(
      ctx,
      {:surface_action_payload, 8, filter_offer, "set_query", 0, 0, "Lob"}
    )

    assert %{offer: current, rows: [%{id: 2}], selected_id: 4} = snapshot(editor_state(ctx))

    send_gui_action_sync(ctx, {:surface_action, 8, offer, "choose", 2})
    send_gui_action_sync(ctx, {:surface_action, 8, current, "choose", 4})
    assert snapshot(editor_state(ctx)).selected_id == 4
    send_gui_action_sync(ctx, {:surface_action, 8, current, "choose", 2})
    assert snapshot(editor_state(ctx)).selected_id == 2

    send_keys_sync(ctx, "<Space>,")
    covered = editor_state(ctx)
    assert %{surface: :picker} = FocusOwner.derive(covered)
    assert snapshot(covered).offer == 0
    assert SurfaceRegistry.rect_for(covered, :snapshot_drawer) == nil
    send_gui_action_sync(ctx, {:surface_action, 8, current, "close", 0})
    send_keys_sync(ctx, "<Esc>")
    state = editor_state(ctx)
    assert %{surface: :snapshot_drawer} = FocusOwner.derive(state)
    assert %{offer: restored, selected_id: 2, rows: [%{id: 2}]} = snapshot(state)
    assert restored > current
    assert SnapshotDrawer.shown(state).filter_offer != filter_offer

    send_gui_action_sync(
      ctx,
      {:surface_action_payload, 8, filter_offer, "set_query", 0, 0, "Gar"}
    )

    assert snapshot(editor_state(ctx)).offer == restored

    send_gui_action_sync(ctx, {:surface_action, 8, current, "close", 0})
    assert snapshot(editor_state(ctx)).offer == restored
    send_keys_sync(ctx, "q")
    state = editor_state(ctx)
    assert ExtensionsDrawerWorkflow.focused?(state)
    assert %{title: "Extensions", offer: restored_extensions} = snapshot(state)
    assert restored_extensions > restored
    send_gui_action_sync(ctx, {:surface_action, 8, restored_extensions, "close", 0})
    assert snapshot(editor_state(ctx)).offer == 0
  end

  test "reusing a wire row ID for another logical target renews the offer" do
    ctx = start_editor("test document")
    Minga.Test.Call.replace_state(ctx.editor, &RecentPlaces.open/1)
    assert %{offer: offer, selected_id: 2} = snapshot(editor_state(ctx))

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      GroupedDrawer.update_traditional_state(state, fn shell ->
        drawer = Shell.snapshot_drawer(shell, RecentPlaces)
        changed = %{drawer | places: [{2, "Lobby"}, {4, "Porch"}]}
        Shell.update_snapshot_drawer(shell, RecentPlaces, changed)
      end)
    end)

    assert %{offer: new_offer, rows: [_, %{id: 4, title: "Porch"}]} = snapshot(editor_state(ctx))
    assert new_offer > offer
    send_gui_action_sync(ctx, {:surface_action, 8, offer, "choose", 4})
    assert snapshot(editor_state(ctx)).selected_id == 2
    send_gui_action_sync(ctx, {:surface_action, 8, new_offer, "choose", 4})
    assert snapshot(editor_state(ctx)).selected_id == 4
  end

  test "identical reopen and reconnect retire held callbacks, but in-place reset does not" do
    ctx = start_editor("test document")
    state = ctx |> editor_state() |> RecentPlaces.open()
    first = SnapshotDrawer.shown(state)
    queued_row = {:surface_action, 8, first.model.offer, "choose", 4}
    queued_edit = {:surface_action_payload, 8, first.filter_offer, "set_query", 0, 0, "Gar"}

    sent_query = fn current ->
      SnapshotDrawer.payload(current, first.filter_offer, "set_query", 0, 0, "Gar")
    end

    reset = fn origin ->
      frontend = state.frontend

      EditorState.accept_frontend_ready(
        state,
        frontend.terminal_viewport,
        frontend.capabilities,
        frontend.text_inset,
        origin
      )
      |> SnapshotDrawer.synchronize_filter()
    end

    in_place = reset.(:in_place_reset)
    assert SnapshotDrawer.shown(in_place).filter_offer == first.filter_offer
    assert snapshot(in_place).offer == first.model.offer
    assert snapshot(sent_query.(in_place)).rows |> Enum.map(& &1.title) == ["Garden"]
    Minga.Test.Call.replace_state(ctx.editor, fn _ -> in_place end)
    send_gui_action_sync(ctx, queued_row)
    assert snapshot(editor_state(ctx)).selected_id == 4

    reconnected = reset.(:new_connection)
    current = SnapshotDrawer.shown(reconnected)
    refute current.filter_offer == first.filter_offer
    refute current.model.offer == first.model.offer
    assert current.model.rows == first.model.rows
    Minga.Test.Call.replace_state(ctx.editor, fn _ -> reconnected end)
    send_gui_action_sync(ctx, queued_row)
    send_gui_action_sync(ctx, queued_edit)

    assert %{offer: new_offer, selected_id: 2, rows: [%{id: 2}, %{id: 4}]} =
             snapshot(editor_state(ctx))

    assert new_offer == current.model.offer
    send_gui_action_sync(ctx, {:surface_action, 8, new_offer, "choose", 4})
    assert snapshot(editor_state(ctx)).selected_id == 4

    reopened = state |> SnapshotDrawer.click(first.model.offer, "close", 0) |> RecentPlaces.open()
    assert snapshot(reopened).title == first.model.title
    assert snapshot(reopened).rows == first.model.rows
    refute SnapshotDrawer.shown(reopened).filter_offer == first.filter_offer
    assert sent_query.(reopened) == reopened
    assert SnapshotDrawer.click(reopened, first.filter_offer, "finish_filter", 0) == reopened

    blurred = GroupedDrawer.update_traditional_state(reopened, &Shell.blur_drawer/1)
    refute Enum.any?(snapshot(blurred).controls, &(&1.action_id == "filter_offer"))
    refocused = GroupedDrawer.update_traditional_state(blurred, &Shell.focus_drawer/1)

    refute SnapshotDrawer.shown(refocused).filter_offer ==
             SnapshotDrawer.shown(reopened).filter_offer
  end

  test "the drawer encodes the active window and a covered leader origin cannot open a picker" do
    ctx = start_editor("test document")
    Minga.Test.Call.replace_state(ctx.editor, &RecentPlaces.open/1)
    state = editor_state(ctx)
    live = SnapshotDrawer.shown(state)
    owner = FocusOwner.derive(state)
    assert %{surface: :snapshot_drawer, responder: :editor_view, generation: 0} = owner
    assert owner.window_id == state.workspace.windows.active

    assert {<<0xAA, 10::16, 0, 21, window::32, 0::32>>, _cache} =
             FocusOwnerEncoder.encode(owner, %Caches{})

    assert window == owner.window_id
    refute FocusOwner.document_keyboard?(state)

    send_gui_action_sync(ctx, {:space_leader_gesture, :begin})
    Minga.Test.Call.replace_state(ctx.editor, &ActMenuWorkflow.open_file(&1, :caret))
    covered = editor_state(ctx)
    assert %{surface: :act_menu} = FocusOwner.derive(covered)
    refute snapshot(covered).focused?

    assert SnapshotDrawer.payload(covered, live.filter_offer, "set_query", 0, 0, "Gar") ==
             covered

    send_gui_action_sync(ctx, {:space_leader_gesture, {:chord, ?,, 0}})
    assert %{surface: :act_menu} = FocusOwner.derive(editor_state(ctx))

    send_keys_sync(ctx, "<Esc>")
    restored = editor_state(ctx)
    assert FocusOwner.derive(restored) == owner
    assert snapshot(restored).focused?
    refute SnapshotDrawer.shown(restored).filter_offer == live.filter_offer
  end

  test "a drawer opens under the modal and takes focus only after the switcher closes" do
    ctx = start_editor("first line\nsecond line")
    send_keys_sync(ctx, "<Space>hel")
    assert %{offer: extensions_offer} = snapshot(editor_state(ctx))

    send_keys_sync(ctx, "<Space>,")
    assert %{surface: :picker} = FocusOwner.derive(editor_state(ctx))

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ToolsDrawerWorkflow.open(state, :all, statuses: [], check_updates?: false)
    end)

    assert %{surface: :picker} = FocusOwner.derive(editor_state(ctx))
    assert snapshot(editor_state(ctx)).offer == 0
    send_gui_action_sync(ctx, {:surface_action, 8, extensions_offer, "close", 0})
    send_keys_sync(ctx, "query")
    assert %{surface: :picker} = FocusOwner.derive(editor_state(ctx))
    assert buffer_content(ctx) == "first line\nsecond line"

    send_keys_sync(ctx, "<Esc>")
    assert %{title: "Tools", focused?: true, offer: tools_offer} = snapshot(editor_state(ctx))
    assert tools_offer > extensions_offer

    send_gui_action_sync(ctx, {:surface_action, 8, tools_offer, "close", 0})

    assert %{title: "Extensions", focused?: true, offer: restored_offer} =
             snapshot(editor_state(ctx))

    assert restored_offer > tools_offer

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      GroupedDrawer.update_traditional_state(state, &Shell.blur_drawer/1)
    end)

    assert %{title: "Extensions", focused?: false, offer: ^restored_offer} =
             snapshot(editor_state(ctx))

    send_keys_sync(ctx, "ix<Esc>")
    assert buffer_content(ctx) == "xfirst line\nsecond line"
    assert snapshot(editor_state(ctx)).title == "Extensions"
  end

  defp snapshot(state) do
    {ui, _cache} = Builder.build_ui_cached(Context.from_editor_state(state), nil, nil)
    Enum.find(ui.structured_lists, &(&1.surface_id == :snapshot_drawer))
  end
end
