defmodule MingaEditor.Input.GlobalBindings do
  @moduledoc """
  Input handler for global key bindings that work in any mode.

  Currently handles Ctrl+S and Cmd+S (save) and Ctrl+Q (quit). These bindings
  take priority over the mode FSM but yield to modal overlays (conflict
  prompt, picker, completion).

  Cmd+S is the macOS platform key for save. It sits here beside Ctrl+S, and not in a scope as an alias under rule 5 of `docs/design/keys.md`, so that it saves in every mode as the macOS menu item does; this handler is outside the key grammar's inventory, as Ctrl+S is. The macOS app runs Save from its menu and never sends the key, so it arrives here only from a terminal that reports Cmd (the Kitty keyboard protocol). In the CUA profile the Editor scope binds Cmd+S itself and runs first, so one press saves once.
  """

  @behaviour MingaEditor.Input.Handler

  @type state :: MingaEditor.Input.Handler.handler_state()

  import Bitwise

  @ctrl MingaEditor.Input.mod_ctrl()
  @cmd 0x08

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()

  def handle_key(state, cp, mods) when cp in [?s, ?q] do
    case command_for_chord(state, {cp, mods}) do
      nil -> {:passthrough, state}
      command -> {:handled, MingaEditor.dispatch_command(state, command)}
    end
  end

  @escape 27

  def handle_key(state, @escape, 0) do
    case MingaEditor.Commands.Formatting.cancel_pending_format(state) do
      {:confirmed_save_canceled, state} ->
        {:handled, MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Format canceled")}

      {:canceled, state} ->
        {:passthrough,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Format canceled")}

      :none ->
        {:passthrough, state}
    end
  end

  def handle_key(state, _cp, _mods) do
    {:passthrough, state}
  end

  @doc "Resolves the global save and quit chords without dispatching them."
  @spec command_for_chord(state(), Minga.Keymap.Bindings.key()) :: atom() | nil
  def command_for_chord(_state, {?s, mods}) when band(mods, @ctrl) != 0 or mods == @cmd, do: :save

  def command_for_chord(state, {?q, mods}) when band(mods, @ctrl) != 0 do
    if Minga.Editing.active_model(state) == Minga.Editing.Model.CUA, do: :quit_all, else: :quit
  end

  def command_for_chord(_state, _key), do: nil
end
