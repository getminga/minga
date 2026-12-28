defmodule MingaEditor.Renderer.SurfaceCache do
  @moduledoc """
  Shared built-model memoization cache owned by `MingaEditor.Renderer.Server` (ADR-0013 Decision 4).

  Maps each Category 2 surface key to `{dep_key, built_model}`. Because built semantic models are pure projections shared across keyframes and sibling frontends, this cache is not stored in per-frontend `Adapter.GUI.Caches` and is not wiped on keyframes or reconnects. Hidden surfaces are evicted so closed drawers do not retain memory.
  """

  @type surface_key :: atom() | {atom(), term()}
  @type dep_key :: term()
  @type entry :: {dep_key(), term()}

  @type t :: %__MODULE__{
          entries: %{optional(surface_key()) => entry()}
        }

  defstruct entries: %{}

  @doc "Returns an empty shared built-model cache."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Fetches the cached model when `dep_key` matches exactly, or `:miss`."
  @spec fetch(t(), surface_key(), dep_key()) :: {:ok, term()} | :miss
  def fetch(%__MODULE__{entries: entries}, key, dep_key) do
    case Map.get(entries, key) do
      {^dep_key, model} -> {:ok, model}
      _other -> :miss
    end
  end

  @doc "Stores a built model under `{key, dep_key}`."
  @spec put(t(), surface_key(), dep_key(), term()) :: t()
  def put(%__MODULE__{entries: entries} = cache, key, dep_key, model) do
    %{cache | entries: Map.put(entries, key, {dep_key, model})}
  end

  @doc "Evicts a surface entry when the surface closes or hides."
  @spec evict(t(), surface_key()) :: t()
  def evict(%__MODULE__{entries: entries} = cache, key) do
    if Map.has_key?(entries, key) do
      %{cache | entries: Map.delete(entries, key)}
    else
      cache
    end
  end

  @doc "Evicts any `{tag, id}` entries whose `id` is not in `active_ids`."
  @spec evict_absent_tagged(t(), atom(), MapSet.t(term())) :: t()
  def evict_absent_tagged(%__MODULE__{entries: entries} = cache, tag, active_ids) do
    next =
      Map.reject(entries, fn
        {{^tag, id}, _entry} -> not MapSet.member?(active_ids, id)
        _other -> false
      end)

    if map_size(next) == map_size(entries), do: cache, else: %{cache | entries: next}
  end
end
