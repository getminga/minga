defmodule Minga.Extension.Git do
  @moduledoc """
  Resolves git-sourced extensions by cloning and updating repos.

  New `git:` checkouts live under `$XDG_DATA_HOME/minga/extension_sources/`, separate from extension data. Existing checkouts under `extensions/` stay in place. Subsequent boots reuse the checkout without fetching; explicit updates via `SPC h e u` fetch and fast-forward.

  A checkout is published only once it is the revision the config asks for, from the repository the config names. A clone goes into a private sibling directory, checks out a `ref:` pin there, verifies that `HEAD` is that commit, records the source it verified (the repository URL and the pin), and only then moves into place. A failed clone or a pin that does not resolve leaves nothing behind that counts as installed. A checkout whose recorded source differs from the config's (another URL or another pin, or an older checkout that recorded none) is verified again locally, and cloned again when its `origin` is another repository or its `HEAD` is not that commit. A tag of the same name in another repository is not the same revision.
  """

  @typedoc "The `git:` source options of a declaration."
  @type git_opts :: %{
          required(:url) => String.t(),
          optional(:branch) => String.t() | nil,
          optional(:ref) => String.t() | nil
        }

  # Inside `.git`, so the extension's own files never see it: the source (URL and pin) a published checkout was verified
  # against.
  @verified_file "minga-verified-ref"

  @typedoc "Summary of available updates for a git extension."
  @type update_info :: %{
          name: atom(),
          old_ref: String.t(),
          new_ref: String.t(),
          commit_count: non_neg_integer(),
          branch: String.t() | nil
        }

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Ensures the extension's checkout exists at the revision `git_opts` asks for, and returns its path.

  A checkout already verified against the same source, the same repository URL and pin, answers at once, with no network. One that is not (an older checkout, or a URL or pin the config changed) is verified locally and recorded; when its `origin` is another repository or its `HEAD` another commit, the repo is cloned again. A new clone is published only after its pin is verified, so a failure leaves the previous checkout (or none) in place. `opts` takes `:data_dir`.
  """
  @spec ensure_cloned(atom(), git_opts(), keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def ensure_cloned(name, git_opts, opts \\ []) do
    dest = extension_path(name, opts)

    cond do
      verified?(dest, git_opts) -> {:ok, dest}
      checkout_of?(dest, git_opts) -> record_verified(dest, git_opts)
      true -> clone_and_publish(name, git_opts, dest)
    end
  end

  @doc """
  Whether the extension's checkout exists and was verified against the source `git_opts` names, its repository URL and pin, so `ensure_cloned/3` would answer at once.

  It only reads files. A checkout verified against another URL or pin, or one that recorded no source, does not count, so it goes through `ensure_cloned/3` again.
  """
  @spec cloned?(atom(), git_opts(), keyword()) :: boolean()
  def cloned?(name, git_opts, opts \\ []),
    do: verified?(extension_path(name, opts), git_opts)

  @doc """
  Fetches remote changes and returns update info without applying them.

  Returns `{:ok, update_info}` if there are new commits available,
  `:up_to_date` if already current, or `{:error, reason}` on failure.
  """
  @spec fetch_updates(
          atom(),
          %{url: String.t(), branch: String.t() | nil, ref: String.t() | nil},
          keyword()
        ) ::
          {:ok, update_info()} | :up_to_date | {:error, String.t()}
  def fetch_updates(name, git_opts, opts \\ []) do
    dest = extension_path(name, opts)

    if File.dir?(Path.join(dest, ".git")) do
      fetch_and_compare(name, git_opts, dest)
    else
      {:error, "extension #{name}: not cloned yet"}
    end
  end

  @doc """
  Applies a previously fetched update by fast-forwarding the local checkout.
  """
  @spec apply_update(atom()) :: :ok | {:error, String.t()}
  def apply_update(name) do
    dest = extension_path(name)

    case git(dest, ["merge", "--ff-only", "FETCH_HEAD"]) do
      {_output, 0} -> :ok
      {output, _} -> {:error, "fast-forward failed for #{name}: #{String.trim(output)}"}
    end
  end

  @doc """
  Rolls back to a specific ref after a failed update or compile.
  """
  @spec rollback(atom(), String.t()) :: :ok | {:error, String.t()}
  def rollback(name, ref) do
    dest = extension_path(name)

    case git(dest, ["checkout", ref]) do
      {_output, 0} -> :ok
      {output, _} -> {:error, "rollback failed for #{name}: #{String.trim(output)}"}
    end
  end

  @doc """
  Returns the current HEAD ref (short hash) for a cloned extension.
  """
  @spec current_ref(atom()) :: {:ok, String.t()} | {:error, String.t()}
  def current_ref(name) do
    dest = extension_path(name)

    if File.dir?(dest) do
      case git(dest, ["rev-parse", "--short", "HEAD"]) do
        {ref, 0} -> {:ok, String.trim(ref)}
        {output, _} -> {:error, "could not read HEAD for #{name}: #{String.trim(output)}"}
      end
    else
      {:error, "extension #{name}: not cloned"}
    end
  end

  @doc "Returns the local cache path for a named extension."
  @spec extension_path(atom(), keyword()) :: String.t()
  def extension_path(name, opts \\ []) do
    data_dir = Keyword.get_lazy(opts, :data_dir, &Minga.UserPaths.data_dir/0)
    id = Atom.to_string(name)
    legacy_path = Path.join([data_dir, "extensions", id])

    if File.dir?(Path.join(legacy_path, ".git")) do
      legacy_path
    else
      Path.join([data_dir, "extension_sources", id])
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec verified?(String.t(), git_opts()) :: boolean()
  defp verified?(dest, git_opts) do
    key = source_key(git_opts)

    case File.read(Path.join([dest, ".git", @verified_file])) do
      {:ok, ^key} -> true
      _other -> false
    end
  end

  # The source a checkout is verified against: the repository and the pin, one per line.
  @spec source_key(git_opts()) :: String.t()
  defp source_key(%{url: url} = git_opts),
    do: url <> "\n" <> (Map.get(git_opts, :ref) || "")

  # The locator is compared byte for byte, exactly as it is passed to `git clone`: `repo` and `repo.git`, a path with
  # and without a trailing slash, or with and without trailing spaces, can name different repositories, so two
  # spellings count as two sources. A config that switches spelling costs one reclone, never the wrong code.

  # Whether an existing checkout is the source `git_opts` names, asking only the local repository: its `origin` is
  # the configured repository and its `HEAD` is the pinned commit.
  @spec checkout_of?(String.t(), git_opts()) :: boolean()
  defp checkout_of?(dest, %{url: url} = git_opts) do
    File.dir?(Path.join(dest, ".git")) and origin?(dest, url) and
      at_ref?(dest, Map.get(git_opts, :ref))
  end

  @spec origin?(String.t(), String.t()) :: boolean()
  defp origin?(dest, url) do
    # `--null` ends the value with a NUL instead of a newline, so only Git's terminator is removed and the value
    # itself is compared as stored.
    case System.cmd("git", ["config", "--null", "--get", "remote.origin.url"], cd: dest) do
      {origin, 0} -> String.replace_suffix(origin, <<0>>, "") == url
      _no_origin -> false
    end
  end

  # Whether the checkout's HEAD is the commit `ref` names, asking only the local repository.
  @spec at_ref?(String.t(), String.t() | nil) :: boolean()
  defp at_ref?(_dest, nil), do: true

  defp at_ref?(dest, ref) do
    with {head, 0} <- git(dest, ["rev-parse", "--verify", "HEAD^{commit}"]),
         {target, 0} <-
           git(dest, ["rev-parse", "--verify", "--end-of-options", "#{ref}^{commit}"]) do
      String.trim(head) == String.trim(target)
    else
      _other -> false
    end
  end

  @spec record_verified(String.t(), git_opts()) :: {:ok, String.t()} | {:error, String.t()}
  defp record_verified(dest, git_opts) do
    case File.write(Path.join([dest, ".git", @verified_file]), source_key(git_opts)) do
      :ok ->
        {:ok, dest}

      {:error, reason} ->
        {:error, "cannot record the checkout of #{dest}: #{:file.format_error(reason)}"}
    end
  end

  # Clones into a private sibling, checks out and verifies the pin there, and moves the result into place only then.
  @spec clone_and_publish(atom(), git_opts(), String.t()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp clone_and_publish(name, git_opts, dest) do
    File.mkdir_p!(Path.dirname(dest))
    staging = "#{dest}.partial-#{unique_suffix()}"

    result =
      with :ok <- clone(name, git_opts, staging),
           :ok <- checkout_ref(name, git_opts, staging),
           :ok <- verify_ref(name, git_opts, staging),
           {:ok, _staging} <- record_verified(staging, git_opts) do
        publish(staging, dest)
      end

    File.rm_rf(staging)
    result
  end

  @spec clone(atom(), git_opts(), String.t()) :: :ok | {:error, String.t()}
  defp clone(name, git_opts, dest) do
    case System.cmd("git", build_clone_args(git_opts, dest), stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, _} -> {:error, "git clone failed for #{name}: #{String.trim(output)}"}
    end
  end

  @spec build_clone_args(git_opts(), String.t()) :: [String.t()]
  defp build_clone_args(%{url: url} = git_opts, dest) do
    branch_args =
      case Map.get(git_opts, :branch) do
        nil -> []
        branch -> ["--branch", branch]
      end

    ["clone", "--depth", "1"] ++ branch_args ++ ["--", url, dest]
  end

  @spec checkout_ref(atom(), git_opts(), String.t()) :: :ok | {:error, String.t()}
  defp checkout_ref(name, git_opts, dest) do
    case Map.get(git_opts, :ref) do
      nil ->
        :ok

      ref ->
        # A pin may name a commit the shallow clone does not have.
        git(dest, ["fetch", "--unshallow", "origin"])

        case git(dest, ["checkout", "--detach", ref, "--"]) do
          {_output, 0} ->
            :ok

          {output, _} ->
            {:error, "checkout ref #{ref} failed for #{name}: #{String.trim(output)}"}
        end
    end
  end

  @spec verify_ref(atom(), git_opts(), String.t()) :: :ok | {:error, String.t()}
  defp verify_ref(name, git_opts, dest) do
    ref = Map.get(git_opts, :ref)

    if at_ref?(dest, ref),
      do: :ok,
      else: {:error, "checkout of #{name} is not at ref #{ref}"}
  end

  # A checkout that was there before is replaced only now, with the verified one.
  @spec publish(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp publish(staging, dest) do
    retired = "#{dest}.old-#{unique_suffix()}"
    had_previous? = File.exists?(dest)

    with :ok <- if(had_previous?, do: File.rename(dest, retired), else: :ok),
         :ok <- File.rename(staging, dest) do
      File.rm_rf(retired)
      {:ok, dest}
    else
      {:error, reason} ->
        if had_previous? and not File.exists?(dest), do: File.rename(retired, dest)
        {:error, "cannot publish the checkout at #{dest}: #{:file.format_error(reason)}"}
    end
  end

  @spec unique_suffix() :: String.t()
  defp unique_suffix, do: 9 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @spec fetch_and_compare(atom(), map(), String.t()) ::
          {:ok, update_info()} | :up_to_date | {:error, String.t()}
  defp fetch_and_compare(name, git_opts, dest) do
    # Pinned refs don't get updates
    if git_opts.ref do
      :up_to_date
    else
      do_fetch_and_compare(name, git_opts, dest)
    end
  end

  @spec do_fetch_and_compare(atom(), map(), String.t()) ::
          {:ok, update_info()} | :up_to_date | {:error, String.t()}
  defp do_fetch_and_compare(name, git_opts, dest) do
    case git(dest, ["fetch", "origin"]) do
      {_output, 0} ->
        compare_refs(name, git_opts, dest)

      {output, _} ->
        {:error, "fetch failed for #{name}: #{String.trim(output)}"}
    end
  end

  @spec compare_refs(atom(), map(), String.t()) ::
          {:ok, update_info()} | :up_to_date
  defp compare_refs(name, git_opts, dest) do
    branch = git_opts.branch || "main"
    remote_ref = "origin/#{branch}"

    {old_ref, 0} = git(dest, ["rev-parse", "--short", "HEAD"])
    {new_ref, 0} = git(dest, ["rev-parse", "--short", remote_ref])

    old_ref = String.trim(old_ref)
    new_ref = String.trim(new_ref)

    if old_ref == new_ref do
      :up_to_date
    else
      {count_str, 0} = git(dest, ["rev-list", "--count", "HEAD..#{remote_ref}"])
      count = count_str |> String.trim() |> String.to_integer()

      {:ok,
       %{
         name: name,
         old_ref: old_ref,
         new_ref: new_ref,
         commit_count: count,
         branch: branch
       }}
    end
  end

  @type source_revision :: %{ref: String.t(), blobs: %{String.t() => String.t()}}

  @doc "Pins the current managed checkout's source paths to one Git commit."
  @spec source_revision(String.t()) :: {:ok, source_revision()} | {:error, term()}
  def source_revision(dir) do
    with {commit, 0} <- git(dir, ["rev-parse", "--verify", "HEAD^{commit}"]),
         ref = String.trim(commit),
         {tree, 0} <- git(dir, ["ls-tree", "-r", "-z", "--full-tree", ref, "--"]) do
      blobs =
        for record <- :binary.split(tree, <<0>>, [:global]),
            [header, path] <- [:binary.split(record, <<9>>)],
            [mode, "blob", oid] <- [String.split(header, " ")],
            mode in ["100644", "100755"],
            into: %{},
            do: {path, oid}

      {:ok, %{ref: ref, blobs: blobs}}
    else
      {output, _status} -> {:error, "could not pin extension Git source: #{String.trim(output)}"}
    end
  end

  @doc "Verifies bytes read from disk against the pinned commit's regular-file blob."
  @spec verify_source_blob(source_revision(), String.t(), binary() | nil) ::
          :ok | {:error, term()}
  def verify_source_blob(%{blobs: blobs, ref: ref}, path, contents) do
    case {Map.get(blobs, path), contents} do
      {nil, nil} ->
        :ok

      {oid, bytes} when is_binary(oid) and is_binary(bytes) ->
        algorithm = if byte_size(oid) == 64, do: :sha256, else: :sha
        hash = :crypto.hash(algorithm, ["blob ", Integer.to_string(byte_size(bytes)), 0, bytes])
        if Base.encode16(hash, case: :lower) == oid, do: :ok, else: source_changed(ref, path)

      _ ->
        source_changed(ref, path)
    end
  end

  @spec source_changed(String.t(), String.t()) :: {:error, term()}
  defp source_changed(ref, path), do: {:error, {:extension_git_source_changed, ref, path}}

  @spec git(String.t(), [String.t()]) :: {String.t(), non_neg_integer()}
  defp git(dir, args) do
    System.cmd("git", args, cd: dir, stderr_to_stdout: true)
  end
end
