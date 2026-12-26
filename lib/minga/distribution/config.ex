defmodule Minga.Distribution.Config do
  @moduledoc """
  Loads configured remote Minga servers for Erlang distribution.

  The config file is an Elixir term stored at `$XDG_CONFIG_HOME/minga/servers.exs`
  (default: `~/.config/minga/servers.exs`):

      [
        %{name: "home-server", node: :"minga_server@nas.tailnet.ts.net", cookie: :"replace-with-32-plus-random-characters"}
      ]
  """

  @type server_entry :: %{
          name: String.t(),
          node: node(),
          cookie: atom()
        }

  @doc "Loads server entries from the default config path."
  @spec load() :: [server_entry()]
  def load, do: load(default_path())

  @doc "Loads server entries from `path`, returning an empty list when missing or malformed."
  @spec load(String.t()) :: [server_entry()]
  def load(path) when is_binary(path) do
    if File.exists?(path) do
      path
      |> eval_config_file()
      |> normalize_config(path)
    else
      []
    end
  end

  @doc "Atomically inserts or updates a host entry in the default `servers.exs` with mode `0600` without clobbering existing hosts."
  @spec upsert(server_entry()) :: :ok | {:error, term()}
  def upsert(entry), do: upsert(default_path(), entry)

  @doc "Atomically inserts or updates a host entry in `path` with mode `0600` without clobbering existing hosts."
  @spec upsert(String.t(), server_entry()) :: :ok | {:error, term()}
  def upsert(path, entry) when is_binary(path) do
    with {:ok, normalized_entry} <- validate_single_entry(entry) do
      lock_id = {{__MODULE__, :upsert, Path.expand(path)}, self()}

      # shortcut: :global.trans serializes read-modify-write within one BEAM node; cross-OS-process locking is out of scope for onboarding
      :global.trans(lock_id, fn -> upsert_locked(path, normalized_entry) end)
    end
  end

  @spec upsert_locked(String.t(), server_entry()) :: :ok | {:error, term()}
  defp upsert_locked(path, normalized_entry) do
    with {:ok, existing} <- load_strict(path) do
      updated = upsert_entry(existing, normalized_entry)
      write_atomic_private(path, format_entries(updated))
    end
  end

  @spec load_strict(String.t()) :: {:ok, [server_entry()]} | {:error, term()}
  defp load_strict(path) do
    if File.exists?(path) do
      with {:ok, term} <- eval_config_file(path) do
        validate_entries_strict(term)
      end
    else
      {:ok, []}
    end
  end

  @spec validate_entries_strict(term()) :: {:ok, [server_entry()]} | {:error, term()}
  defp validate_entries_strict(entries) when is_list(entries) do
    case Enum.reduce_while(entries, {:ok, []}, &validate_entry/2) do
      {:ok, valid} -> {:ok, Enum.reverse(valid)}
      {:error, message} -> {:error, {:malformed_config, message}}
    end
  end

  defp validate_entries_strict(_other),
    do: {:error, {:malformed_config, "expected a list of server maps"}}

  @spec validate_single_entry(term()) :: {:ok, server_entry()} | {:error, term()}
  defp validate_single_entry(%{name: name, node: node, cookie: cookie} = entry)
       when is_binary(name) and name != "" and is_atom(node) and is_atom(cookie) do
    case validate_entry(entry, {:ok, []}) do
      {:cont, {:ok, [normalized]}} -> {:ok, normalized}
      {:halt, {:error, message}} -> {:error, {:invalid_server_entry, message}}
    end
  end

  defp validate_single_entry(entry) do
    {:error, {:invalid_server_entry, inspect(redact_cookie(entry))}}
  end

  @spec upsert_entry([server_entry()], server_entry()) :: [server_entry()]
  defp upsert_entry(entries, %{name: name} = entry) do
    if Enum.any?(entries, &(&1.name == name)) do
      Enum.map(entries, fn
        %{name: ^name} -> entry
        other -> other
      end)
    else
      Enum.reverse([entry | Enum.reverse(entries)])
    end
  end

  @spec format_entries([server_entry()]) :: String.t()
  defp format_entries(entries) do
    body =
      Enum.map_join(entries, ",\n", fn %{name: name, node: node, cookie: cookie} ->
        "  %{name: #{inspect(name)}, node: #{inspect(node)}, cookie: #{inspect(cookie)}}"
      end)

    "[\n#{body}\n]\n"
  end

  @spec write_atomic_private(String.t(), String.t()) :: :ok | {:error, term()}
  defp write_atomic_private(path, content) do
    dir = Path.dirname(path)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp, ""),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  @spec eval_config_file(String.t()) :: {:ok, term()} | {:error, term()}
  defp eval_config_file(path) do
    {term, _binding} = Code.eval_file(path)
    {:ok, term}
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec normalize_config({:ok, term()} | {:error, term()}, String.t()) :: [server_entry()]
  defp normalize_config({:ok, entries}, path) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, &validate_entry/2)
    |> validated_entries(path)
  end

  defp normalize_config({:ok, _entries}, path) do
    warn_malformed(path, "expected a list of server maps")
    []
  end

  defp normalize_config({:error, reason}, path) do
    warn_malformed(path, inspect(reason))
    []
  end

  @spec validate_entry(term(), {:ok, [server_entry()]}) ::
          {:cont, {:ok, [server_entry()]}} | {:halt, {:error, String.t()}}
  defp validate_entry(%{name: name, node: node, cookie: cookie}, {:ok, entries})
       when is_binary(name) and is_atom(node) and is_atom(cookie) do
    if strong_cookie?(cookie) do
      normalized = %{name: name, node: node, cookie: cookie}
      {:cont, {:ok, [normalized | entries]}}
    else
      {:halt,
       {:error,
        "invalid server entry: cookie must be at least 32 bytes and contain only letters, numbers, dot, underscore, at, or hyphen"}}
    end
  end

  defp validate_entry(entry, {:ok, _entries}) do
    {:halt, {:error, "invalid server entry: #{inspect(redact_cookie(entry))}"}}
  end

  @spec validated_entries({:ok, [server_entry()]} | {:error, String.t()}, String.t()) :: [
          server_entry()
        ]
  defp validated_entries({:ok, entries}, _path), do: Enum.reverse(entries)

  defp validated_entries({:error, message}, path) do
    warn_malformed(path, message)
    []
  end

  @spec strong_cookie?(atom()) :: boolean()
  defp strong_cookie?(cookie) do
    cookie
    |> Atom.to_string()
    |> Minga.Distribution.Cookie.valid?()
  end

  @spec redact_cookie(term()) :: term()
  defp redact_cookie(entry) when is_map(entry) do
    entry
    |> Map.replace(:cookie, :redacted)
    |> Map.replace("cookie", "redacted")
  end

  defp redact_cookie(entry), do: entry

  @spec default_path() :: String.t()
  defp default_path, do: Path.join(Minga.UserPaths.config_dir!(), "servers.exs")

  @spec warn_malformed(String.t(), String.t()) :: :ok
  defp warn_malformed(path, reason) do
    Minga.Log.warning(:distribution, "Ignoring malformed server config #{path}: #{reason}")
  end
end
