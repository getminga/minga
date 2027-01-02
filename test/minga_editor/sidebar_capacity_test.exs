defmodule MingaEditor.SidebarCapacityTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Publication
  alias Minga.Project.FileTree, as: ProjectFileTree
  alias MingaEditor.Commands.FileTree
  alias MingaEditor.Extension.{NativeFocus, PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Offers, View}
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.SidebarCapacity
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.UI.Picker.ThemeSource

  test "only a newer sample of an acknowledged context can retire or restore an offer" do
    pid = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(pid)

    for {edge, id} <- [left: "left", right: "right"] do
      :ok =
        Sidebar.register(host, :config, id: id, display_name: id, placement: edge, visible?: true)
    end

    :ok = Sidebar.focus(host, :config, "right")

    state =
      TestHelpers.base_state(rendering: :disabled, panel_publication: host)
      |> SidebarCapacity.connect()
      |> View.capture()

    assert {nil, nil} = View.frame(state)

    assert {:sidebar_layout, {token, epoch}, nil} =
             binding = PanelOffers.frame_binding(state, nil)

    sample = fn seq, count -> {:sidebar_capacity, token, epoch, seq, count} end
    assert :stale = SidebarCapacity.observe(state, sample.(1, 2))
    state = PanelOffers.frame_applied(state, binding)
    assert {:accepted, wide} = SidebarCapacity.observe(state, sample.(1, 2))
    {_, {:pair, left, right} = pair} = View.frame(wide)
    wide = PanelOffers.frame_applied(wide, PanelOffers.frame_binding(wide, pair))
    left_click = {:simple, left.offer, "close", 0}
    right_click = {:simple, right.offer, "close", 0}
    assert Offers.offered?(wide, left_click)
    assert Offers.offered?(wide, right_click)
    assert {:accepted, narrow} = SidebarCapacity.observe(wide, sample.(2, 1))
    refute Offers.offered?(narrow, left_click)
    assert Offers.offered?(narrow, right_click)
    assert NativeFocus.observe(narrow, :rail, :enter, left.offer) == narrow
    assert {:accepted, restored} = SidebarCapacity.observe(narrow, sample.(4, 2))
    assert :stale = SidebarCapacity.observe(restored, sample.(3, 0))
    assert :stale = SidebarCapacity.observe(restored, sample.(4, 0))
    assert :stale = SidebarCapacity.observe(restored, sample.(5, 3))
    {_, {:pair, fresh, peer}} = View.frame(restored)
    refute fresh.offer == left.offer
    assert peer.offer == right.offer
    refute Offers.offered?(restored, left_click)
    assert :stale = SidebarCapacity.observe(SidebarCapacity.connect(restored), sample.(5, 0))
  end

  test "focusing Notebook does not replace the selected left extension with File Tree" do
    {state, host} = with_empty_tree()

    :ok =
      Sidebar.register(host, :config, id: "bookmarks", display_name: "Bookmarks", visible?: true)

    :ok = Sidebar.focus(host, :config, "bookmarks")
    state = View.capture(state)
    {%{id: "bookmarks"}, {:pair, left, right}} = View.frame(state)
    state = acknowledge(state)

    focused = NativeFocus.observe(state, :rail, :enter, right.offer)
    {%{id: "bookmarks", focused?: false}, {:pair, retained, _}} = View.frame(focused)
    assert retained.offer == left.offer
    assert %{id: "notebook", focused?: true} = View.right_frame(focused)

    :ok = Sidebar.focus(host, :config, "bookmarks")
    left_focused = View.capture(focused)

    assert {%{id: "bookmarks", focused?: true}, {:pair, same_left, same_right}} =
             View.frame(left_focused)

    assert same_left.offer == left.offer
    assert same_right.offer == right.offer
    assert %{focused?: false} = View.right_frame(left_focused)
  end

  test "native Notebook focus survives narrow picker cover and does not give the slot to File Tree" do
    {state, host} = with_empty_tree()
    state = state |> SidebarCapacity.connect() |> View.capture() |> acknowledge() |> resize(1, 2)
    state = FileTree.focus_tree(state)
    {_, right} = View.frame(state)
    state = acknowledge(state)

    assert %{surface: :file_tree} = FocusOwner.derive(state)
    focused = NativeFocus.observe(state, :rail, :enter, right.offer)
    assert %{surface: :sessions_sidebar} = FocusOwner.derive(focused)
    assert %{id: "file_tree", focused?: false} = Sidebar.active_left(focused)
    assert %{status: :empty} = file_tree_model(focused)

    covered = focused |> PickerUI.open(ThemeSource) |> resize(2, 1)
    assert %{surface: :picker} = FocusOwner.derive(covered)
    assert %{id: "notebook", offer: offer, focused?: false} = View.right_frame(covered)
    assert offer == right.offer
    assert %{status: :hidden} = file_tree_model(covered)

    uncovered = covered |> NativeFocus.observe(:rail, :leave, offer) |> PickerUI.close()
    assert %{id: "notebook", offer: ^offer, focused?: true} = View.right_frame(uncovered)
    assert %{surface: :sessions_sidebar} = FocusOwner.derive(uncovered)
    assert %{status: :hidden} = file_tree_model(uncovered)

    :ok = Sidebar.unregister(host, :config, "notebook")
    removed = View.capture(covered)

    :ok =
      Sidebar.register(host, :config,
        id: "notebook",
        display_name: "Replacement",
        placement: :right,
        visible?: true
      )

    replaced = removed |> resize(3, 2) |> acknowledge() |> PickerUI.close()
    assert %{id: "notebook", offer: new_offer, focused?: false} = View.right_frame(replaced)
    assert new_offer != offer
    refute Offers.offered?(replaced, {:simple, offer, "close", 0})
  end

  test "withdrawing a focused File Tree releases keyboard scope and invalidates its old close" do
    {state, _host} = with_empty_tree()
    state = state |> SidebarCapacity.connect() |> View.capture() |> acknowledge() |> resize(1, 2)
    state = FileTree.focus_tree(state)
    assert %{surface: :file_tree} = FocusOwner.derive(state)
    %{close_hint: %{id: close_id}} = file_tree_model(state)

    zero = resize(state, 2, 0)
    assert %{status: :hidden} = file_tree_model(zero)
    refute FocusOwner.derive(zero).surface == :file_tree

    reopened = zero |> FileTree.dismiss() |> FileTree.toggle()
    assert %{status: :hidden} = file_tree_model(reopened)
    assert %{surface: :editor} = FocusOwner.derive(reopened)

    recovered = resize(zero, 3, 2)
    assert %{status: :empty, close_hint: %{id: fresh_id}} = file_tree_model(recovered)
    assert fresh_id != close_id

    assert %{status: :empty} =
             recovered
             |> GuiActionHandler.dispatch({:execute_command, close_id})
             |> file_tree_model()

    assert %{status: :hidden} =
             recovered
             |> GuiActionHandler.dispatch({:execute_command, fresh_id})
             |> file_tree_model()
  end

  test "a visible empty File Tree can be closed while Notebook owns the keyboard" do
    {state, _host} = with_empty_tree()
    {_, right} = View.frame(state)
    focused = state |> acknowledge() |> NativeFocus.observe(:rail, :enter, right.offer)
    %{close_hint: %{id: close_id}} = file_tree_model(focused)
    closed = GuiActionHandler.dispatch(focused, {:execute_command, close_id})

    assert %{status: :hidden} = file_tree_model(closed)
    assert %{id: "notebook", focused?: true} = View.right_frame(closed)
  end

  defp with_empty_tree do
    pid = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(pid)

    :ok =
      Sidebar.register(host, :config,
        id: "notebook",
        display_name: "Notebook",
        placement: :right,
        visible?: true
      )

    tree = ProjectFileTree.new("/project") |> ProjectFileTree.put_entries([])
    file_tree = FileTreeState.open(%FileTreeState{}, tree, nil)
    state = TestHelpers.base_state(rendering: :disabled, panel_publication: host)
    workspace = Workspace.set_file_tree(state.workspace, file_tree)
    {%{state | workspace: workspace} |> FileTree.focus_tree(), host}
  end

  defp acknowledge(state) do
    {_, offers} = View.frame(state)
    PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, offers))
  end

  defp resize(state, seq, count) do
    %{context: {token, epoch}} = state.extension_surfaces.sidebar_view.layout

    {:accepted, next} =
      SidebarCapacity.observe(state, {:sidebar_capacity, token, epoch, seq, count})

    next
  end

  defp file_tree_model(state), do: state |> Context.from_editor_state() |> FileTreeBuilder.build()
end
