defmodule MingaEditor.Extension.SidebarPairTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Publication
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Offers, View}
  alias MingaEditor.RenderPipeline.TestHelpers

  test "same row numbers resolve independently and a stale offer cannot follow focus" do
    pid = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(pid)

    for {placement, id} <- [right: "outline", left: "bookmarks"] do
      assert :ok =
               Sidebar.register(host, :config, %{
                 id: id,
                 display_name: id,
                 placement: placement,
                 visible?: true,
                 snapshot: %{rows: [%{id: id, text: id}]},
                 action_handler: fn state, action, context ->
                   send(self(), {action, context.item_id})
                   state
                 end
               })
    end

    assert :ok = Sidebar.focus(host, :config, "outline")

    state =
      TestHelpers.base_state(rendering: :disabled, panel_publication: host) |> View.capture()

    {left, {:pair, _, right} = pair} = View.frame(state)
    assert left.id == "bookmarks"
    refute left.offer == right.offer
    left_click = {:simple, left.offer, "visit", 1}
    right_click = {:simple, right.offer, "visit", 1}
    refute Offers.offered?(state, right_click)
    state = PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, pair))
    state = Offers.dispatch(state, left_click)
    assert_received {"visit", "bookmarks"}
    state = Offers.dispatch(state, right_click)
    assert_received {"visit", "outline"}

    assert :ok =
             Sidebar.publish_snapshot(host, :config, "outline", %{
               rows: [%{id: "new", text: "New"}]
             })

    state = View.capture(state)
    refute Offers.offered?(state, right_click)
    assert Offers.offered?(state, left_click)
    {_, {:pair, _, fresh} = next} = View.frame(state)
    fresh_click = {:simple, fresh.offer, "visit", 1}
    refute Offers.offered?(state, fresh_click)
    state = PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, next))
    refute Offers.offered?(state, right_click)
    Offers.dispatch(state, fresh_click)
    assert_received {"visit", "new"}
  end
end
