defmodule MingaEditor.SidebarCapacityTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Publication
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Offers, View}
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.SidebarCapacity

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
end
