defmodule Minga.LiveDefinition.SaveCoordinator do
  @moduledoc "Tracks completed saves for one declared source unit and selects coherent file sets."

  alias Minga.LiveDefinition.Source

  @enforce_keys [:receipts]
  defstruct [:receipts, :group]

  @opaque t :: %__MODULE__{
            receipts: Source.receipt(),
            group:
              nil
              | %{
                  id: reference(),
                  valid?: boolean(),
                  owner: pid(),
                  remaining: MapSet.t(String.t()),
                  receipts: Source.receipt()
                }
          }

  @doc "Starts tracking from the exact files inspected for Try."
  @spec new(Source.receipt()) :: t()
  def new(receipts), do: %__MODULE__{receipts: receipts}

  @doc "Records an ordinary completed save, preserving its receipt even if preparation fails."
  @spec single(t(), String.t(), binary()) :: {:ok, Source.receipt(), t()} | {:error, atom()}
  def single(%__MODULE__{group: nil, receipts: receipts} = state, path, digest)
      when is_map_key(receipts, path) and byte_size(digest) == 32 do
    next_receipts = Map.put(receipts, path, digest)
    {:ok, next_receipts, %{state | receipts: next_receipts}}
  end

  def single(%__MODULE__{group: nil}, _path, _digest), do: {:error, :invalid_save_receipt}
  def single(%__MODULE__{}, _path, _digest), do: {:error, :save_group_collecting}

  @doc "Starts a group whose changed members must provide receipts, alongside all unchanged members."
  @spec begin_group(t(), pid(), [String.t()]) :: {:ok, reference(), t()} | {:error, atom()}
  def begin_group(%__MODULE__{group: nil, receipts: receipts} = state, owner, changed)
      when is_pid(owner) and is_list(changed) and changed != [] do
    if Enum.uniq(changed) == changed and Enum.all?(changed, &Map.has_key?(receipts, &1)) do
      id = make_ref()

      group = %{
        id: id,
        valid?: true,
        owner: owner,
        remaining: MapSet.new(changed),
        receipts: receipts
      }

      {:ok, id, %{state | group: group}}
    else
      {:error, :invalid_group_members}
    end
  end

  def begin_group(%__MODULE__{group: nil}, _owner, _changed), do: {:error, :invalid_group_members}
  def begin_group(%__MODULE__{}, _owner, _changed), do: {:error, :save_group_collecting}

  @doc "Records an exact member completion. It never selects a candidate by itself."
  @spec member(t(), reference(), pid(), String.t(), binary()) ::
          {:ok, t()} | {:error, atom()} | {:error, atom(), t()}
  def member(%__MODULE__{group: %{id: id, owner: owner} = group} = state, id, owner, path, digest)
      when byte_size(digest) == 32 do
    if MapSet.member?(group.remaining, path) do
      next_group = %{
        group
        | remaining: MapSet.delete(group.remaining, path),
          receipts: Map.put(group.receipts, path, digest)
      }

      {:ok, %{state | group: next_group}}
    else
      {:error, :unexpected_or_duplicate_member, %{state | group: %{group | valid?: false}}}
    end
  end

  def member(%__MODULE__{}, _id, _owner, _path, _digest), do: {:error, :stale_save_group}

  @doc "Consumes one explicit completion, once every declared write has a receipt."
  @spec complete(t(), reference(), pid()) :: {:ok, Source.receipt(), t()} | {:error, atom()}
  def complete(%__MODULE__{group: %{id: id, owner: owner, valid?: false}}, id, owner),
    do: {:error, :invalid_save_group}

  def complete(%__MODULE__{group: %{id: id, owner: owner} = group} = state, id, owner) do
    if MapSet.size(group.remaining) == 0 do
      {:ok, group.receipts, %{state | receipts: group.receipts, group: nil}}
    else
      {:error, :incomplete_save_group}
    end
  end

  def complete(%__MODULE__{}, _id, _owner), do: {:error, :stale_save_group}

  @doc "Discards a pending group without activating it or rolling back any completed source write."
  @spec abort(t(), reference(), pid()) :: {:ok, t()} | {:error, atom()}
  def abort(%__MODULE__{group: %{id: id, owner: owner}} = state, id, owner),
    do: {:ok, %{state | group: nil}}

  def abort(%__MODULE__{}, _id, _owner), do: {:error, :stale_save_group}

  @doc "Aborts a collecting group when its coordinator is lost."
  @spec recover(t()) :: t()
  def recover(%__MODULE__{} = state), do: %{state | group: nil}

  @doc "Returns the group's identity for its originating editor."
  @spec group(t()) :: reference() | nil
  def group(%__MODULE__{group: %{id: id}}), do: id
  def group(%__MODULE__{group: nil}), do: nil
end
