defmodule MingaEditor.Input.Onboarding do
  @moduledoc """
  Overlay input handler for the `Servus.` onboarding wizard (`ModalOverlay` `:onboarding`, #6085).

  Enforces strict text-input focus isolation:
  - While any text input (custom font) holds focus, printable keys and `Backspace` edit only that field, `Esc` blurs without closing the wizard, and `↩` commits/blurs without advancing.
  - When no text input holds focus, `Esc`/`Ctrl-G` cancels (`:setup`) or skips with defaults (`:first_run`), `↩` advances or finishes, `Backspace` moves back, and `j`/`k`/`↑`/`↓` cycle options on Step 1.
  """

  @behaviour MingaEditor.Input.Handler

  import Bitwise

  alias MingaEditor.Commands.Onboarding, as: OnboardingCommands
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.State.Onboarding

  @type state :: MingaEditor.Input.Handler.handler_state()

  @ctrl Protocol.mod_ctrl()
  @alt Protocol.mod_alt()
  @super Protocol.mod_super()
  @shortcut_mods @ctrl ||| @alt ||| @super

  @escape 27
  @enter 13
  @backspace 127
  @bs 8
  @arrow_up [57_352, 0xF700]
  @arrow_down [57_353, 0xF701]

  defguardp printable_scalar?(cp)
            when (cp in 32..0xD7FF or cp in 0xE000..0x10FFFF) and cp not in 0xF700..0xF8FF and
                   cp not in 57_344..63_743

  @impl true
  @spec handle_key(state(), non_neg_integer(), non_neg_integer()) ::
          MingaEditor.Input.Handler.result()
  def handle_key(
        %{shell_runtime: %{state: %{modal: {:onboarding, %Onboarding{} = onboarding}}}} = state,
        cp,
        mods
      ) do
    cond do
      Onboarding.finish_running?(onboarding) ->
        {:handled, state}

      onboarding.ai_input_focused? ->
        {:handled, route_ai_input_key(state, cp)}

      onboarding.integrations.remote_focused? ->
        {:handled, route_remote_input_key(state, cp)}

      onboarding.custom_font_focused? ->
        {:handled, route_text_input_key(state, onboarding, cp, mods)}

      true ->
        {:handled, route_wizard_key(state, onboarding, cp, mods)}
    end
  end

  def handle_key(state, _cp, _mods), do: {:passthrough, state}

  @impl true
  @spec handle_paste(state(), String.t()) :: MingaEditor.Input.Handler.result()
  def handle_paste(
        %{
          shell_runtime: %{
            state: %{modal: {:onboarding, %Onboarding{custom_font_focused?: true} = onboarding}}
          }
        } = state,
        text
      )
      when is_binary(text) do
    clean = String.replace(text, ~r/[\r\n]+/, "")

    {:handled,
     OnboardingCommands.set_custom_font_change(state, onboarding.custom_font_text <> clean)}
  end

  def handle_paste(
        %{shell_runtime: %{state: %{modal: {:onboarding, %Onboarding{}}}}} = state,
        _text
      ),
      do: {:handled, state}

  def handle_paste(state, _text), do: {:passthrough, state}

  @spec route_ai_input_key(state(), non_neg_integer()) :: state()
  defp route_ai_input_key(state, @escape), do: OnboardingCommands.set_ai_input_focus(state, false)
  defp route_ai_input_key(state, @enter), do: OnboardingCommands.set_ai_input_focus(state, false)
  defp route_ai_input_key(state, _cp), do: state

  @spec route_remote_input_key(state(), non_neg_integer()) :: state()
  defp route_remote_input_key(state, @escape),
    do: OnboardingCommands.remote_host_focus(state, false)

  defp route_remote_input_key(state, @enter),
    do: OnboardingCommands.remote_host_focus(state, false)

  defp route_remote_input_key(state, _cp), do: state

  @spec route_text_input_key(state(), Onboarding.t(), non_neg_integer(), non_neg_integer()) ::
          state()
  defp route_text_input_key(state, _onboarding, @escape, _mods) do
    OnboardingCommands.set_custom_font_focus(state, false)
  end

  defp route_text_input_key(state, _onboarding, @enter, 0) do
    OnboardingCommands.set_custom_font_focus(state, false)
  end

  defp route_text_input_key(state, %Onboarding{custom_font_text: text}, cp, 0)
       when cp in [@backspace, @bs] do
    next =
      case String.graphemes(text) do
        [] -> ""
        graphemes -> graphemes |> Enum.drop(-1) |> Enum.join()
      end

    OnboardingCommands.set_custom_font_change(state, next)
  end

  defp route_text_input_key(state, %Onboarding{custom_font_text: text}, cp, mods)
       when printable_scalar?(cp) and band(mods, @shortcut_mods) == 0 do
    OnboardingCommands.set_custom_font_change(state, text <> <<cp::utf8>>)
  end

  defp route_text_input_key(state, _onboarding, _cp, _mods), do: state

  @spec route_wizard_key(state(), Onboarding.t(), non_neg_integer(), non_neg_integer()) :: state()
  defp route_wizard_key(state, _onboarding, @escape, _mods),
    do: OnboardingCommands.cancel(state)

  defp route_wizard_key(state, _onboarding, ?g, mods) when band(mods, @ctrl) != 0,
    do: OnboardingCommands.cancel(state)

  defp route_wizard_key(state, onboarding, @enter, 0) do
    finish = onboarding.finish

    cond do
      finish.phase == :running ->
        state

      finish.phase == :failed and finish.can_retry? ->
        OnboardingCommands.retry_failed(state, async?: true)

      finish.phase in [:completed, :failed] and
          (finish.can_open_home? or finish.can_continue_to_home?) ->
        OnboardingCommands.open_home(state)

      finish.phase == :failed and not finish.can_retry? ->
        state

      Onboarding.final_step?(onboarding) ->
        OnboardingCommands.finish(state, async?: true)

      true ->
        OnboardingCommands.next(state)
    end
  end

  defp route_wizard_key(state, onboarding, cp, 0) when cp in [@backspace, @bs] do
    if Onboarding.active_step_index(onboarding) > 0 do
      OnboardingCommands.back(state)
    else
      state
    end
  end

  defp route_wizard_key(state, %Onboarding{active_step: :keys} = onboarding, cp, 0)
       when cp == ?j or cp in @arrow_down do
    next_model = if onboarding.editing_model == :vim, do: :cua, else: :vim
    OnboardingCommands.set_editing_model(state, next_model)
  end

  defp route_wizard_key(state, %Onboarding{active_step: :keys} = onboarding, cp, 0)
       when cp == ?k or cp in @arrow_up do
    prev_model = if onboarding.editing_model == :cua, do: :vim, else: :cua
    OnboardingCommands.set_editing_model(state, prev_model)
  end

  defp route_wizard_key(state, %Onboarding{active_step: :appearance} = onboarding, cp, 0)
       when cp == ?j or cp in @arrow_down do
    OnboardingCommands.set_theme(state, cycle_theme(onboarding.theme, 1))
  end

  defp route_wizard_key(state, %Onboarding{active_step: :appearance} = onboarding, cp, 0)
       when cp == ?k or cp in @arrow_up do
    OnboardingCommands.set_theme(state, cycle_theme(onboarding.theme, -1))
  end

  defp route_wizard_key(state, _onboarding, _cp, _mods), do: state

  @spec cycle_theme(atom(), integer()) :: atom()
  defp cycle_theme(current, delta) do
    themes = Onboarding.bundled_themes()
    count = length(themes)
    idx = Enum.find_index(themes, &(&1 == current)) || 0
    Enum.at(themes, Integer.mod(idx + delta, count))
  end
end
