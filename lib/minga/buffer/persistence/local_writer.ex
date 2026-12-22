defmodule Minga.Buffer.Persistence.LocalWriter do
  @moduledoc """
  Owns the complete atomic commit protocol for one local buffer save.

  The workflow resolves a final symlink, stages the content and metadata in a
  unique sibling, then checks whether the write can still commit. Existing
  targets use atomic rename; exclusive creation cannot replace a target that
  appeared after save-intent validation. Approval-bound production saves use
  the native helper to pin the directory and operate on the staged inode.

  A successful commit remains successful when post-commit temporary cleanup
  fails. That failure is logged because the new destination is already
  authoritative and the Buffer must advance its saved revision.
  """

  alias Minga.Buffer.Persistence
  alias Minga.Buffer.Persistence.Backing
  alias Minga.Buffer.Persistence.DestinationCommit
  alias Minga.Buffer.Persistence.NativeAtomicSave
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Project.WriteTarget

  @typep commit_observation ::
           {Backing.snapshot() | nil, WriteTarget.stamp() | nil}

  @max_symlink_depth 40

  @doc "Writes local content and returns backing evidence when the atomic commit proves it."
  @spec write(String.t(), binary(), Persistence.write_policy(), module(), keyword()) ::
          {:ok, Backing.commit() | nil} | {:error, term()}
  def write(path, content, policy, file_system \\ SystemFileSystem, opts \\ [])
      when is_binary(path) and is_binary(content) and is_atom(file_system) and is_list(opts) do
    with {:ok, target} <- resolve_final_symlink(file_system, path, opts),
         :ok <- authorize_target(target, opts) do
      write_authorized(file_system, target, content, policy, opts)
    end
  end

  @spec write_authorized(module(), String.t(), binary(), Persistence.write_policy(), keyword()) ::
          {:ok, Backing.commit() | nil} | {:error, term()}
  defp write_authorized(SystemFileSystem, target, content, policy, opts) do
    if Keyword.has_key?(opts, :authorize_target) do
      write_native(target, content, policy, opts)
    else
      write_by_path(SystemFileSystem, target, content, policy, opts)
    end
  end

  defp write_authorized(file_system, target, content, policy, opts),
    do: write_by_path(file_system, target, content, policy, opts)

  @spec write_native(String.t(), binary(), Persistence.write_policy(), keyword()) ::
          {:ok, Backing.commit() | nil} | {:error, term()}
  defp write_native(target, content, policy, opts) do
    staging_directory = unique_temporary_path(target)
    temporary = Path.join(staging_directory, "data")

    result =
      NativeAtomicSave.write(
        target,
        Path.basename(staging_directory),
        content,
        policy,
        opts,
        fn ->
          before = observed(Backing.observe(target))
          staged = observed(WriteTarget.file_stamp(temporary))

          with :ok <- check_staged(staged, opts),
               :ok <- check_commit(target, opts),
               do: {:ok, {before, staged}}
        end
      )

    case result do
      {:ok, observation, cleanup} ->
        {:ok, observation} = finish({:ok, observation}, cleanup, staging_directory)
        {:ok, installed_backing(target, observation)}

      {:error, _reason} = error ->
        error
    end
  end

  @spec write_by_path(module(), String.t(), binary(), Persistence.write_policy(), keyword()) ::
          {:ok, Backing.commit() | nil} | {:error, term()}
  defp write_by_path(file_system, target_path, content, policy, opts) do
    with {:ok, target_metadata} <- existing_metadata(file_system, target_path, opts),
         :ok <- file_system.mkdir_p(Path.dirname(target_path), opts),
         temporary_path = unique_temporary_path(target_path),
         {:ok, device} <- file_system.open_exclusive(temporary_path, opts),
         :ok <- authorize_staging(file_system, device, temporary_path, opts) do
      write_open_transaction(
        file_system,
        device,
        temporary_path,
        target_path,
        target_metadata,
        content,
        policy,
        opts
      )
    end
  end

  @spec authorize_staging(module(), IO.device(), String.t(), keyword()) ::
          :ok | {:error, term()}
  defp authorize_staging(file_system, device, temporary, opts) do
    if Keyword.has_key?(opts, :authorize_target) and not staging_matches?(device, temporary) do
      # Once the name points elsewhere, do not use it to clean up the empty file.
      transaction_ready({:error, :write_target_changed}, file_system.close(device, opts))
    else
      :ok
    end
  end

  @spec staging_matches?(IO.device(), String.t()) :: boolean()
  defp staging_matches?(device, temporary) do
    case Backing.descriptor_stamp(device) do
      {:ok, stamp} -> Backing.observe(temporary) == {:ok, {temporary, stamp}}
      {:error, _reason} -> false
    end
  end

  @spec write_open_transaction(
          module(),
          term(),
          String.t(),
          String.t(),
          File.Stat.t() | nil,
          binary(),
          Persistence.write_policy(),
          keyword()
        ) :: {:ok, Backing.commit() | nil} | {:error, term()}
  defp write_open_transaction(
         file_system,
         device,
         temporary_path,
         target_path,
         target_metadata,
         content,
         policy,
         opts
       ) do
    prepared =
      with :ok <- file_system.write(device, content, opts),
           :ok <- file_system.preserve_metadata(temporary_path, target_metadata, opts) do
        file_system.flush(device, opts)
      end

    staged = if prepared == :ok, do: observed(Backing.descriptor_stamp(device))
    closed = file_system.close(device, opts)

    commit_result =
      case transaction_ready(prepared, closed) do
        :ok -> commit(file_system, temporary_path, target_path, policy, opts, staged)
        {:error, _reason} = error -> error
      end

    case commit_result do
      {:error, :write_outcome_unconfirmed} = unknown ->
        # A delegated operation may still need the staged entry.
        unknown

      settled ->
        cleanup_result = remove_temporary(file_system, temporary_path, opts)

        with {:ok, observation} <- finish(settled, cleanup_result, temporary_path) do
          {:ok, installed_backing(target_path, observation)}
        end
    end
  end

  @spec transaction_ready(:ok | {:error, term()}, :ok | {:error, term()}) ::
          :ok | {:error, term()}
  defp transaction_ready(:ok, closed), do: closed
  defp transaction_ready({:error, _reason} = error, :ok), do: error

  defp transaction_ready({:error, reason}, {:error, close_reason}),
    do: {:error, {reason, {:close_failed, close_reason}}}

  @spec commit(
          module(),
          String.t(),
          String.t(),
          Persistence.write_policy(),
          keyword(),
          WriteTarget.stamp() | nil
        ) :: {:ok, commit_observation()} | {:error, term()}
  defp commit(file_system, temporary, target, policy, opts, staged) do
    before = observed(Backing.observe(target))
    staged = if WriteTarget.file_stamp(temporary) == {:ok, staged}, do: staged

    with :ok <- install_entry(file_system, temporary, target, policy, opts, staged),
         do: {:ok, {before, staged}}
  end

  @spec install_entry(
          module(),
          String.t(),
          String.t(),
          Persistence.write_policy(),
          keyword(),
          WriteTarget.stamp() | nil
        ) :: :ok | {:error, term()}
  defp install_entry(file_system, temporary, target, policy, opts, staged) do
    case Keyword.get(opts, :file_commit) do
      nil ->
        with :ok <- check_entry(target, staged, opts),
             do: commit_entry(file_system, temporary, target, policy, opts)

      claim ->
        fs_opts = Keyword.drop(opts, [:before_commit, :authorize_target, :file_commit])

        DestinationCommit.run(
          claim,
          fn -> check_entry(target, staged, opts) end,
          fn -> commit_entry(file_system, temporary, target, policy, fs_opts) end
        )
    end
  end

  @spec check_entry(String.t(), WriteTarget.stamp() | nil, keyword()) :: :ok | {:error, term()}
  defp check_entry(target, staged, opts) do
    with :ok <- check_staged(staged, opts), do: check_commit(target, opts)
  end

  @spec check_staged(WriteTarget.stamp() | nil, keyword()) ::
          :ok | {:error, :write_target_changed}
  defp check_staged(nil, opts) do
    if Keyword.has_key?(opts, :authorize_target), do: {:error, :write_target_changed}, else: :ok
  end

  defp check_staged(_staged, _opts), do: :ok

  @spec commit_entry(module(), String.t(), String.t(), Persistence.write_policy(), keyword()) ::
          :ok | {:error, term()}
  defp commit_entry(file_system, temporary, target, :replace, opts),
    do: file_system.rename(temporary, target, opts)

  defp commit_entry(file_system, temporary, target, :exclusive_create, opts),
    do: file_system.link(temporary, target, opts)

  @doc false
  @spec check_commit(String.t(), keyword()) :: :ok | {:error, term()}
  def check_commit(target, opts) do
    check = Keyword.get(opts, :before_commit)
    with :ok <- authorize_target(target, opts), do: if(check, do: check.(), else: :ok)
  end

  @spec authorize_target(String.t(), keyword()) :: :ok | {:error, term()}
  defp authorize_target(target, opts) do
    case Keyword.get(opts, :authorize_target) do
      nil -> :ok
      authorize -> authorize.(target)
    end
  end

  @spec finish({:ok, commit_observation()} | {:error, term()}, :ok | {:error, term()}, String.t()) ::
          {:ok, commit_observation()} | {:error, term()}
  defp finish(result, :ok, _temporary), do: result

  defp finish({:ok, _observation} = committed, {:error, reason}, temporary) do
    Minga.Log.warning(
      :editor,
      "Local save committed but could not remove temporary file #{temporary}: #{inspect(reason)}"
    )

    committed
  end

  defp finish({:error, reason}, {:error, cleanup_reason}, _temporary) do
    {:error, {reason, {:cleanup_failed, cleanup_reason}}}
  end

  @spec observed({:ok, value} | {:error, term()}) :: value | nil when value: term()
  defp observed({:ok, value}), do: value
  defp observed({:error, _reason}), do: nil

  @spec installed_backing(String.t(), commit_observation()) :: Backing.commit() | nil
  defp installed_backing(_target, {_before, nil}), do: nil

  defp installed_backing(target, {before, staged}) do
    case Backing.observe(target) do
      {:ok, {_path, stamp} = written} ->
        if Backing.installed?(staged, stamp), do: {before, written}

      {:error, _reason} ->
        nil
    end
  end

  @spec resolve_final_symlink(module(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp resolve_final_symlink(file_system, path, opts) do
    resolve_final_symlink(file_system, Path.expand(path), 0, opts)
  end

  @spec resolve_final_symlink(module(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp resolve_final_symlink(_file_system, _path, @max_symlink_depth, _opts),
    do: {:error, :eloop}

  defp resolve_final_symlink(file_system, path, depth, opts) do
    case file_system.lstat(path, opts) do
      {:ok, %{type: :symlink}} -> resolve_link(file_system, path, depth, opts)
      {:ok, _stat} -> {:ok, path}
      {:error, :enoent} -> {:ok, path}
      {:error, _reason} = error -> error
    end
  end

  @spec resolve_link(module(), String.t(), non_neg_integer(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp resolve_link(file_system, path, depth, opts) do
    case file_system.read_link(path, opts) do
      {:ok, link} ->
        resolved =
          if Path.type(link) == :absolute, do: link, else: Path.join(Path.dirname(path), link)

        resolve_final_symlink(file_system, Path.expand(resolved), depth + 1, opts)

      {:error, _reason} = error ->
        error
    end
  end

  @spec existing_metadata(module(), String.t(), keyword()) ::
          {:ok, File.Stat.t() | nil} | {:error, term()}
  defp existing_metadata(file_system, path, opts) do
    case file_system.stat(path, opts) do
      {:ok, stat} -> {:ok, stat}
      {:error, :enoent} -> {:ok, nil}
      {:error, _reason} = error -> error
    end
  end

  @spec unique_temporary_path(String.t()) :: String.t()
  defp unique_temporary_path(target) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    Path.join(Path.dirname(target), ".#{Path.basename(target)}.minga-save-#{suffix}.tmp")
  end

  @spec remove_temporary(module(), String.t(), keyword()) :: :ok | {:error, term()}
  defp remove_temporary(file_system, path, opts) do
    case file_system.remove(path, opts) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end
end
