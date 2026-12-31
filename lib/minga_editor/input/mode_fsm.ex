defmodule MingaEditor.Input.ModeFSM do
  @moduledoc """
  Input handler for the vim mode finite state machine.

  This is the fallback keyboard handler at the bottom of the surface handler
  list. It processes keys through the mode system (normal, insert, visual,
  operator-pending, command, search, etc.) and dispatches resulting commands.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  alias Minga.Mode.DescribeKey
  alias MingaEditor.Editing
  alias MingaEditor.FocusTree.Node, as: FocusNode
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.Input.Paste
  alias MingaEditor.Mouse

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{
          workspace: %{
            editing: %{mode_state: %{describe_key: %DescribeKey{scoped_context: captured}}}
          }
        } =
          state,
        codepoint,
        modifiers
      )
      when captured != nil do
    if ExtensionShortcuts.current?(state, captured) do
      {:handled, MingaEditor.do_handle_key(state, codepoint, modifiers)}
    else
      {:handled, Editing.update_mode_state(state, &%{&1 | describe_key: nil, count: nil})}
    end
  end

  def handle_key(state, codepoint, modifiers),
    do: {:handled, MingaEditor.do_handle_key(state, codepoint, modifiers)}

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(state, text), do: {:handled, Paste.handle(state, text)}

  @impl true
  @spec handle_mouse_at_node(
          state(),
          FocusNode.t(),
          integer(),
          integer(),
          atom(),
          non_neg_integer(),
          atom(),
          pos_integer()
        ) :: MingaEditor.Input.Handler.result()
  def handle_mouse_at_node(state, node, row, col, button, mods, event_type, click_count) do
    new_state = Mouse.handle_at_node(state, node, row, col, button, mods, event_type, click_count)
    {:handled, new_state}
  end
end
