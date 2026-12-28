defmodule MingaEditor.Renderer.StaleIntentError do
  @moduledoc """
  Raised when a Category 2 surface cache miss observes a newer ETS store version than the submitted `FrameIntent` version.

  The Renderer drops the frame without caching or emitting the newer snapshot under an older intent version or offer, and requests a fresh `FrameIntent` from the Editor.
  """

  defexception [:surface, :intent_version, :ets_version]

  @type t :: %__MODULE__{
          surface: atom(),
          intent_version: term(),
          ets_version: term()
        }

  @impl true
  @spec message(t()) :: String.t()
  def message(%__MODULE__{surface: surface, intent_version: intent_ver, ets_version: ets_ver}) do
    "Stale intent for #{inspect(surface)}: intent version #{inspect(intent_ver)} != ETS version #{inspect(ets_ver)}"
  end
end
