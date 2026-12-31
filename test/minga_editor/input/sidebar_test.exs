defmodule MingaEditor.Input.SidebarTest do
  @moduledoc "The generic sidebar handler claims keys only for a left sidebar that is on screen and focused."

  use ExUnit.Case, async: true

  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Input.Sidebar, as: SidebarInput
  alias MingaEditor.RenderPipeline.TestHelpers

  @enter 13

  setup do
    table = Module.concat(__MODULE__, "Sidebar#{System.unique_integer([:positive])}")
    start_supervised!({Sidebar, name: table, notify: false})
    {:ok, table: table, state: TestHelpers.base_state(sidebar_registry: table)}
  end

  defp register(%{table: table, state: state}, attrs) do
    base = %{id: "outline", display_name: "Outline", placement: :left}
    assert :ok = Sidebar.register(table, :config, Map.merge(base, attrs))
    Sidebar.View.capture(state)
  end

  test "a visible, focused left sidebar without a binding leaves the key unclaimed", context do
    state = register(context, %{visible?: true, focused?: true})

    assert {:passthrough, ^state} = SidebarInput.handle_key(state, @enter, 0)
    assert {:handled, _state} = SidebarInput.handle_paste(state, "text")
  end

  test "hiding a sidebar clears keyboard focus",
       context do
    state = register(context, %{visible?: true, focused?: true})
    assert :ok = Sidebar.set_visible(context.table, :config, "outline", false)
    state = Sidebar.View.capture(state)
    assert %{visible?: false, focused?: false} = Sidebar.get(context.table, "outline")

    assert {:passthrough, ^state} = SidebarInput.handle_key(state, @enter, 0)
    assert {:passthrough, _state} = SidebarInput.handle_paste(state, "text")
  end

  test "a visible sidebar without focus takes no key", context do
    state = register(context, %{visible?: true, focused?: false})

    assert {:passthrough, _state} = SidebarInput.handle_key(state, @enter, 0)
  end

  test "a focused sidebar with its own input handler is left to that handler", context do
    state = register(context, %{visible?: true, focused?: true, input_handler: __MODULE__})

    assert {:passthrough, _state} = SidebarInput.handle_key(state, @enter, 0)
  end

  test "no sidebar at all takes no key", context do
    assert {:passthrough, _state} = SidebarInput.handle_key(context.state, @enter, 0)
  end
end
