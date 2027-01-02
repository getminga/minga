defmodule MingaEditor.Extension.SidebarRelocationTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CodeLease, InvocationContext, Publication}
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.{Offers, View}
  alias MingaEditor.RenderPipeline.TestHelpers

  @source {:extension, :local_bookmarks}

  setup do
    owner = start_supervised!({Publication, name: nil})
    {:ok, host} = Publication.host(owner)
    lease = start_supervised!({CodeLease, name: nil})
    {:ok, origin} = CodeLease.prepare_publication(@source, [__MODULE__], host, server: lease)
    :ok = CodeLease.activate_source(@source, [__MODULE__], server: lease)
    %{host: host, origin: origin}
  end

  @spec visit(MingaEditor.State.t(), String.t(), map()) :: MingaEditor.State.t()
  def visit(state, "visit", context) do
    send(self(), {:visited, context.item_id})
    state
  end

  defp register(origin, id, options) do
    InvocationContext.with_publication(@source, origin, fn ->
      attrs = [
        id: id,
        display_name: id,
        visible?: true,
        pointer_only?: true,
        action_handler: {__MODULE__, :visit}
      ]

      :ok = Sidebar.register(@source, attrs ++ options)

      :ok =
        Sidebar.publish_snapshot(@source, id, %{
          rows: [%{id: "one", text: "First"}, %{id: "two", text: "Second"}],
          selected_id: "two"
        })
    end)
  end

  defp capture(host) do
    TestHelpers.base_state(rendering: :disabled, panel_publication: host) |> View.capture()
  end

  defp acknowledge(state, target) do
    PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target))
  end

  test "an admitted extension can own right without changing the default", ctx do
    register(ctx.origin, "bookmarks", [])
    register(ctx.origin, "outline", placement: :right)
    state = capture(ctx.host)
    assert {%{placement: :left}, {:pair, _, right} = pair} = View.frame(state)
    assert %{placement: :right, source: @source} = right.slot.value
    click = {:simple, right.offer, "visit", 2}
    refute Offers.offered?(state, click)
    state = acknowledge(state, pair)
    Offers.dispatch(state, click)
    assert_received {:visited, "two"}

    InvocationContext.with_publication(@source, ctx.origin, fn ->
      :ok = Sidebar.unregister(@source, "outline")
    end)

    refute Offers.offered?(state, click)
    assert {%{id: "bookmarks"}, %{provider: :extension}} = View.frame(View.capture(state))
  end

  test "passive trusted config relocation keeps the destination row and acknowledged offer",
       ctx do
    register(ctx.origin, "bookmarks", [])
    register(ctx.origin, "fallback", placement: :right)
    host = ctx.host
    :ok = Sidebar.register(host, :config, id: "moving", display_name: "Moving", placement: :right)
    :ok = Sidebar.focus(host, :config, "moving")
    state = capture(host)
    {_, {:pair, left, moving} = pair} = View.frame(state)
    state = acknowledge(state, pair)
    held = {:simple, moving.offer, "close", 0}
    assert Offers.offered?(state, held)

    # Commit through the same batch boundary as an accepted config reload.
    entry = %{moving.slot.value | placement: :left, priority: 1, focus_request: nil}
    declarations = %{entries: %{"moving" => entry}, replacements: %{}}
    :ok = Publication.publish_config_ui(host, [], %{}, declarations)
    state = View.capture(state)
    {_, {:pair, retained, fallback} = replacement} = View.frame(state)
    assert retained.offer == left.offer
    assert retained.selected == 2
    assert retained.slot.value.id == "bookmarks"
    assert fallback.slot.value.id == "fallback"
    refute View.right_frame(state).focused?
    refute Offers.offered?(state, held)
    state = acknowledge(state, replacement)
    refute Offers.offered?(state, held)
    Offers.dispatch(state, {:simple, left.offer, "visit", 2})
    assert_received {:visited, "two"}

    :ok = Sidebar.publish_snapshot(host, :config, "moving", %{rows: [%{id: "new", text: "New"}]})
    state = View.capture(state)
    assert {%{id: "bookmarks"}, {:pair, retained, _}} = View.frame(state)
    assert retained.offer == left.offer

    :ok = Sidebar.focus(host, :config, "moving")
    {%{id: "moving", focused?: true}, {:pair, activated, peer}} = View.frame(View.capture(state))
    refute activated.offer == moving.offer
    assert peer.offer == fallback.offer
  end

  test "invalid placements cannot change an existing registration", %{host: host} do
    attrs = %{id: "notes", display_name: "Notes", placement: :right}
    :ok = Sidebar.register(host, :config, attrs)

    for invalid <- [nil, :bottom, "right", 3] do
      assert {:error, {:invalid, :placement}} =
               Sidebar.register(host, :config, %{attrs | placement: invalid})

      assert %{placement: :right} = Sidebar.get(host, "notes")
    end
  end
end
