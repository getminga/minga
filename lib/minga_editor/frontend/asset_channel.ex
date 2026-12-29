defmodule MingaEditor.Frontend.AssetChannel do
  @moduledoc """
  Tracks content-addressed binary assets sent to the connected frontend and paces chunk delivery (#5298).

  Each asset is sent once per frontend connection, in chunks of at most 256 KiB (`@chunk_bytes`), released one chunk per render tick via `pop_chunk/1` so render frames can slip in between. When a frontend reconnects, `reset/1` clears the tracker so live assets are sent again. When no live row references an asset anymore, `reconcile/3` or `plan_async/2` drops it from the active set and emits `asset_release` (and discards any unsent chunks for that asset).
  """

  alias Minga.Frontend.Adapter.GUI.AssetEncoder

  @chunk_bytes 262_144

  @typedoc "A single queued chunk ready to encode as `asset_put`."
  @type chunk :: %{
          sha256: String.t(),
          total_bytes: non_neg_integer(),
          offset: non_neg_integer(),
          media_type: String.t(),
          data: binary()
        }

  @typedoc "Asset metadata and bytes supplied when first enqueueing an asset."
  @type payload :: {media_type :: String.t(), bytes :: binary()}

  @type t :: %__MODULE__{
          known: MapSet.t(String.t()),
          referenced: MapSet.t(String.t()),
          in_flight: %{optional(String.t()) => {reference(), term()}},
          queue: [chunk()]
        }

  defstruct known: MapSet.new(),
            referenced: MapSet.new(),
            in_flight: %{},
            queue: []

  @doc "Maximum bytes carried by one `asset_put` chunk."
  @spec chunk_bytes() :: pos_integer()
  def chunk_bytes, do: @chunk_bytes

  @doc "Returns an empty tracker for a fresh connection."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Clears known assets, in-flight loads, and queued chunks, as on frontend reconnect."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{}), do: new()

  @doc "Returns true when `sha256` has been sent or is queued on this connection."
  @spec known?(t(), String.t()) :: boolean()
  def known?(%__MODULE__{known: known}, sha256) when is_binary(sha256),
    do: MapSet.member?(known, sha256)

  @doc "Returns the number of chunks still waiting to be sent."
  @spec pending_count(t()) :: non_neg_integer()
  def pending_count(%__MODULE__{queue: queue}), do: length(queue)

  @doc """
  Reconciles the live set of referenced asset hashes synchronously using `fetch`.

  - For each hash in `referenced` that is not yet known, calls `fetch.(sha256)`. If it returns `{:ok, {media_type, bytes}}`, splits `bytes` into chunks of at most `chunk_bytes/0`, appends them to the queue, and records the hash as known.
  - For each known hash no longer in `referenced`, drops any queued chunks for it, removes it from `known`, and emits an encoded `asset_release` command.
  """
  @spec reconcile(t(), MapSet.t(String.t()), (String.t() -> {:ok, payload()} | :error)) ::
          {t(), [binary()]}
  def reconcile(%__MODULE__{} = channel, %MapSet{} = referenced, fetch)
      when is_function(fetch, 1) do
    {channel, missing, release_commands} = plan_async(channel, referenced)

    next_channel =
      Enum.reduce(missing, channel, fn sha256, acc ->
        case fetch.(sha256) do
          {:ok, {media_type, bytes}} when is_binary(media_type) and is_binary(bytes) ->
            {updated, _enqueued?} = enqueue_loaded(acc, sha256, media_type, bytes)
            updated

          _missing ->
            mark_load_failed(acc, sha256)
        end
      end)

    {next_channel, release_commands}
  end

  @doc """
  Updates the live referenced set without blocking on disk reads.

  Releases any previously known assets no longer in `referenced`, discards their queued chunks, marks newly needed hashes as `in_flight`, and returns `{updated_channel, missing_hashes, release_commands}`.
  """
  @spec plan_async(t(), MapSet.t(String.t())) :: {t(), [String.t()], [binary()]}
  def plan_async(%__MODULE__{} = channel, %MapSet{} = referenced) do
    {next_channel, to_load, release_commands} =
      plan_async_with_source(channel, referenced, :default)

    {next_channel, Enum.map(to_load, &elem(&1, 0)), release_commands}
  end

  @doc """
  Updates the live referenced set and starts a fresh load whenever an uncached asset has no in-flight load for `source_key`.

  Changing `source_key` (for example after reattaching to a remote session with a new driver) supersedes any stalled load from the old source without waiting for it to time out, returning `{updated_channel, [{sha256, load_ref}], release_commands}`.
  """
  @spec plan_async_with_source(t(), MapSet.t(String.t()), term()) ::
          {t(), [{String.t(), reference()}], [binary()]}
  def plan_async_with_source(%__MODULE__{} = channel, %MapSet{} = referenced, source_key) do
    removed = MapSet.difference(channel.known, referenced)

    {kept_queue, release_commands} =
      if MapSet.size(removed) == 0 do
        {channel.queue, []}
      else
        filtered = Enum.reject(channel.queue, &MapSet.member?(removed, &1.sha256))

        commands =
          removed
          |> Enum.sort()
          |> Enum.map(&AssetEncoder.encode_asset_release/1)

        {filtered, commands}
      end

    known_after_remove = MapSet.difference(channel.known, removed)

    in_flight_kept =
      Map.filter(channel.in_flight, fn {sha256, _entry} ->
        MapSet.member?(referenced, sha256)
      end)

    {next_in_flight, to_load_rev} =
      referenced
      |> MapSet.difference(known_after_remove)
      |> Enum.sort()
      |> Enum.reduce({in_flight_kept, []}, fn sha256, {in_flight_acc, load_acc} ->
        case Map.get(in_flight_acc, sha256) do
          {_existing_ref, ^source_key} ->
            {in_flight_acc, load_acc}

          _missing_or_different_source ->
            load_ref = make_ref()

            {Map.put(in_flight_acc, sha256, {load_ref, source_key}),
             [{sha256, load_ref} | load_acc]}
        end
      end)

    next_channel = %__MODULE__{
      known: known_after_remove,
      referenced: referenced,
      in_flight: next_in_flight,
      queue: kept_queue
    }

    {next_channel, Enum.reverse(to_load_rev), release_commands}
  end

  @doc """
  Enqueues chunks for an asset whose bytes finished loading asynchronously.

  Ignores the result if `sha256` is no longer referenced or is already known.
  Returns `{updated_channel, enqueued?}`.
  """
  @spec enqueue_loaded(t(), String.t(), String.t(), binary()) :: {t(), boolean()}
  def enqueue_loaded(%__MODULE__{} = channel, sha256, media_type, bytes)
      when is_binary(sha256) and is_binary(media_type) and is_binary(bytes) do
    in_flight = Map.delete(channel.in_flight, sha256)

    if MapSet.member?(channel.referenced, sha256) and not MapSet.member?(channel.known, sha256) do
      chunks = chunk_asset(sha256, media_type, bytes)
      next_queue = channel.queue ++ chunks

      {%{
         channel
         | known: MapSet.put(channel.known, sha256),
           in_flight: in_flight,
           queue: next_queue
       }, true}
    else
      {%{channel | in_flight: in_flight}, false}
    end
  end

  @doc "Clears an in-flight load marker after a failed read so a later sync or reconnect can retry."
  @spec mark_load_failed(t(), String.t()) :: t()
  def mark_load_failed(%__MODULE__{} = channel, sha256) when is_binary(sha256) do
    %{channel | in_flight: Map.delete(channel.in_flight, sha256)}
  end

  @doc "Clears an in-flight load marker only when it still matches `load_ref`, ignoring stale failures from superseded reads."
  @spec mark_load_failed(t(), String.t(), reference()) :: t()
  def mark_load_failed(%__MODULE__{in_flight: in_flight} = channel, sha256, load_ref)
      when is_binary(sha256) and is_reference(load_ref) do
    case Map.get(in_flight, sha256) do
      {^load_ref, _source} -> %{channel | in_flight: Map.delete(in_flight, sha256)}
      _stale_or_missing -> channel
    end
  end

  @doc """
  Peeks at the next queued chunk and encodes it as an `asset_put` command without removing it.

  Use together with `drop_chunk/1` so backpressured writes keep the chunk at the head of the queue until the transport accepts it.
  """
  @spec peek_chunk(t()) :: {:ok, binary()} | :empty
  def peek_chunk(%__MODULE__{queue: [chunk | _rest]}) do
    command =
      AssetEncoder.encode_asset_put(
        chunk.sha256,
        chunk.total_bytes,
        chunk.offset,
        chunk.media_type,
        chunk.data
      )

    {:ok, command}
  end

  def peek_chunk(%__MODULE__{queue: []}), do: :empty

  @doc "Removes the head chunk from the queue after the transport accepts it."
  @spec drop_chunk(t()) :: t()
  def drop_chunk(%__MODULE__{queue: [_chunk | rest]} = channel), do: %{channel | queue: rest}
  def drop_chunk(%__MODULE__{queue: []} = channel), do: channel

  @doc """
  Pops at most one queued chunk and encodes it as an `asset_put` command.

  Callers emit one chunk per render tick or pacing step so large images never block render frames.
  """
  @spec pop_chunk(t()) :: {t(), binary() | nil}
  def pop_chunk(%__MODULE__{} = channel) do
    case peek_chunk(channel) do
      {:ok, command} -> {drop_chunk(channel), command}
      :empty -> {channel, nil}
    end
  end

  @doc "Splits `bytes` into ordered chunks of at most `chunk_bytes/0`."
  @spec chunk_asset(String.t(), String.t(), binary()) :: [chunk()]
  def chunk_asset(sha256, media_type, bytes)
      when is_binary(sha256) and is_binary(media_type) and is_binary(bytes) do
    total = byte_size(bytes)

    if total == 0 do
      [%{sha256: sha256, total_bytes: 0, offset: 0, media_type: media_type, data: <<>>}]
    else
      do_chunk(sha256, media_type, bytes, total, 0, [])
    end
  end

  @spec do_chunk(String.t(), String.t(), binary(), non_neg_integer(), non_neg_integer(), [
          chunk()
        ]) :: [chunk()]
  defp do_chunk(_sha256, _media_type, <<>>, _total, _offset, acc), do: Enum.reverse(acc)

  defp do_chunk(sha256, media_type, rest, total, offset, acc) do
    size = min(@chunk_bytes, byte_size(rest))
    <<piece::binary-size(^size), tail::binary>> = rest

    chunk = %{
      sha256: sha256,
      total_bytes: total,
      offset: offset,
      media_type: media_type,
      data: piece
    }

    do_chunk(sha256, media_type, tail, total, offset + size, [chunk | acc])
  end
end
