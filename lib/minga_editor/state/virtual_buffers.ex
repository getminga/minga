defmodule MingaEditor.State.VirtualBuffers do
  @moduledoc """
  Pure ownership index for extension-owned virtual buffers.

  Tracks `{source, key, title, meta}` per live buffer pid and optionally indexes non-nil keys per owning source so extensions can reuse, update, query, and clean up their generated buffers without cross-source leakage.
  """

  alias Minga.Extension.ContributionCleanup

  @type source :: ContributionCleanup.contribution_source()
  @type entry :: %{
          source: source(),
          key: term(),
          title: String.t(),
          meta: term()
        }
  @type attrs :: %{required(:title) => String.t(), optional(:meta) => term()}

  @type t :: %__MODULE__{
          by_pid: %{optional(pid()) => entry()},
          by_key: %{optional({source(), term()}) => pid()}
        }

  defstruct by_pid: %{}, by_key: %{}

  @doc "Creates an empty virtual buffer registry."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Records a virtual buffer entry for `pid`, maintaining the per-source key index."
  @spec put(t(), pid(), source(), term(), attrs()) :: t()
  def put(%__MODULE__{} = registry, pid, source, key, %{title: title} = attrs)
      when is_pid(pid) and is_binary(title) do
    entry = %{
      source: source,
      key: key,
      title: title,
      meta: Map.get(attrs, :meta)
    }

    registry
    |> delete_pid(pid)
    |> evict_existing_key(source, key)
    |> insert_entry(pid, entry)
  end

  @doc "Updates stored metadata or title for an existing virtual buffer pid."
  @spec update_entry(t(), pid(), map() | keyword()) :: t()
  def update_entry(%__MODULE__{} = registry, pid, updates) when is_pid(pid) do
    case Map.get(registry.by_pid, pid) do
      nil ->
        registry

      entry ->
        updates_map = if is_list(updates), do: Map.new(updates), else: updates
        next_key = Map.get(updates_map, :key, entry.key)

        updated = %{
          entry
          | key: next_key,
            title: Map.get(updates_map, :title, entry.title),
            meta: Map.get(updates_map, :meta, entry.meta)
        }

        by_key =
          registry.by_key
          |> drop_key_if_owner(entry.source, entry.key, pid)
          |> put_key(updated.source, updated.key, pid)

        %{registry | by_pid: Map.put(registry.by_pid, pid, updated), by_key: by_key}
    end
  end

  @doc "Removes a virtual buffer pid and any key pointing at it."
  @spec delete_pid(t(), pid()) :: t()
  def delete_pid(%__MODULE__{} = registry, pid) when is_pid(pid) do
    case Map.pop(registry.by_pid, pid) do
      {nil, _by_pid} ->
        registry

      {entry, by_pid} ->
        by_key = drop_key_if_owner(registry.by_key, entry.source, entry.key, pid)
        %{registry | by_pid: by_pid, by_key: by_key}
    end
  end

  @doc "Looks up the buffer pid registered under `{source, key}`, or `nil`."
  @spec find_by_key(t(), source(), term()) :: pid() | nil
  def find_by_key(%__MODULE__{}, _source, nil), do: nil

  def find_by_key(%__MODULE__{by_key: by_key}, source, key) do
    Map.get(by_key, {source, key})
  end

  @doc "Returns the entry for `pid` only when owned by `source`."
  @spec get_owned(t(), source(), pid()) :: {:ok, entry()} | :error
  def get_owned(%__MODULE__{by_pid: by_pid}, source, pid) when is_pid(pid) do
    case Map.get(by_pid, pid) do
      %{source: ^source} = entry -> {:ok, entry}
      _other -> :error
    end
  end

  @doc "Lists all `{pid, entry}` pairs owned by `source`."
  @spec list_for_source(t(), source()) :: [{pid(), entry()}]
  def list_for_source(%__MODULE__{by_pid: by_pid}, source) do
    for {pid, %{source: ^source} = entry} <- by_pid, do: {pid, entry}
  end

  @spec evict_existing_key(t(), source(), term()) :: t()
  defp evict_existing_key(registry, _source, nil), do: registry

  defp evict_existing_key(registry, source, key) do
    case Map.get(registry.by_key, {source, key}) do
      nil -> registry
      existing_pid -> delete_pid(registry, existing_pid)
    end
  end

  @spec insert_entry(t(), pid(), entry()) :: t()
  defp insert_entry(registry, pid, entry) do
    %{
      registry
      | by_pid: Map.put(registry.by_pid, pid, entry),
        by_key: put_key(registry.by_key, entry.source, entry.key, pid)
    }
  end

  @spec put_key(%{optional({source(), term()}) => pid()}, source(), term(), pid()) ::
          %{optional({source(), term()}) => pid()}
  defp put_key(by_key, _source, nil, _pid), do: by_key
  defp put_key(by_key, source, key, pid), do: Map.put(by_key, {source, key}, pid)

  @spec drop_key_if_owner(%{optional({source(), term()}) => pid()}, source(), term(), pid()) ::
          %{optional({source(), term()}) => pid()}
  defp drop_key_if_owner(by_key, _source, nil, _pid), do: by_key

  defp drop_key_if_owner(by_key, source, key, pid) do
    case Map.get(by_key, {source, key}) do
      ^pid -> Map.delete(by_key, {source, key})
      _other -> by_key
    end
  end
end
