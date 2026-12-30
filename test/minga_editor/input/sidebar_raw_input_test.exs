defmodule MingaEditor.Input.SidebarRawInputTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CallbackInvoker, CodeLease, InvocationContext, Publication}
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.FocusTree
  alias MingaEditor.FocusTree.Node
  alias MingaEditor.Input.{Handler, Router}
  alias MingaEditor.Layout
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State

  @source {:extension, :sidebar_input_probe}
  @id "sidebar_input_probe"

  test "raw pointer input uses the current displayed rows and an active callback lease" do
    host = start_host()
    lease = start_supervised!({CodeLease, name: nil})
    {:ok, origin} = CodeLease.prepare_publication(@source, [__MODULE__], host, server: lease)
    :ok = CodeLease.activate_source(@source, [__MODULE__], server: lease)

    assert :ok =
             InvocationContext.with_publication(@source, origin, fn ->
               Sidebar.register(@source, %{
                 id: @id,
                 display_name: "Input probe",
                 visible?: true,
                 input_handler: __MODULE__,
                 snapshot: %{rows: [%{id: "a", text: "A"}, %{id: "b", text: "B"}]}
               })
             end)

    state = host |> fixture() |> pin_cell_sidebar()
    row = 1
    col = 0
    original_target = Router.mouse_target(state, row, col, :left, :press)

    focused = Router.dispatch_mouse(state, row, col, :left, 0, :press, 1)
    assert_received {:sidebar_press, @id, {:ok, %{focused?: true}}}

    assert :ok =
             InvocationContext.with_publication(@source, origin, fn ->
               Sidebar.publish_snapshot(@source, @id, %{
                 rows: [%{id: "b", text: "B"}, %{id: "a", text: "A"}]
               })
             end)

    previous_tree = state.render.focus_tree
    updated = View.capture(focused)
    updated = put_in(updated.render.focus_tree, previous_tree)
    assert Router.dispatch_mouse(updated, row, col, :left, 0, :press, 1) == updated
    refute_received {:sidebar_press, _, _}

    fresh = pin_cell_sidebar(updated)
    refute Router.mouse_target(fresh, row, col, :left, :press) == original_target

    Router.dispatch_mouse(fresh, row, col, :left, 0, :press, 1)
    assert_received {:sidebar_press, @id, {:ok, %{focused?: true}}}

    assert {:ok, _} = CodeLease.quiesce_source(@source, server: lease)
    Router.dispatch_mouse(fresh, row, col, :left, 0, :press, 1)
    refute_received {:sidebar_press, _, _}
  end

  test "a specialized handler cannot enter its callback after the slot is withdrawn" do
    host = start_host()
    lease = start_supervised!({CodeLease, name: nil})
    {:ok, origin} = CodeLease.prepare_publication(@source, [__MODULE__], host, server: lease)
    :ok = CodeLease.activate_source(@source, [__MODULE__], server: lease)

    InvocationContext.with_publication(@source, origin, fn ->
      assert :ok =
               Sidebar.register(@source, %{id: @id, display_name: "Input probe", visible?: true})

      %{key: key, revision: revision} = Publication.sidebar(host, @id)
      state = fixture(host)
      node = Node.new({:custom, :sidebar}, {0, 0, 30, 10}, ref: @id)
      assert :ok = Sidebar.unregister(@source, @id)

      assert {:error,
              {:source_unavailable, @source, __MODULE__, :handle_mouse_at_node, :panel_changed}} =
               InvocationContext.with_panel({origin, {key, revision}}, {:action, nil}, fn ->
                 CallbackInvoker.invoke_in_activation(
                   @source,
                   origin.activation,
                   __MODULE__,
                   :handle_mouse_at_node,
                   [state, node, 1, 1, :left, 0, :press, 1],
                   :sidebar_mouse,
                   lease
                 )
               end)
    end)

    refute_received {:sidebar_press, _, _}
  end

  test "generic mouse input drops old coordinates when pointer focus captures reordered rows" do
    host = start_host()

    assert :ok =
             Sidebar.register(host, :config, %{
               id: @id,
               display_name: "Input probe",
               visible?: true,
               snapshot: %{rows: [%{id: "a", text: "A"}, %{id: "b", text: "B"}]},
               action_handler: fn state, "mouse", context ->
                 send(self(), {:generic_mouse, context})
                 state
               end
             })

    state = host |> fixture() |> pin_cell_sidebar()
    old = Publication.sidebar(host, @id)

    node =
      Node.new({:custom, :sidebar}, {0, 0, 30, 10}, ref: @id, target_version: old.value.revision)

    assert :ok =
             Sidebar.publish_snapshot(host, :config, @id, %{
               rows: [%{id: "b", text: "B"}, %{id: "a", text: "A"}]
             })

    assert {:handled, focused} =
             MingaEditor.Input.Sidebar.handle_mouse_at_node(
               state,
               node,
               1,
               0,
               :left,
               0,
               :press,
               1
             )

    refute_received {:generic_mouse, _}

    current = Publication.sidebar(host, @id)
    node = %{node | target_version: current.value.revision}

    assert {:handled, _} =
             MingaEditor.Input.Sidebar.handle_mouse_at_node(
               focused,
               node,
               1,
               0,
               :left,
               0,
               :press,
               1
             )

    assert_received {:generic_mouse, %{row: 1, col: 0}}
  end

  test "the SDK reads the Editor’s current selection from inside a sidebar callback" do
    host = start_host()

    assert :ok =
             Sidebar.register(host, :config, %{
               id: @id,
               display_name: "Input probe",
               visible?: true,
               focused?: true,
               action_handler: fn state, "probe", _context ->
                 send(self(), {:reported_state, Sidebar.state(host, :config, @id)})
                 state
               end
             })

    state = fixture(host)
    focused = Sidebar.dispatch_action(host, state, @id, "probe", %{})
    assert_received {:reported_state, {:ok, %{visible?: true, focused?: true}}}

    released = Sidebar.leave_extension_focus(focused)
    assert %{id: @id, focused?: false} = Sidebar.active_in_editor(released)
    Sidebar.dispatch_action(host, released, @id, "probe", %{})

    assert_received {:reported_state, {:ok, %{visible?: true, focused?: false}}}
  end

  @doc "Records a native mouse event delivered through the leased specialized handler."
  @spec handle_mouse_at_node(
          State.t(),
          Node.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: Handler.result()
  def handle_mouse_at_node(state, node, _row, _col, :left, _mods, :press, _count) do
    send(self(), {:sidebar_press, node.ref, Sidebar.state(@source, @id)})
    {:handled, state}
  end

  defp start_host do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    host
  end

  defp fixture(host), do: TestHelpers.base_state(panel_publication: host) |> View.capture()

  defp pin_cell_sidebar(state) do
    layout = Layout.get(state)
    {row, _col, width, height} = layout.editor_area
    editor_area = {row, 30, width - 30, height}

    layout = %{
      layout
      | file_tree: {row, 0, 30, height},
        editor_area: editor_area,
        window_layouts: %{1 => %{total: editor_area, content: editor_area, sidebar: nil}}
    }

    state = put_in(state.render.layout, layout)
    put_in(state.render.focus_tree, FocusTree.from_state(state))
  end
end
