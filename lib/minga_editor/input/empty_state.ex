defmodule MingaEditor.Input.EmptyState do
  @moduledoc """
  Input handler for the project home, `*home*` (#4056, #6093).

  In Vim mode, `*home*` launches in list navigation: `j`/`k`/arrows/`gg`/`G` move focus, `↩` activates the focused row, `1`..`9` jump to numbered rows, and `i` focuses the prompt composer. `SPC` and `:` pass through so leader sequences (`SPC b N`, `SPC p n`, `SPC p h`, ...) and Ex commands keep working. `a`, `o`, `O`, `q`, and other unmodified printable keys are claimed and ignored.

  In CUA mode, `*home*` launches with the prompt composer focused. `Tab` toggles focus between composer and list, `Esc` blurs the composer to list focus. While the composer is focused, all printable keys (including `1`..`9`, `j`, `k`, `i`, `q`, `SPC`, `:`) edit `composer_text`, `⌥↩` and `⇧↩` insert `\\n`, `Backspace` deletes the last grapheme, and `↩` submits. Modified chords (`⌘N`, `⌃N`, `⌘P`, `⌃P`, `⇧⌘N`, `⌃⇧N`, etc.) pass through so desktop bindings keep working.

  Activation and submission semantics live in `MingaEditor.Commands.Launchpad` so keyboard and GUI paths behave identically.
  """

  @behaviour MingaEditor.Input.Handler

  import Bitwise

  alias MingaEditor.Commands.Launchpad, as: LaunchpadCommands
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Launchpad

  @shift Protocol.mod_shift()
  @ctrl Protocol.mod_ctrl()
  @alt Protocol.mod_alt()
  @super Protocol.mod_super()
  @chord_mods @ctrl ||| @alt ||| @super

  @arrow_up 0xF700
  @arrow_down 0xF701
  @enter 13
  @escape 27
  @tab 9
  @backspace 127
  @bs 8

  # Keys that keep their meaning on the home in list mode: the leader and the command line.
  @passthrough_keys [?\s, ?:]

  @impl true
  @spec handle_key(EditorState.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  # Home stays visible behind the tree; its keys belong to the focused tree, not Home.
  def handle_key(%{workspace: %{keymap_scope: :file_tree}} = state, _cp, _mods),
    do: {:passthrough, state}

  def handle_key(%{workspace: %{launchpad: %Launchpad{} = home}} = state, cp, mods) do
    if showing_home?(state) and Minga.Editing.mode(state) == :normal and
         not Minga.Editing.in_leader?(state) do
      if home.composer_focused? do
        route_composer_key(state, home, cp, mods)
      else
        route_list_key(state, home, cp, mods)
      end
    else
      {:passthrough, state}
    end
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @impl true
  @spec handle_paste(EditorState.t(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(
        %{workspace: %{launchpad: %Launchpad{composer_focused?: true} = home}} = state,
        text
      )
      when is_binary(text) do
    if showing_home?(state) do
      {:handled, append_composer_text_or_notify(state, home, text)}
    else
      {:passthrough, state}
    end
  end

  def handle_paste(state, _text), do: {:passthrough, state}

  @doc "True when the active window shows the home."
  @spec showing_home?(EditorState.t()) :: boolean()
  def showing_home?(%{workspace: workspace}) do
    match?(
      %{content: {:empty, :semantic}},
      MingaEditor.Session.State.active_window_struct(workspace)
    )
  end

  @spec route_composer_key(EditorState.t(), Launchpad.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp route_composer_key(state, _home, @escape, _mods),
    do: {:handled, LaunchpadCommands.blur_composer(state)}

  defp route_composer_key(state, _home, @tab, 0),
    do: {:handled, LaunchpadCommands.toggle_composer_focus(state)}

  defp route_composer_key(state, _home, @enter, 0),
    do: {:handled, LaunchpadCommands.submit_composer(state)}

  defp route_composer_key(state, _home, @enter, mods)
       when band(mods, @alt ||| @shift) != 0 and band(mods, @ctrl ||| @super) == 0,
       do: {:handled, LaunchpadCommands.insert_composer_newline(state)}

  defp route_composer_key(state, home, cp, 0) when cp in [@backspace, @bs],
    do: {:handled, put_home(state, Launchpad.delete_composer_grapheme(home))}

  defp route_composer_key(state, home, cp, mods)
       when cp >= 32 and band(mods, @chord_mods) == 0 do
    {:handled, append_composer_text_or_notify(state, home, <<cp::utf8>>)}
  end

  defp route_composer_key(state, _home, _cp, _mods), do: {:passthrough, state}

  @spec route_list_key(EditorState.t(), Launchpad.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp route_list_key(state, home, @tab, 0),
    do: {:handled, LaunchpadCommands.toggle_composer_focus(disarm(state, home))}

  defp route_list_key(state, home, cp, 0) when cp in [?j, @arrow_down],
    do: {:handled, move(state, home, :next)}

  defp route_list_key(state, home, cp, 0) when cp in [?k, @arrow_up],
    do: {:handled, move(state, home, :prev)}

  defp route_list_key(state, home, ?G, 0), do: {:handled, move(state, home, :last)}

  defp route_list_key(state, home, ?g, 0) do
    {:handled, put_home(state, Launchpad.press_g(home, retained_chat_ids(state)))}
  end

  defp route_list_key(state, %Launchpad{focused_id: focused} = home, @enter, 0)
       when is_binary(focused) do
    state = disarm(state, home)
    visible_ids = Launchpad.item_ids(home, retained_chat_ids(state))

    if focused in visible_ids do
      {:handled, LaunchpadCommands.activate(state, focused)}
    else
      {:handled, state}
    end
  end

  # `1` to `9` open the numbered row, when there is one.
  defp route_list_key(state, home, cp, 0) when cp in ?1..?9,
    do: {:handled, LaunchpadCommands.activate_number(disarm(state, home), cp - ?0)}

  # In Vim mode `i` focuses the Home prompt composer instead of creating an Untitled buffer.
  defp route_list_key(state, home, ?i, 0),
    do: {:handled, LaunchpadCommands.focus_composer(disarm(state, home))}

  defp route_list_key(state, home, cp, 0) when cp in @passthrough_keys,
    do: {:passthrough, disarm(state, home)}

  # Any other printable key (`q`, `a`, `o`, `O`, ...) does nothing on a resting view.
  defp route_list_key(state, home, cp, 0) when cp in 33..126, do: {:handled, disarm(state, home)}

  defp route_list_key(state, home, _cp, _mods), do: {:passthrough, disarm(state, home)}

  @spec move(EditorState.t(), Launchpad.t(), :next | :prev | :first | :last) :: EditorState.t()
  defp move(state, home, direction) do
    home =
      home
      |> Launchpad.clear_pending_g()
      |> Launchpad.move_focus(direction, retained_chat_ids(state))

    put_home(state, home)
  end

  @spec retained_chat_ids(EditorState.t()) :: [String.t()]
  defp retained_chat_ids(state), do: EmptyStateBuilder.retained_chat_ids(state)

  @spec disarm(EditorState.t(), Launchpad.t()) :: EditorState.t()
  defp disarm(state, %Launchpad{pending_g?: true} = home),
    do: put_home(state, Launchpad.clear_pending_g(home))

  defp disarm(state, _home), do: state

  @spec append_composer_text_or_notify(EditorState.t(), Launchpad.t(), String.t()) ::
          EditorState.t()
  defp append_composer_text_or_notify(state, home, text) do
    case Launchpad.append_composer_text_checked(home, text) do
      {:ok, updated} ->
        put_home(state, updated)

      {:error, :composer_limit_exceeded} ->
        NoticeWorkflow.publish(state, Launchpad.composer_limit_notice())
    end
  end

  @spec put_home(EditorState.t(), Launchpad.t()) :: EditorState.t()
  defp put_home(state, home) do
    %{state | workspace: MingaEditor.Session.State.set_launchpad(state.workspace, home)}
  end
end
