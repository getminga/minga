defmodule MingaAgent.Session.ModelSwitch do
  @moduledoc """
  The rules a model switch follows, as pi's `AgentSession.setModel` applies them.

  `transition/2` says whether the new selection keeps the route or hands the conversation to another model, and `thinking_level/4` picks the thinking level the new model starts with. Session owns the switch itself (`MingaAgent.Session.set_model/3` and `cycle_model/1` share one path); history is converted for the new model per request by `MingaAgent.Session.PortableHistory.for_model/2`, and a window too small for the history is handled by the compaction check before the next request.

  This module is Layer 0: values in, values out.
  """

  alias MingaAgent.ModelSelection

  @typedoc "`:exact` keeps the route and account; `:handoff` moves the conversation to another model or account."
  @type transition :: :exact | :handoff

  # pi's extended thinking levels, lowest first; "none" is the OpenAI spelling of "off".
  @levels ~w(off none minimal low medium high xhigh max)

  @doc "The thinking level vocabulary, lowest first."
  @spec levels() :: [String.t(), ...]
  def levels, do: @levels

  @doc "Whether `selection` keeps the route and account of `previous` or hands the conversation over."
  @spec transition(ModelSelection.t() | nil, ModelSelection.t()) :: transition()
  def transition(
        %ModelSelection{route: route, credential: credential},
        %ModelSelection{route: route, credential: credential}
      ),
      do: :exact

  def transition(_previous, %ModelSelection{}), do: :handoff

  @doc """
  The thinking level a model starts with after a switch, as pi's `_getThinkingLevelForModelSwitch` and `clampThinkingLevel` choose it.

  The model's own setting comes first, then the default, then the level in use. The choice is limited to the levels the model supports: an unsupported level moves up to the nearest supported one, or down when none is higher.
  """
  @spec thinking_level([String.t()], String.t() | nil, String.t() | nil, String.t() | nil) ::
          String.t() | nil
  def thinking_level([], _model_level, _default, _current), do: nil

  def thinking_level([_ | _] = supported, model_level, default, current) do
    requested = model_level || default || current
    if requested in supported, do: requested, else: clamp(supported, requested)
  end

  @spec clamp([String.t(), ...], String.t() | nil) :: String.t()
  defp clamp(supported, requested) do
    case Enum.find_index(@levels, &(&1 == requested)) do
      nil ->
        hd(supported)

      index ->
        {lower, higher} = Enum.split(@levels, index)

        Enum.find(higher, &(&1 in supported)) ||
          Enum.find(Enum.reverse(lower), &(&1 in supported)) || hd(supported)
    end
  end
end
