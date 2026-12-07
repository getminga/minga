defmodule MingaAgent.Compaction.Settings do
  @moduledoc """
  The compaction settings in effect for one model.

  They map pi's `compaction.enabled`, `reserveTokens`, `keepRecentTokens` and `modelOverrides` onto Minga options: `agent_compaction`, `agent_compaction_reserve_tokens`, `agent_compaction_keep_recent_tokens` and `agent_compaction_model_overrides`. An override is keyed by `"provider/model"` and can set `reserve_tokens` and `keep_recent_tokens`; each falls back on its own to the ordinary option, and a value that is not a non-negative integer is ignored. `enabled` is global and turns off only automatic compaction: `/compact` always runs.
  """

  alias Minga.Config.Options

  @default_reserve_tokens 16_384
  @default_keep_recent_tokens 20_000

  @enforce_keys [:enabled, :reserve_tokens, :keep_recent_tokens]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          enabled: boolean(),
          reserve_tokens: non_neg_integer(),
          keep_recent_tokens: non_neg_integer()
        }

  @doc "The built-in settings: enabled, a 16,384-token reserve, and 20,000 recent tokens kept."
  @spec default() :: t()
  def default,
    do: %__MODULE__{
      enabled: true,
      reserve_tokens: @default_reserve_tokens,
      keep_recent_tokens: @default_keep_recent_tokens
    }

  @doc "Resolves the settings for `model_key` (`\"provider/model\"`, or `nil`) from an options server."
  @spec resolve(Options.server(), String.t() | nil) :: t()
  def resolve(options, model_key) do
    override = model_override(option(options, :agent_compaction_model_overrides, nil), model_key)

    %__MODULE__{
      enabled: option(options, :agent_compaction, true) != false,
      reserve_tokens:
        tokens(override, "reserve_tokens") ||
          tokens(option(options, :agent_compaction_reserve_tokens, nil)) ||
          @default_reserve_tokens,
      keep_recent_tokens:
        tokens(override, "keep_recent_tokens") ||
          tokens(option(options, :agent_compaction_keep_recent_tokens, nil)) ||
          @default_keep_recent_tokens
    }
  end

  @spec model_override(term(), String.t() | nil) :: map()
  defp model_override(overrides, model_key) when is_map(overrides) and is_binary(model_key) do
    case Map.get(overrides, model_key) do
      %{} = override -> Map.new(override, fn {key, value} -> {to_string(key), value} end)
      _missing -> %{}
    end
  end

  defp model_override(_overrides, _model_key), do: %{}

  @spec tokens(map(), String.t()) :: non_neg_integer() | nil
  defp tokens(override, key), do: tokens(Map.get(override, key))

  @spec tokens(term()) :: non_neg_integer() | nil
  defp tokens(value) when is_integer(value) and value >= 0, do: value
  defp tokens(_value), do: nil

  @spec option(Options.server(), atom(), term()) :: term()
  defp option(options, name, default) do
    Options.get(options, name)
  rescue
    ArgumentError -> default
  catch
    :exit, _reason -> default
  end
end
