defmodule Minga.Project.Consent do
  @moduledoc """
  Explicit per-project trust consent and cryptographic hash persistence.

  Nothing a project supplies (`.minga.exs`, `.minga/mcp.json`, `.minga/plugins`, `AGENTS.md`, `.minga/AGENTS.md`, `.agents/skills`, `.minga/skills`, or `.minga/permissions.local.toml`) is evaluated, started, or supplied to the Agent until the user has explicitly trusted that project's current content.

  Decisions are stored in the user's own data directory (`Minga.UserPaths.data_dir()/trusted-projects.json`), never inside the project itself, keyed by the project's canonical root and the SHA-256 digest computed by `Minga.Project.Sources.inspect_trust/2`. When any trusted file, code root, or declared process changes, the stored hash no longer matches and Minga asks again before loading it.
  """

  alias Minga.Log
  alias Minga.Project.Root
  alias Minga.Project.Sources
  alias Minga.Project.Trust
  alias Minga.UserPaths

  @store_filename "trusted-projects.json"
  @store_version 1

  @typedoc "Why an otherwise-valid project root is not trusted yet."
  @type untrusted_reason :: :never_trusted | :changed

  @typedoc "Result of checking whether a project root is trusted."
  @type check_result ::
          {:ok, :empty, Sources.trust_inspection()}
          | {:ok, :trusted, Sources.trust_inspection()}
          | {:untrusted, untrusted_reason(), Sources.trust_inspection()}
          | {:error, Trust.config_refusal()}

  @typedoc "One persisted project trust record."
  @type trust_record :: %{
          root: String.t(),
          hash: String.t(),
          trusted_at: String.t()
        }

  @typedoc "Why `trust!/2` refused to record consent."
  @type trust_error ::
          Trust.config_refusal()
          | {:too_many_entries, root :: String.t(), limit :: pos_integer()}
          | {:stale_digest, canonical_root :: String.t(), current_digest :: String.t()}
          | {:store_error, term()}

  @typedoc "Options accepted by `Minga.Project.Consent` functions."
  @type option ::
          Trust.option()
          | {:store_path, String.t()}
          | {:broadcast?, boolean()}
          | {:expected_digest, String.t()}

  @doc "Returns the default trust store path under the user's data directory."
  @spec default_store_path() :: String.t()
  def default_store_path do
    Path.join(UserPaths.data_dir(), @store_filename)
  end

  @doc """
  Checks whether `root` passes ownership rules and matches a stored explicit trust record.

  Returns `{:ok, :empty, inspection}` when the project passes `Minga.Project.Trust.config_root/2` and supplies nothing that runs or loads, `{:ok, :trusted, inspection}` when its current content digest matches the user's saved consent, `{:untrusted, :never_trusted | :changed, inspection}` when explicit trust is required, or `{:error, refusal}` when the root fails the ownership floor.
  """
  @spec check(String.t() | nil) :: check_result() | {:error, :unresolvable}
  @spec check(String.t() | nil, [option()]) :: check_result() | {:error, :unresolvable}
  def check(root, opts \\ [])
  def check(nil, _opts), do: {:error, :unresolvable}

  def check(root, opts) when is_binary(root) and is_list(opts) do
    with {:ok, inspection} <- Sources.inspect_trust(root, trust_opts(opts)) do
      classify_inspection(inspection, opts)
    end
  end

  @doc """
  Returns true only when `root` passes ownership rules, supplies project content, and matches the user's stored consent hash.
  """
  @spec trusted?(String.t() | nil) :: boolean()
  @spec trusted?(String.t() | nil, [option()]) :: boolean()
  def trusted?(root, opts \\ [])
  def trusted?(nil, _opts), do: false

  def trusted?(root, opts) when is_binary(root) and is_list(opts) do
    match?({:ok, :trusted, _inspection}, check(root, opts))
  end

  @doc """
  Records explicit trust for `root` at its current canonical root and content digest.

  When `:expected_digest` is given, refuses with `{:error, {:stale_digest, canonical, digest}}` if the project changed on disk since the caller inspected it. Refuses with `{:error, {:too_many_entries, root, limit}}` if any code tree exceeded the inspection entry limit.
  """
  @spec trust!(String.t()) :: {:ok, String.t(), String.t()} | {:error, trust_error()}
  @spec trust!(String.t(), [option()]) :: {:ok, String.t(), String.t()} | {:error, trust_error()}
  def trust!(root, opts \\ []) when is_binary(root) and is_list(opts) do
    expected_digest = Keyword.get(opts, :expected_digest)

    with {:ok, %{sources: %{root: canonical}, digest: digest, items: items}} <-
           Sources.inspect_trust(root, trust_opts(opts)),
         :ok <- check_no_truncation(items),
         :ok <- check_expected_digest(canonical, digest, expected_digest),
         :ok <- write_trust_record(store_path(opts), canonical, digest) do
      maybe_broadcast(opts, %{root: canonical, status: :trusted, digest: digest})
      {:ok, canonical, digest}
    end
  end

  @spec check_no_truncation([Sources.trust_item()]) ::
          :ok | {:error, {:too_many_entries, String.t(), pos_integer()}}
  defp check_no_truncation(items) do
    case Enum.find_value(items, fn
           %{refused: {:too_many_entries, _root, _limit} = reason} -> reason
           _other -> nil
         end) do
      nil -> :ok
      reason -> {:error, reason}
    end
  end

  @spec check_expected_digest(String.t(), String.t(), String.t() | nil) ::
          :ok | {:error, {:stale_digest, String.t(), String.t()}}
  defp check_expected_digest(_canonical, _digest, nil), do: :ok
  defp check_expected_digest(_canonical, digest, digest), do: :ok

  defp check_expected_digest(canonical, digest, _different),
    do: {:error, {:stale_digest, canonical, digest}}

  @spec write_trust_record(String.t(), String.t(), String.t()) ::
          :ok | {:error, {:store_error, term()}}
  defp write_trust_record(store_path, canonical, digest) do
    trusted_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case update_store(store_path, fn projects ->
           Map.put(projects, canonical, %{"hash" => digest, "trusted_at" => trusted_at})
         end) do
      :ok -> :ok
      {:error, reason} -> {:error, {:store_error, reason}}
    end
  end

  @doc """
  Revokes stored trust for `root`. Returns `:ok` even if `root` was not trusted or no longer exists.
  """
  @spec untrust!(String.t()) :: :ok | {:error, term()}
  @spec untrust!(String.t(), [option()]) :: :ok | {:error, term()}
  def untrust!(root, opts \\ []) when is_binary(root) and is_list(opts) do
    store_path = store_path(opts)
    expanded = Path.expand(root)

    canonical =
      case Root.canonical_path(root) do
        {:ok, path} -> path
        {:error, _reason} -> expanded
      end

    with :ok <-
           update_store(store_path, fn projects ->
             projects
             |> Map.delete(canonical)
             |> Map.delete(expanded)
           end) do
      maybe_broadcast(opts, %{root: canonical, status: :untrusted})
      :ok
    end
  end

  @doc """
  Updates the stored trust digest for `root` only if `root` is already trusted.

  Used when Minga itself updates `.minga/permissions.local.toml` in an already-trusted project after the user chooses "Always for this project".
  """
  @spec refresh_if_trusted(String.t()) :: :ok | {:error, term()}
  @spec refresh_if_trusted(String.t(), [option()]) :: :ok | {:error, term()}
  def refresh_if_trusted(root, opts \\ []) when is_binary(root) and is_list(opts) do
    case Sources.inspect_trust(root, trust_opts(opts)) do
      {:ok, %{sources: %{root: canonical}, digest: digest}} ->
        refresh_canonical_entry(store_path(opts), canonical, digest)

      {:error, _refused} ->
        :ok
    end
  end

  @doc """
  Resolves whether `project_root` is trusted from caller `opts`.

  Supports an explicit boolean `:trusted?` override (used by isolated unit tests) or falls back to checking `Consent.trusted?/2` with `:consent_store` mapped to `:store_path`.
  """
  @spec trusted_from_opts?(String.t(), keyword()) :: boolean()
  def trusted_from_opts?(project_root, opts) when is_binary(project_root) and is_list(opts) do
    case Keyword.fetch(opts, :trusted?) do
      {:ok, trusted?} when is_boolean(trusted?) -> trusted?
      :error -> trusted?(project_root, opts_from_caller(opts))
    end
  end

  @doc "Extracts `Minga.Project.Consent` options from caller options carrying `:consent_store`."
  @spec opts_from_caller(keyword()) :: [option()]
  def opts_from_caller(opts) when is_list(opts) do
    opts =
      case Keyword.fetch(opts, :consent_store) do
        {:ok, path} when is_binary(path) -> Keyword.put_new(opts, :store_path, path)
        _other -> opts
      end

    Keyword.drop(opts, [:trusted?, :consent_store])
  end

  @spec refresh_canonical_entry(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  defp refresh_canonical_entry(store_path, canonical, digest) do
    update_store(store_path, fn projects ->
      update_trusted_hash(projects, canonical, digest)
    end)
  end

  @spec update_trusted_hash(map(), String.t(), String.t()) :: map()
  defp update_trusted_hash(projects, canonical, digest) do
    case Map.fetch(projects, canonical) do
      {:ok, entry} when is_map(entry) ->
        Map.put(projects, canonical, Map.put(entry, "hash", digest))

      _not_trusted ->
        projects
    end
  end

  @doc "Lists all persisted trust records, sorted by canonical root."
  @spec list() :: [trust_record()]
  @spec list([option()]) :: [trust_record()]
  def list(opts \\ []) when is_list(opts) do
    opts
    |> store_path()
    |> read_store()
    |> Enum.map(fn {root, entry} ->
      %{
        root: root,
        hash: Map.get(entry, "hash", ""),
        trusted_at: Map.get(entry, "trusted_at", "")
      }
    end)
    |> Enum.sort_by(& &1.root)
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec classify_inspection(Sources.trust_inspection(), [option()]) :: check_result()
  defp classify_inspection(%{has_content?: false} = inspection, _opts),
    do: {:ok, :empty, inspection}

  defp classify_inspection(%{sources: %{root: canonical}, digest: digest} = inspection, opts) do
    projects = opts |> store_path() |> read_store()

    case Map.get(projects, canonical) do
      %{"hash" => ^digest} -> {:ok, :trusted, inspection}
      %{"hash" => _different} -> {:untrusted, :changed, inspection}
      _absent -> {:untrusted, :never_trusted, inspection}
    end
  end

  @spec store_path([option()]) :: String.t()
  defp store_path(opts) do
    opts
    |> Keyword.get_lazy(:store_path, &default_store_path/0)
    |> Path.expand()
  end

  @spec trust_opts([option()]) :: [Trust.option()]
  defp trust_opts(opts), do: Keyword.drop(opts, [:store_path, :broadcast?, :expected_digest])

  @spec default_store?([option()]) :: boolean()
  defp default_store?(opts), do: not Keyword.has_key?(opts, :store_path)

  @spec maybe_broadcast([option()], map()) :: :ok
  defp maybe_broadcast(opts, payload) do
    should_broadcast? = Keyword.get_lazy(opts, :broadcast?, fn -> default_store?(opts) end)

    if should_broadcast? and Process.whereis(Minga.Events) != nil do
      Minga.Events.broadcast(:project_trust_changed, payload)
    end

    :ok
  end

  @spec read_store(String.t()) :: %{String.t() => map()}
  defp read_store(path) do
    case File.read(path) do
      {:ok, bytes} -> decode_store(bytes, path)
      {:error, :enoent} -> %{}
      {:error, reason} -> warn_corrupt_store(path, reason)
    end
  end

  @spec decode_store(binary(), String.t()) :: %{String.t() => map()}
  defp decode_store(bytes, path) do
    case JSON.decode(bytes) do
      {:ok, %{"version" => @store_version, "projects" => projects}} when is_map(projects) ->
        Map.filter(projects, fn {k, v} ->
          is_binary(k) and is_map(v) and is_binary(Map.get(v, "hash"))
        end)

      {:ok, _other} ->
        warn_corrupt_store(path, :unexpected_schema)

      {:error, reason} ->
        warn_corrupt_store(path, reason)
    end
  end

  @spec warn_corrupt_store(String.t(), term()) :: %{}
  defp warn_corrupt_store(path, reason) do
    Log.warning(:config, "Could not read project trust store #{path}: #{inspect(reason)}")
    %{}
  end

  @spec update_store(String.t(), (%{String.t() => map()} -> %{String.t() => map()})) ::
          :ok | {:error, term()}
  defp update_store(path, fun) do
    :global.trans({__MODULE__, path}, fn ->
      current = read_store(path)
      updated = fun.(current)
      write_store(path, updated)
    end)
  end

  @spec write_store(String.t(), %{String.t() => map()}) :: :ok | {:error, term()}
  defp write_store(path, projects) do
    dir = Path.dirname(path)
    existed? = File.dir?(dir)

    with :ok <- File.mkdir_p(dir) do
      if not existed?, do: _ = File.chmod(dir, 0o700)

      payload =
        JSON.encode!(%{
          "version" => @store_version,
          "projects" => projects
        })

      temp = path <> ".#{System.unique_integer([:positive])}.tmp"

      with :ok <- File.write(temp, payload, [:exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.rename(temp, path) do
        :ok
      else
        {:error, reason} ->
          _ = File.rm(temp)
          {:error, reason}
      end
    end
  end
end
