defmodule MingaAgent.OAuth.Store do
  @moduledoc """
  Coordinates Minga's OAuth file operations within one BEAM node.

  ReqLLM still performs token refresh. Hold the same guard for its entire read, refresh and publish operation as for local install and revoke. Local writes fail promptly if a refresh is in flight, so the editor or Session does not wait on provider I/O.
  """

  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.PrivateStore

  @max_symlink_depth 40

  @doc "Installs provider entries atomically without changing other providers."
  @spec install(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def install(path, entries, opts) do
    file_system = Keyword.get(opts, :file_system, SystemFileSystem)

    with {:ok, target} <- file_target(path),
         :ok <- file_system.mkdir_p(Path.dirname(target), opts) do
      install_for_fs(target, entries, file_system, opts)
    end
  end

  @spec install_for_fs(String.t(), map(), module(), keyword()) :: :ok | {:error, term()}
  defp install_for_fs(target, entries, SystemFileSystem, _opts),
    do: install_private(target, entries)

  defp install_for_fs(target, entries, file_system, opts) do
    with_directory_lock(target, 0, fn -> install_entries(target, entries, file_system, opts) end)
  end

  @spec install_private(String.t(), map()) :: :ok | {:error, term()}
  defp install_private(target, entries) do
    result =
      PrivateStore.update(
        target,
        :nonblock,
        fn current ->
          with {:ok, existing} <- decode_current(current) do
            {:write, IO.iodata_to_binary(:json.format(Map.merge(existing, entries)))}
          end
        end,
        timeout: :infinity
      )

    case result do
      :ok -> :ok
      {:error, :ebusy} -> {:error, :oauth_file_busy}
      {:error, _reason} = error -> error
    end
  end

  @spec install_entries(String.t(), map(), module(), keyword()) :: :ok | {:error, term()}
  defp install_entries(target, entries, file_system, opts) do
    with {:ok, existing} <- read(target) do
      replace(target, Map.merge(existing, entries), file_system, opts)
    end
  end

  @doc "Removes a provider entry if present, without creating a missing file."
  @spec remove(String.t(), String.t()) :: :ok | {:error, term()}
  def remove(path, provider) do
    with {:ok, target} <- file_target(path),
         {:ok, _file} <- File.stat(target) do
      remove_private(target, provider)
    else
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @spec remove_private(String.t(), String.t()) :: :ok | {:error, term()}
  defp remove_private(target, provider) do
    result =
      PrivateStore.update(target, :nonblock, &decide_remove_provider(&1, provider),
        timeout: :infinity
      )

    case result do
      :ok -> :ok
      {:ok, :ok} -> :ok
      {:error, :ebusy} -> {:error, :oauth_file_busy}
      {:error, _reason} = error -> error
    end
  end

  @spec decide_remove_provider(binary() | :missing, String.t()) ::
          {:write, binary()} | {:noop, :ok} | {:error, :invalid_oauth_file}
  defp decide_remove_provider(:missing, _provider), do: {:noop, :ok}

  defp decide_remove_provider(contents, provider) do
    with {:ok, existing} <- decode_current(contents) do
      case Map.delete(existing, provider) do
        ^existing -> {:noop, :ok}
        updated -> {:write, IO.iodata_to_binary(:json.format(updated))}
      end
    end
  end

  @doc "Resolves through ReqLLM without permitting a concurrent Minga write."
  @spec resolve(String.t(), keyword()) ::
          {:ok, ReqLLM.OAuth.resolved_credential()} | {:error, term()}
  def resolve(path, opts \\ []) do
    configured = Path.absname(path)

    with {:ok, target} <- file_target(configured),
         {:ok, provider_mod} <- ReqLLM.provider(:openai_codex) do
      resolve_read_first(configured, target, provider_mod, opts)
    end
  end

  @spec resolve_read_first(String.t(), String.t(), module(), keyword()) ::
          {:ok, ReqLLM.OAuth.resolved_credential()} | {:error, term()}
  defp resolve_read_first(configured, target, provider_mod, opts) do
    case read_unexpired_credential(configured, target, provider_mod) do
      {:ok, credential} ->
        {:ok, credential}

      :needs_refresh ->
        refresh_under_private_store(configured, target, provider_mod, opts)

      {:error, _reason} ->
        {:error, :oauth_resolution_failed}
    end
  end

  @spec read_unexpired_credential(String.t(), String.t(), module()) ::
          {:ok, ReqLLM.OAuth.resolved_credential()} | :needs_refresh | {:error, term()}
  defp read_unexpired_credential(configured, target, provider_mod) do
    with {:ok, bytes} <- File.read(target),
         {:ok, payload} <- decode(bytes),
         {:ok, provider_key, normalized} <- extract_codex_entry(payload, provider_mod) do
      if needs_refresh?(normalized) do
        :needs_refresh
      else
        {:ok,
         build_resolved_credential(
           configured,
           provider_mod,
           provider_key,
           normalized,
           :oauth_file
         )}
      end
    end
  end

  @spec refresh_under_private_store(String.t(), String.t(), module(), keyword()) ::
          {:ok, ReqLLM.OAuth.resolved_credential()} | {:error, term()}
  defp refresh_under_private_store(configured, target, provider_mod, opts) do
    result =
      PrivateStore.update(
        target,
        :block,
        fn current ->
          decide_refresh_oauth(current, configured, provider_mod, opts)
        end,
        timeout: :infinity
      )

    case result do
      {:ok, {:ok, credential}} -> {:ok, credential}
      {:ok, credential} when is_map(credential) -> {:ok, credential}
      {:error, _reason} -> {:error, :oauth_resolution_failed}
    end
  end

  @spec decide_refresh_oauth(binary() | :missing, String.t(), module(), keyword()) ::
          {:write, binary(), ReqLLM.OAuth.resolved_credential()}
          | {:noop, {:ok, ReqLLM.OAuth.resolved_credential()}}
          | {:error, term()}
  defp decide_refresh_oauth(:missing, _configured, _provider_mod, _opts),
    do: {:error, :enoent}

  defp decide_refresh_oauth(bytes, configured, provider_mod, opts) when is_binary(bytes) do
    with {:ok, payload} <- decode(bytes),
         {:ok, provider_key, normalized} <- extract_codex_entry(payload, provider_mod) do
      if needs_refresh?(normalized) do
        perform_oauth_refresh(payload, provider_key, normalized, configured, provider_mod, opts)
      else
        {:noop,
         {:ok,
          build_resolved_credential(
            configured,
            provider_mod,
            provider_key,
            normalized,
            :oauth_file
          )}}
      end
    end
  end

  @spec perform_oauth_refresh(map(), String.t(), map(), String.t(), module(), keyword()) ::
          {:write, binary(), ReqLLM.OAuth.resolved_credential()} | {:error, term()}
  defp perform_oauth_refresh(payload, provider_key, normalized, configured, provider_mod, opts) do
    refresh_opts = oauth_refresh_opts(opts)

    if blank_token?(normalized.refresh) or
         not function_exported?(provider_mod, :refresh_oauth_credentials, 2) do
      {:error, :oauth_resolution_failed}
    else
      execute_oauth_refresh(
        payload,
        provider_key,
        normalized,
        configured,
        provider_mod,
        refresh_opts
      )
    end
  end

  @spec execute_oauth_refresh(map(), String.t(), map(), String.t(), module(), keyword()) ::
          {:write, binary(), ReqLLM.OAuth.resolved_credential()} | {:error, term()}
  defp execute_oauth_refresh(
         payload,
         provider_key,
         normalized,
         configured,
         provider_mod,
         refresh_opts
       ) do
    with {:ok, refreshed} <- provider_mod.refresh_oauth_credentials(normalized, refresh_opts),
         {:ok, next} <- normalize_entry(refreshed),
         false <- blank_token?(next.access) do
      entry =
        %{
          "type" => next.type,
          "access" => next.access,
          "refresh" => next.refresh,
          "expires" => next.expires,
          "accountId" => next.account_id
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      encoded = IO.iodata_to_binary(:json.format(Map.put(payload, provider_key, entry)))

      cred =
        build_resolved_credential(configured, provider_mod, provider_key, next, :oauth_refresh)

      {:write, encoded, cred}
    else
      _failed -> {:error, :oauth_resolution_failed}
    end
  end

  @spec extract_codex_entry(map(), module()) :: {:ok, String.t(), map()} | {:error, term()}
  defp extract_codex_entry(payload, provider_mod) do
    primary =
      if function_exported?(provider_mod, :oauth_provider_id, 0),
        do: provider_mod.oauth_provider_id(),
        else: "openai_codex"

    case Enum.find([primary, "openai_codex"], &Map.has_key?(payload, &1)) do
      nil ->
        {:error, :missing_oauth_entry}

      key ->
        with {:ok, normalized} <- normalize_entry(Map.fetch!(payload, key)) do
          {:ok, key, normalized}
        end
    end
  end

  @spec normalize_entry(term()) :: {:ok, map()} | {:error, :invalid_oauth_entry}
  defp normalize_entry(entry) when is_map(entry) do
    normalized_keys = normalize_map_keys(entry)
    access = fetch_string_field(normalized_keys, ["access", "access_token"])
    refresh = fetch_string_field(normalized_keys, ["refresh", "refresh_token"])
    account_id = fetch_string_field(normalized_keys, ["accountId", "account_id"])
    type = fetch_string_field(normalized_keys, ["type"]) || "oauth"
    expires = normalize_expiry(normalized_keys["expires"] || normalized_keys["expires_at"])

    if blank_token?(access) and blank_token?(refresh) do
      {:error, :invalid_oauth_entry}
    else
      {:ok,
       %{type: type, access: access, refresh: refresh, expires: expires, account_id: account_id}}
    end
  end

  defp normalize_entry(_other), do: {:error, :invalid_oauth_entry}

  @spec normalize_map_keys(map()) :: map()
  defp normalize_map_keys(map) do
    Map.new(map, fn
      {key, val} when is_atom(key) -> {Atom.to_string(key), val}
      pair -> pair
    end)
  end

  @spec fetch_string_field(map(), [String.t()]) :: String.t() | nil
  defp fetch_string_field(map, keys) do
    Enum.find_value(keys, fn key -> map |> Map.get(key) |> non_empty_string() end)
  end

  @spec non_empty_string(term()) :: String.t() | nil
  defp non_empty_string(bin) when is_binary(bin) do
    case String.trim(bin) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty_string(_other), do: nil

  @spec normalize_expiry(term()) :: integer() | nil
  defp normalize_expiry(val) when is_integer(val) and val > 0 and val < 10_000_000_000,
    do: val * 1000

  defp normalize_expiry(val) when is_integer(val) and val > 0, do: val

  defp normalize_expiry(val) when is_float(val) and val > 0,
    do: val |> round() |> normalize_expiry()

  defp normalize_expiry(val) when is_binary(val) do
    case Integer.parse(val) do
      {int, ""} when int > 0 -> normalize_expiry(int)
      _other -> nil
    end
  end

  defp normalize_expiry(_other), do: nil

  @spec needs_refresh?(map()) :: boolean()
  defp needs_refresh?(%{access: access, expires: expires}) do
    blank_token?(access) or
      (is_integer(expires) and System.system_time(:millisecond) >= expires)
  end

  @spec blank_token?(term()) :: boolean()
  defp blank_token?(val) when is_binary(val), do: String.trim(val) == ""
  defp blank_token?(_val), do: true

  @spec build_resolved_credential(
          String.t(),
          module(),
          String.t(),
          map(),
          :oauth_file | :oauth_refresh
        ) ::
          ReqLLM.OAuth.resolved_credential()
  defp build_resolved_credential(configured, provider_mod, provider_key, entry, source) do
    account_id =
      entry.account_id ||
        if function_exported?(provider_mod, :account_id_from_token, 1) and is_binary(entry.access) do
          provider_mod.account_id_from_token(entry.access)
        end

    %{
      token: entry.access,
      account_id: account_id,
      source: source,
      oauth_file: configured,
      provider_key: provider_key
    }
  end

  @spec oauth_refresh_opts(keyword()) :: keyword()
  defp oauth_refresh_opts(opts) do
    case Keyword.get(opts, :oauth_http_options) do
      nil -> []
      http_opts -> [oauth_http_options: http_opts]
    end
  end

  @spec with_directory_lock(String.t(), non_neg_integer() | :infinity, (-> result)) ::
          result | {:error, term()}
        when result: var
  defp with_directory_lock(path, retries, run) do
    # A directory identity is stable across replacement and also covers case-insensitive names and path aliases.
    case File.stat(Path.dirname(path)) do
      {:ok, %File.Stat{type: :directory} = directory} ->
        resource = {__MODULE__, directory.major_device, directory.minor_device, directory.inode}
        run_locked(resource, retries, run)

      {:ok, _not_directory} ->
        {:error, :enotdir}

      {:error, _reason} = error ->
        error
    end
  end

  @spec run_locked(tuple(), non_neg_integer() | :infinity, (-> result)) ::
          result | {:error, :oauth_file_busy}
        when result: var
  defp run_locked(resource, retries, run) do
    case :global.trans({resource, self()}, run, [node()], retries) do
      :aborted -> {:error, :oauth_file_busy}
      result -> result
    end
  end

  @spec decode_current(binary() | :missing) :: {:ok, map()} | {:error, :invalid_oauth_file}
  defp decode_current(:missing), do: {:ok, %{}}
  defp decode_current(""), do: {:ok, %{}}
  defp decode_current(contents) when is_binary(contents), do: decode(contents)

  @spec read(String.t()) :: {:ok, map()} | {:error, term()}
  defp read(path) do
    case File.read(path) do
      {:ok, ""} -> {:ok, %{}}
      {:ok, contents} -> decode(contents)
      {:error, :enoent} -> {:ok, %{}}
      {:error, _reason} = error -> error
    end
  end

  @spec decode(String.t()) :: {:ok, map()} | {:error, :invalid_oauth_file}
  defp decode(contents) do
    case JSON.decode(contents) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _invalid -> {:error, :invalid_oauth_file}
    end
  end

  @spec replace(String.t(), map(), module(), keyword()) :: :ok | {:error, term()}
  defp replace(target, entries, file_system, opts) do
    contents = IO.iodata_to_binary(:json.format(entries))
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    sibling = target <> ".minga-save-" <> suffix <> ".tmp"

    # The system file boundary restricts an exclusive sibling to 0600 before returning the handle.
    with {:ok, device} <- file_system.open_exclusive(sibling, opts) do
      prepared =
        with :ok <- file_system.write(device, contents, opts), do: file_system.flush(device, opts)

      closed = file_system.close(device, opts)

      case publish(sibling, target, prepared, closed, file_system, opts) do
        :ok ->
          :ok

        {:error, _reason} = error ->
          file_system.remove(sibling, opts)
          error
      end
    end
  end

  @spec publish(
          String.t(),
          String.t(),
          :ok | {:error, term()},
          :ok | {:error, term()},
          module(),
          keyword()
        ) ::
          :ok | {:error, term()}
  defp publish(sibling, target, :ok, :ok, file_system, opts),
    do: file_system.rename(sibling, target, opts)

  defp publish(_sibling, _target, {:error, _reason} = error, _closed, _file_system, _opts),
    do: error

  defp publish(_sibling, _target, :ok, {:error, _reason} = error, _file_system, _opts), do: error

  @spec file_target(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp file_target(path) do
    [anchor | parts] = Path.split(Path.absname(path))
    walk(parts, anchor, 0)
  end

  @spec walk([String.t()], String.t(), non_neg_integer()) :: {:ok, String.t()} | {:error, term()}
  defp walk([], current, _depth), do: {:ok, current}
  defp walk(["." | rest], current, depth), do: walk(rest, current, depth)
  defp walk([".." | rest], current, depth), do: walk(rest, Path.dirname(current), depth)

  defp walk([part | rest], current, depth) do
    candidate = Path.join(current, part)

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} -> follow(candidate, current, rest, depth)
      {:ok, %File.Stat{type: :directory}} -> walk(rest, candidate, depth)
      {:ok, %File.Stat{type: :regular}} when rest == [] -> {:ok, candidate}
      {:ok, %File.Stat{}} -> {:error, :invalid_oauth_path}
      {:error, :enoent} -> missing_target(candidate, rest)
      {:error, _reason} = error -> error
    end
  end

  @spec follow(String.t(), String.t(), [String.t()], non_neg_integer()) ::
          {:ok, String.t()} | {:error, term()}
  defp follow(_candidate, _current, _rest, @max_symlink_depth), do: {:error, :eloop}

  defp follow(candidate, current, rest, depth) do
    with {:ok, link} <- File.read_link(candidate) do
      case Path.split(link) do
        ["/" | parts] -> walk(parts ++ rest, "/", depth + 1)
        parts -> walk(parts ++ rest, current, depth + 1)
      end
    end
  end

  @spec missing_target(String.t(), [String.t()]) :: {:ok, String.t()} | {:error, :enoent}
  defp missing_target(current, rest) do
    if ".." in rest, do: {:error, :enoent}, else: {:ok, Path.join([current | rest])}
  end
end
