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
  alias MingaEditor.Input.NamedKey
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Launchpad

  @shift Protocol.mod_shift()
  @ctrl Protocol.mod_ctrl()
  @alt Protocol.mod_alt()
  @super Protocol.mod_super()
  @chord_mods @ctrl ||| @alt ||| @super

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
  defp route_composer_key(state, home, cp, mods),
    do: do_route_composer_key(state, home, NamedKey.classify(cp), mods)

  @spec do_route_composer_key(
          EditorState.t(),
          Launchpad.t(),
          NamedKey.classification(),
          non_neg_integer()
        ) :: MingaEditor.Input.Handler.result()
  defp do_route_composer_key(state, _home, {:named, :escape}, _mods),
    do: {:handled, LaunchpadCommands.blur_composer(state)}

  defp do_route_composer_key(state, _home, {:named, :tab}, 0),
    do: {:handled, LaunchpadCommands.toggle_composer_focus(state)}

  defp do_route_composer_key(state, _home, {:named, :enter}, 0),
    do: {:handled, LaunchpadCommands.submit_composer(state)}

  defp do_route_composer_key(state, _home, {:named, :enter}, mods)
       when band(mods, @alt ||| @shift) != 0 and band(mods, @ctrl ||| @super) == 0,
       do: {:handled, LaunchpadCommands.insert_composer_newline(state)}

  defp do_route_composer_key(state, home, {:named, :backspace}, 0),
    do: {:handled, put_home(state, Launchpad.delete_composer_grapheme(home))}

  defp do_route_composer_key(state, _home, {:named, _name}, mods)
       when band(mods, @chord_mods) == 0,
       do: {:handled, state}

  defp do_route_composer_key(state, home, {:printable, cp}, mods)
       when band(mods, @chord_mods) == 0 do
    {:handled, append_composer_text_or_notify(state, home, <<cp::utf8>>)}
  end

  defp do_route_composer_key(state, _home, :control, mods)
       when band(mods, @chord_mods) == 0,
       do: {:handled, state}

  defp do_route_composer_key(state, _home, _key, _mods), do: {:passthrough, state}

  @spec route_list_key(EditorState.t(), Launchpad.t(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  defp route_list_key(state, home, cp, mods),
    do: do_route_list_key(state, home, NamedKey.classify(cp), mods)

  @spec do_route_list_key(
          EditorState.t(),
          Launchpad.t(),
          NamedKey.classification(),
          non_neg_integer()
        ) :: MingaEditor.Input.Handler.result()
  defp do_route_list_key(state, home, {:named, :tab}, 0),
    do: {:handled, LaunchpadCommands.toggle_composer_focus(disarm(state, home))}

  defp do_route_list_key(state, home, {:named, :down}, 0),
    do: {:handled, move(state, home, :next)}

  defp do_route_list_key(state, home, {:printable, ?j}, 0),
    do: {:handled, move(state, home, :next)}

  defp do_route_list_key(state, home, {:named, :up}, 0),
    do: {:handled, move(state, home, :prev)}

  defp do_route_list_key(state, home, {:printable, ?k}, 0),
    do: {:handled, move(state, home, :prev)}

  defp do_route_list_key(state, home, {:printable, ?G}, 0),
    do: {:handled, move(state, home, :last)}

  defp do_route_list_key(state, home, {:printable, ?g}, 0) do
    home = Launchpad.put_git_status_available(home, Launchpad.git_status_available?(state))
    {:handled, put_home(state, Launchpad.press_g(home, retained_chat_ids(state)))}
  end

  defp do_route_list_key(
         state,
         %Launchpad{pending_g?: true, focused_id: focused} = home,
         {:printable, ?.},
         0
       ) do
    state = disarm(state, home)
    {:handled, open_home_act_menu(state, focused)}
  end

  defp do_route_list_key(
         state,
         %Launchpad{focused_id: focused} = home,
         {:printable, ?.},
         @ctrl
       ) do
    state = disarm(state, home)
    {:handled, open_home_act_menu(state, focused)}
  end

  defp do_route_list_key(state, %Launchpad{focused_id: focused} = home, {:named, :enter}, 0)
       when is_binary(focused) do
    state = disarm(state, home)
    home = Launchpad.put_git_status_available(home, Launchpad.git_status_available?(state))
    visible_ids = Launchpad.item_ids(home, retained_chat_ids(state))

    if focused in visible_ids do
      {:handled, LaunchpadCommands.activate(state, focused)}
    else
      {:handled, state}
    end
  end

  # `1` to `9` open the numbered row, when there is one.
  defp do_route_list_key(state, home, {:printable, cp}, 0) when cp in ?1..?9,
    do: {:handled, LaunchpadCommands.activate_number(disarm(state, home), cp - ?0)}

  # In Vim mode `i` focuses the Home prompt composer instead of creating an Untitled buffer.
  defp do_route_list_key(state, home, {:printable, ?i}, 0),
    do: {:handled, LaunchpadCommands.focus_composer(disarm(state, home))}

  defp do_route_list_key(state, home, {:printable, cp}, 0) when cp in @passthrough_keys,
    do: {:passthrough, disarm(state, home)}

  # Any other printable key (`q`, `a`, `o`, `O`, ...) does nothing on a resting view.
  defp do_route_list_key(state, home, {:printable, cp}, 0) when cp in 33..126,
    do: {:handled, disarm(state, home)}

  # Unmodified navigation and function keys (other than Escape) stay claimed on Home.
  defp do_route_list_key(state, home, {:named, name}, mods)
       when name != :escape and band(mods, @chord_mods) == 0,
       do: {:handled, disarm(state, home)}

  defp do_route_list_key(state, home, _key, _mods), do: {:passthrough, disarm(state, home)}

  @spec move(EditorState.t(), Launchpad.t(), :next | :prev | :first | :last) :: EditorState.t()
  defp move(state, home, direction) do
    home =
      home
      |> Launchpad.put_git_status_available(Launchpad.git_status_available?(state))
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

  @spec open_home_act_menu(EditorState.t(), String.t() | nil) :: EditorState.t()
  defp open_home_act_menu(state, item_id) when is_binary(item_id),
    do: ActMenuWorkflow.open_target(state, {:home, item_id})

  defp open_home_act_menu(state, _focused), do: state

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
