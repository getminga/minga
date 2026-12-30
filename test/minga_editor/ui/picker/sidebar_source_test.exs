defmodule MingaEditor.UI.Picker.SidebarSourceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Item

  @id "test_outline"
  @label "Extension Outline"

  setup do
    ctx = start_editor("original file\nsecond line\nthird line")
    source = {:extension, ctx.sidebar_registry}
    host = editor_state(ctx).extension_surfaces.panel_publication
    lease = start_supervised!(Supervisor.child_spec({CodeLease, name: nil}, id: make_ref()))
    {:ok, origin} = CodeLease.prepare_publication(source, [__MODULE__], host, server: lease)
    :ok = CodeLease.activate_source(source, [__MODULE__], server: lease)

    ctx = Map.put(ctx, :publication_origin, origin)

    assert :ok =
             in_context(ctx, fn ->
               Sidebar.register(host, source, %{
                 id: @id,
                 display_name: @label,
                 description: "Symbols from the enabled extension",
                 action_handler: {__MODULE__, :sidebar_action, [host, self()]}
               })
             end)

    %{ctx: ctx, source: source}
  end

  test "opens a hidden action-only sidebar by key and closes it through the Open menu", %{
    ctx: ctx,
    source: source
  } do
    assert %{visible?: false} = Sidebar.get(editor_state(ctx), @id)

    send_keys_sync(ctx, "<SPC>osunmatched")

    assert %Picker{
             title: "Sidebars",
             empty: %{why: "Try another sidebar name or clear the search."}
           } =
             picker_state(ctx)

    send_keys_sync(ctx, "<Esc><SPC>osoutline")

    assert %Item{
             id: {^source, @id},
             label: @label,
             description: "Symbols from the enabled extension",
             annotation: nil,
             active: false
           } = Picker.selected_item(picker_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert_receive {:sidebar_action, ^source, "activate"}
    assert %{id: @id} = Sidebar.active_left(editor_state(ctx))
    refute picker_open?(ctx)

    send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
    send_gui_action_sync(ctx, {:which_key_press, "SPC", ?o, 0})
    send_gui_action_sync(ctx, {:which_key_press, "SPC o", ?s, 0})

    {generation, activation_id, item} = offered_outline(ctx, source)
    assert %Item{annotation: nil, active: true} = item
    send_gui_action_sync(ctx, {:picker_item_activate, generation, activation_id})

    assert_receive {:sidebar_action, ^source, "toggle"}
    assert %{visible?: false} = Sidebar.get(editor_state(ctx), @id)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "original file\nsecond line\nthird line"
  end

  test "the leader reopens the picker from a focused generic sidebar", %{ctx: ctx, source: source} do
    send_keys_sync(ctx, "<SPC>osoutline<CR>")
    assert_receive {:sidebar_action, ^source, "activate"}
    assert %{id: @id, focused?: true} = Sidebar.active_left(editor_state(ctx))

    send_keys_sync(ctx, "j")
    assert_receive {:sidebar_key, ?j}

    send_keys_sync(ctx, "<SPC>osoutline")
    assert %Item{active: true} = Picker.selected_item(picker_state(ctx))
    assert %{id: @id, focused?: true} = Sidebar.active_left(editor_state(ctx))
    refute_received {:sidebar_key, _}

    send_keys_sync(ctx, "<CR>")
    assert_receive {:sidebar_action, ^source, "toggle"}
    assert Sidebar.active_left(editor_state(ctx)) == nil
    assert buffer_content(ctx) == "original file\nsecond line\nthird line"
  end

  test "a registered sidebar without a handler is discoverable but cannot run an action", %{
    ctx: ctx,
    source: source
  } do
    assert :ok =
             in_context(ctx, fn ->
               Sidebar.register(ctx.publication_origin.host, source, %{
                 id: "read_only",
                 display_name: "Read-only sidebar"
               })
             end)

    send_keys_sync(ctx, "<SPC>osRead-only")

    assert %Item{id: {^source, "read_only"}, annotation: "No action handler"} =
             Picker.selected_item(picker_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert notice_message(ctx) == "Sidebar Read-only sidebar has no action handler"
    assert %{visible?: false} = Sidebar.get(editor_state(ctx), "read_only")
  end

  test "uses the active registry entry at selection rather than the displayed current marker", %{
    ctx: ctx,
    source: source
  } do
    send_keys_sync(ctx, "<SPC>osoutline")
    assert %Item{active: false, annotation: nil} = Picker.selected_item(picker_state(ctx))

    assert :ok =
             in_context(ctx, fn ->
               Sidebar.set_visible(ctx.publication_origin.host, source, @id, true)
             end)

    send_keys_sync(ctx, "<CR>")

    assert_receive {:sidebar_action, ^source, "toggle"}
    assert %{visible?: false} = Sidebar.get(editor_state(ctx), @id)
  end

  for change <- [:unregistered, :replaced, :quiescing, :quiescing_replacement] do
    test "a #{change} sidebar selection reports unavailability without dispatching", %{
      ctx: ctx,
      source: source
    } do
      if unquote(change) == :quiescing_replacement do
        assert :ok = Sidebar.replace(ctx.publication_origin.host, "sessions", @id)
      end

      send_keys_sync(ctx, "<SPC>os")
      {generation, activation_id, _item} = offered_outline(ctx, source)

      case unquote(change) do
        quiescing when quiescing in [:quiescing, :quiescing_replacement] ->
          origin = ctx.publication_origin
          assert {:ok, _token} = CodeLease.quiesce_source(source, server: origin.admission)
          assert %{source: ^source} = Sidebar.get(editor_state(ctx), @id)

        :unregistered ->
          assert :ok =
                   in_context(ctx, fn ->
                     Sidebar.unregister(ctx.publication_origin.host, source, @id)
                   end)

        :replaced ->
          assert :ok =
                   in_context(ctx, fn ->
                     Sidebar.unregister(ctx.publication_origin.host, source, @id)
                   end)

          assert :ok =
                   Sidebar.register(ctx.publication_origin.host, :config, %{
                     id: @id,
                     display_name: "Replacement Outline",
                     action_handler:
                       {__MODULE__, :sidebar_action, [ctx.publication_origin.host, self()]}
                   })
      end

      send_gui_action_sync(ctx, {:picker_item_activate, generation, activation_id})

      assert notice_message(ctx) == "Sidebar Extension Outline is no longer available"
      refute_received {:sidebar_action, _source, _action}
      refute picker_open?(ctx)
    end
  end

  defp in_context(ctx, fun) do
    origin = ctx.publication_origin
    InvocationContext.with_publication(origin.source, origin, fun)
  end

  defp offered_outline(ctx, source) do
    offer = modal_picker!(ctx).picker_ui.activation_offer

    {activation_id, _index, item} =
      offer
      |> ActivationOffer.offered_items()
      |> Enum.find(fn {_activation_id, _index, item} -> item.id == {source, @id} end)

    {offer.generation, activation_id, item}
  end

  @doc false
  @spec sidebar_action(MingaEditor.State.t(), String.t(), map(), Sidebar.table(), pid()) ::
          MingaEditor.State.t()
  def sidebar_action(state, action, %{sidebar_id: @id, kind: "generic"}, _registry, test_pid)
      when action in ["activate", "toggle"] do
    {:ok, source} = InvocationContext.current_source()
    :ok = Sidebar.set_visible(source, @id, action == "activate")
    :ok = Sidebar.set_focused(source, @id, action == "activate")
    send(test_pid, {:sidebar_action, source, action})
    state
  end

  def sidebar_action(state, "key", %{codepoint: codepoint}, _registry, test_pid) do
    send(test_pid, {:sidebar_key, codepoint})
    state
  end
end
