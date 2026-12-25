defmodule MingaEditor.Input.NewProjectModal do
  @moduledoc """
  Overlay input handler for the window-level New project modal (`ModalOverlay` `:new_project`, #6093).

  While open over `*home*` or any buffer, `Esc` and `Ctrl-G` dismiss the modal, `↩` submits via `ProjectMove.start_create_project/2` when valid, `Backspace` deletes the last grapheme, and printable keys or paste edit `path_text`. All other keys are swallowed so nothing leaks to hidden surfaces.
  """

  @behaviour MingaEditor.Input.Handler

  import Bitwise

  alias MingaEditor.Commands.Launchpad, as: LaunchpadCommands
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Input.NamedKey
  alias MingaEditor.State.ModalOverlay.NewProject, as: NewProjectPayload

  @type state :: MingaEditor.Input.Handler.handler_state()

  @ctrl Protocol.mod_ctrl()
  @alt Protocol.mod_alt()
  @super Protocol.mod_super()
  @shortcut_mods @ctrl ||| @alt ||| @super

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:new_project, %NewProjectPayload{} = payload}}}} =
          state,
        cp,
        mods
      ) do
    {:handled, route_key(state, payload, cp, mods)}
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(
        %{
          shell_runtime: %{
            state: %{modal: {:new_project, %NewProjectPayload{submitting?: false} = payload}}
          }
        } =
          state,
        text
      )
      when is_binary(text) do
    clean = String.replace(text, ~r/[\r\n]+/, "")
    {:handled, LaunchpadCommands.new_project_modal_change(state, payload.path_text <> clean)}
  end

  def handle_paste(
        %{shell_runtime: %{state: %{modal: {:new_project, %NewProjectPayload{}}}}} = state,
        _text
      ),
      do: {:handled, state}

  def handle_paste(state, _text), do: {:passthrough, state}

  @spec route_key(state(), NewProjectPayload.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp route_key(state, payload, cp, mods),
    do: do_route_key(state, payload, NamedKey.classify(cp), mods)

  @spec do_route_key(
          state(),
          NewProjectPayload.t(),
          NamedKey.classification(),
          non_neg_integer()
        ) :: state()
  defp do_route_key(state, _payload, {:named, :escape}, _mods),
    do: LaunchpadCommands.new_project_modal_cancel(state)

  defp do_route_key(state, _payload, {:printable, ?g}, mods) when band(mods, @ctrl) != 0,
    do: LaunchpadCommands.new_project_modal_cancel(state)

  defp do_route_key(state, %NewProjectPayload{submitting?: true}, _key, _mods), do: state

  defp do_route_key(state, _payload, {:named, :enter}, 0),
    do: LaunchpadCommands.new_project_modal_submit(state)

  defp do_route_key(state, %NewProjectPayload{path_text: text}, {:named, :backspace}, 0) do
    next =
      case String.graphemes(text) do
        [] -> ""
        graphemes -> graphemes |> Enum.drop(-1) |> Enum.join()
      end

    LaunchpadCommands.new_project_modal_change(state, next)
  end

  defp do_route_key(state, %NewProjectPayload{path_text: text}, {:printable, cp}, mods)
       when band(mods, @shortcut_mods) == 0 do
    LaunchpadCommands.new_project_modal_change(state, text <> <<cp::utf8>>)
  end

  defp do_route_key(state, _payload, _key, _mods), do: state
end
