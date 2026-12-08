defmodule Minga.Remote.ServerReleases do
  @moduledoc """
  Manages side-by-side versioned server releases under `~/.local/share/minga/server/`.

  Per ADR-0003, upgrades unpack each release into its own versioned directory and flip the `current` symlink atomically. Pruning keeps `current` plus at most one previous release directory so disk usage stays bounded while preserving rollback.
  """

  @default_keep_previous 1
  @default_stale_tmp_seconds 3_600

  @doc "Returns the default directory containing versioned server releases."
  @spec default_server_dir() :: String.t()
  def default_server_dir do
    Path.join(Minga.UserPaths.data_dir(), "server")
  end

  @doc """
  Prunes old release directories under `server_dir`, keeping `current` and one previous release directory.

  Pass `:keep_versions` to also protect an active running version that has not yet restarted onto `current`.
  """
  @spec prune(String.t(), keyword()) :: {:ok, [String.t()]} | {:error, term()}
  def prune(server_dir \\ default_server_dir(), opts \\ [])
      when is_binary(server_dir) and is_list(opts) do
    keep_previous = Keyword.get(opts, :keep_previous, @default_keep_previous)
    keep_versions = opts |> Keyword.get(:keep_versions, []) |> MapSet.new()
    stale_seconds = Keyword.get(opts, :stale_tmp_seconds, @default_stale_tmp_seconds)

    if File.dir?(server_dir) do
      prune_existing_dir(server_dir, keep_previous, keep_versions, stale_seconds)
    else
      {:ok, []}
    end
  end

  @spec prune_existing_dir(String.t(), non_neg_integer(), MapSet.t(String.t()), non_neg_integer()) ::
          {:ok, [String.t()]} | {:error, term()}
  defp prune_existing_dir(server_dir, keep_previous, keep_versions, stale_seconds) do
    case File.ls(server_dir) do
      {:ok, entries} ->
        current_target = resolve_current_target(server_dir)
        protected = maybe_put(keep_versions, current_target)
        prune_stale_temp_entries(server_dir, entries, stale_seconds)
        pruned = prune_release_dirs(server_dir, entries, protected, keep_previous)
        {:ok, pruned}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec resolve_current_target(String.t()) :: String.t() | nil
  defp resolve_current_target(server_dir) do
    link_path = Path.join(server_dir, "current")

    case File.read_link(link_path) do
      {:ok, target} -> Path.basename(target)
      {:error, _reason} -> nil
    end
  end

  @spec prune_release_dirs(String.t(), [String.t()], MapSet.t(String.t()), non_neg_integer()) ::
          [String.t()]
  defp prune_release_dirs(server_dir, entries, protected, keep_previous) do
    version_dirs =
      entries
      |> Enum.reject(&ignored_entry?/1)
      |> Enum.filter(&File.dir?(Path.join(server_dir, &1)))

    # When current is missing/broken, keep an extra directory so we never delete everything.
    previous_budget =
      if MapSet.size(protected) == 0, do: max(keep_previous + 1, 2), else: keep_previous

    to_delete =
      version_dirs
      |> Enum.reject(&MapSet.member?(protected, &1))
      |> sort_newest_first(server_dir)
      |> Enum.drop(previous_budget)

    Enum.filter(to_delete, fn name ->
      case File.rm_rf(Path.join(server_dir, name)) do
        {:ok, _removed} -> true
        {:error, _reason, _path} -> false
      end
    end)
  end

  @spec sort_newest_first([String.t()], String.t()) :: [String.t()]
  defp sort_newest_first(names, server_dir) do
    Enum.sort_by(
      names,
      fn name ->
        path = Path.join(server_dir, name)
        {mtime_posix(path), name}
      end,
      :desc
    )
  end

  @spec mtime_posix(String.t()) :: integer()
  defp mtime_posix(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} when is_integer(mtime) -> mtime
      _other -> 0
    end
  end

  @spec prune_stale_temp_entries(String.t(), [String.t()], non_neg_integer()) :: :ok
  defp prune_stale_temp_entries(server_dir, entries, stale_seconds) do
    now = System.os_time(:second)

    entries
    |> Enum.filter(&temp_entry?/1)
    |> Enum.each(fn name ->
      path = Path.join(server_dir, name)

      if now - mtime_posix(path) >= stale_seconds do
        File.rm_rf(path)
      end
    end)
  end

  @spec ignored_entry?(String.t()) :: boolean()
  defp ignored_entry?("current"), do: true
  defp ignored_entry?("." <> _rest), do: true
  defp ignored_entry?(_name), do: false

  @spec temp_entry?(String.t()) :: boolean()
  defp temp_entry?(".staging-" <> _rest), do: true
  defp temp_entry?(".tmp-" <> _rest), do: true
  defp temp_entry?(_name), do: false

  @spec maybe_put(MapSet.t(String.t()), String.t() | nil) :: MapSet.t(String.t())
  defp maybe_put(set, nil), do: set
  defp maybe_put(set, value), do: MapSet.put(set, value)
end
