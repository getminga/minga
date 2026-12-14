defmodule Minga.Extension.UpdateCheck do
  @moduledoc """
  Background extension update check with 24-hour cache gating and per-release dismissal.

  Reuses `Minga.UpdateCheck` gating (`release_build?`, `MINGA_NO_UPDATE_CHECK`, and
  `:update_check` config) and checks Hex and git extensions through `Minga.Extension.Updater`.
  """

  alias Minga.Extension.Entry
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Updater
  alias Minga.Log
  alias Minga.Mode.ExtensionConfirmState
  alias Minga.UpdateCheck
  alias Minga.UserPaths

  @default_interval_seconds 86_400
  @cache_filename "extension_update_check.json"

  @typedoc "Per-extension cached version/dismissal state."
  @type extension_cache_entry :: %{
          available: String.t() | nil,
          notified: String.t() | nil
        }

  @typedoc "Cached extension update-check metadata persisted across launches."
  @type cache :: %{
          last_checked_at: integer() | nil,
          extensions: %{optional(String.t()) => extension_cache_entry()}
        }

  @typedoc "Result of running the background extension update check."
  @type check_result ::
          {:update_available, [ExtensionConfirmState.update_entry()]}
          | {:update_available, [ExtensionConfirmState.update_entry()], [{atom(), String.t()}]}
          | {:error, [{atom(), String.t()}]}
          | :up_to_date
          | :skipped

  @doc """
  Runs the gated extension update check and returns any un-notified compatible updates.
  """
  @spec check(keyword()) :: check_result()
  def check(opts \\ []) do
    if UpdateCheck.enabled?(opts) do
      run_check(opts)
    else
      :skipped
    end
  end

  @doc "Returns the path to the extension update check cache JSON file."
  @spec cache_path(keyword()) :: String.t()
  def cache_path(opts \\ []) do
    Keyword.get_lazy(opts, :cache_path, fn ->
      Path.join(UserPaths.state_dir(), @cache_filename)
    end)
  end

  @doc "Reads the cached extension update-check state from disk."
  @spec read_cache(String.t()) :: cache()
  def read_cache(path) when is_binary(path) do
    case File.read(path) do
      {:ok, contents} -> decode_cache(contents)
      {:error, _reason} -> empty_cache()
    end
  end

  @doc "Atomically writes the cached extension update-check state to `path`."
  @spec write_cache(String.t(), cache()) :: :ok | {:error, term()}
  def write_cache(path, cache) when is_binary(path) and is_map(cache) do
    dir = Path.dirname(path)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    payload = cache |> encode_cache() |> JSON.encode!()

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, payload <> "\n"),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  # ── Private: Check orchestration ────────────────────────────────────────────

  @spec run_check(keyword()) :: check_result()
  defp run_check(opts) do
    registry = Keyword.get(opts, :registry, ExtRegistry)
    entries = Keyword.get_lazy(opts, :entries, fn -> ExtRegistry.all(registry) end)
    checkable = Enum.filter(entries, fn {_name, entry} -> checkable_entry?(entry) end)

    if checkable == [] do
      :up_to_date
    else
      path = cache_path(opts)
      now = Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end)
      interval = Keyword.get(opts, :interval_seconds, @default_interval_seconds)
      cache = read_cache(path)

      if UpdateCheck.stale?(cache, now, interval) do
        refresh_and_evaluate(checkable, opts, path, cache, now)
      else
        :skipped
      end
    end
  end

  @spec checkable_entry?(Entry.t()) :: boolean()
  defp checkable_entry?(%Entry{source: {:hex, _}}), do: true
  defp checkable_entry?(%Entry{source: {:git, %{ref: nil}}}), do: true
  defp checkable_entry?(_entry), do: false

  @spec refresh_and_evaluate(
          [{atom(), Entry.t()}],
          keyword(),
          String.t(),
          cache(),
          integer()
        ) :: check_result()
  defp refresh_and_evaluate(entries, opts, path, cache, now) do
    %{updates: updates, errors: errors} = Updater.check_updates(entries, opts)
    unnotified = filter_unnotified(updates, cache.extensions)
    updated_extensions = merge_notified_extensions(cache.extensions, unnotified)

    # Only advance last_checked_at when every check succeeded so failed checks retry later.
    next_checked_at = if errors == [], do: now, else: cache.last_checked_at
    persist_cache(path, %{last_checked_at: next_checked_at, extensions: updated_extensions})

    format_result(unnotified, errors)
  end

  @spec format_result([ExtensionConfirmState.update_entry()], [{atom(), String.t()}]) ::
          check_result()
  defp format_result([], []), do: :up_to_date
  defp format_result([], errors), do: {:error, errors}
  defp format_result(updates, []), do: {:update_available, updates}
  defp format_result(updates, errors), do: {:update_available, updates, errors}

  @spec filter_unnotified(
          [ExtensionConfirmState.update_entry()],
          %{optional(String.t()) => extension_cache_entry()}
        ) :: [ExtensionConfirmState.update_entry()]
  defp filter_unnotified(updates, cached_extensions) do
    Enum.filter(updates, fn update ->
      key = Atom.to_string(update.name)

      case Map.get(cached_extensions, key) do
        %{notified: notified} when is_binary(notified) ->
          newer_than_notified?(update.source_type, notified, update.new_ref)

        _ ->
          true
      end
    end)
  end

  @spec newer_than_notified?(:hex | :git, String.t(), String.t()) :: boolean()
  defp newer_than_notified?(:hex, notified, available),
    do: UpdateCheck.newer_version?(notified, available)

  defp newer_than_notified?(:git, notified, available),
    do: notified != available

  @spec merge_notified_extensions(
          %{optional(String.t()) => extension_cache_entry()},
          [ExtensionConfirmState.update_entry()]
        ) :: %{optional(String.t()) => extension_cache_entry()}
  defp merge_notified_extensions(cached, unnotified) do
    Enum.reduce(unnotified, cached, fn %{name: name, new_ref: available}, acc ->
      Map.put(acc, Atom.to_string(name), %{available: available, notified: available})
    end)
  end

  @spec persist_cache(String.t(), cache()) :: :ok
  defp persist_cache(path, cache) do
    case write_cache(path, cache) do
      :ok ->
        :ok

      {:error, reason} ->
        Log.debug(
          :editor,
          "Failed to write extension update check cache #{path}: #{inspect(reason)}"
        )

        :ok
    end
  end

  # ── Private: Cache serialization ────────────────────────────────────────────

  @spec empty_cache() :: cache()
  defp empty_cache, do: %{last_checked_at: nil, extensions: %{}}

  @spec decode_cache(String.t()) :: cache()
  defp decode_cache(contents) do
    case JSON.decode(contents) do
      {:ok, map} when is_map(map) ->
        %{
          last_checked_at: decode_timestamp(Map.get(map, "last_checked_at")),
          extensions: decode_extensions(Map.get(map, "extensions"))
        }

      _other ->
        empty_cache()
    end
  end

  @spec decode_extensions(term()) :: %{optional(String.t()) => extension_cache_entry()}
  defp decode_extensions(map) when is_map(map) do
    Enum.reduce(map, %{}, fn
      {key, entry}, acc when is_binary(key) and is_map(entry) ->
        Map.put(acc, key, %{
          available: decode_string(Map.get(entry, "available")),
          notified: decode_string(Map.get(entry, "notified"))
        })

      _, acc ->
        acc
    end)
  end

  defp decode_extensions(_other), do: %{}

  @spec decode_string(term()) :: String.t() | nil
  defp decode_string(val) when is_binary(val), do: val
  defp decode_string(_other), do: nil

  @spec decode_timestamp(term()) :: integer() | nil
  defp decode_timestamp(ts) when is_integer(ts) and ts >= 0, do: ts

  defp decode_timestamp(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt)
      {:error, _reason} -> nil
    end
  end

  defp decode_timestamp(_other), do: nil

  @spec encode_cache(cache()) :: map()
  defp encode_cache(cache) do
    encoded_exts =
      Map.new(cache.extensions, fn {name, entry} ->
        {name, %{"available" => entry.available, "notified" => entry.notified}}
      end)

    %{
      "last_checked_at" => encode_timestamp(cache.last_checked_at),
      "extensions" => encoded_exts
    }
  end

  @spec encode_timestamp(integer() | nil) :: String.t() | nil
  defp encode_timestamp(nil), do: nil

  defp encode_timestamp(ts) when is_integer(ts) do
    ts |> DateTime.from_unix!() |> DateTime.to_iso8601()
  end
end
