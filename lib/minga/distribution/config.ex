defmodule Minga.Distribution.Config do
  @moduledoc """
  Loads configured remote Minga servers for Erlang distribution.

  The config file is an Elixir term stored at `$XDG_CONFIG_HOME/minga/servers.exs`
  (default: `~/.config/minga/servers.exs`):

      [
        %{name: "home-server", node: :"minga_server@nas.tailnet.ts.net", cookie: :"replace-with-32-plus-random-characters"}
      ]
  """

  alias Exqlite.Sqlite3

  @type source :: :default | :memory | String.t()

  @type server_entry :: %{
          name: String.t(),
          node: node(),
          cookie: atom()
        }

  @type error :: :safe_mode | {:unreadable_config, File.posix()} | {:malformed_config, String.t()}
  @invalid {:error,
            {:malformed_config,
             "Use a literal list of name, node and cookie maps. Move old code aside and run minga remote setup again."}}

  @spec load() :: {:ok, [server_entry()]} | {:error, error()}
  def load, do: load(default_path())

  @spec load(String.t()) :: {:ok, [server_entry()]} | {:error, error()}
  def load(path) when is_binary(path) do
    if Minga.SafeMode.active?() do
      {:error, :safe_mode}
    else
      # The ordinary file server also handles local saves and code loading.
      # Even a supervised task must not monopolize it while reading this file.
      case :file.read_file(path, [:raw]) do
        {:ok, source} -> parse(source)
        {:error, :enoent} -> {:ok, []}
        {:error, reason} -> {:error, {:unreadable_config, reason}}
      end
    end
  end

  @spec message(error()) :: String.t()
  def message(:safe_mode), do: "Remote hosts are disabled in safe mode."

  def message({:unreadable_config, _}),
    do: "Cannot read servers.exs. Check the file and its permissions."

  def message({:malformed_config, detail}), do: "Invalid servers.exs. " <> detail

  # Only the writer's literals are data. Do not intern identifiers from arbitrary
  # syntax, evaluate quoted forms, or include parser diagnostics (secrets) in errors.
  @spec parse(binary()) :: {:ok, [server_entry()]} | {:error, error()}
  defp parse(source) do
    opts = [
      static_atoms_encoder: fn value, _ -> {:ok, {:literal, value}} end,
      emit_warnings: false
    ]

    case Code.string_to_quoted(source, opts) do
      {:ok, entries} when is_list(entries) -> decode(entries, [], %{})
      _ -> @invalid
    end
  end

  @spec decode(list(), [server_entry()], %{String.t() => true}) ::
          {:ok, [server_entry()]} | {:error, error()}
  defp decode([], acc, _names), do: {:ok, Enum.reverse(acc)}

  defp decode([{:%{}, _, [_, _, _] = fields} | rest], acc, names) do
    case Enum.filter(fields, &match?({{:literal, _}, _}, &1)) |> Map.new() do
      %{
        {:literal, "name"} => name,
        {:literal, "node"} => {:literal, node},
        {:literal, "cookie"} => {:literal, cookie}
      } ->
        if valid?(name, node, cookie) and not Map.has_key?(names, name) do
          entry = %{
            name: name,
            node: :erlang.binary_to_atom(node, :utf8),
            cookie: :erlang.binary_to_atom(cookie, :utf8)
          }

          decode(rest, [entry | acc], Map.put(names, name, true))
        else
          @invalid
        end

      _ ->
        @invalid
    end
  end

  defp decode(_, _, _), do: @invalid

  @spec valid?(term(), term(), term()) :: boolean()
  defp valid?(name, node, cookie) do
    is_binary(name) and String.valid?(name) and String.trim(name) != "" and
      is_binary(node) and byte_size(node) <= 255 and Regex.match?(~r/\A[\w.-]+@[\w.:-]+\z/, node) and
      is_binary(cookie) and byte_size(cookie) <= 255 and Minga.Distribution.Cookie.valid?(cookie)
  end

  @doc "Atomically inserts or updates a host entry in the default `servers.exs` with mode `0600` without clobbering existing hosts."
  @spec upsert(server_entry()) :: :ok | {:error, term()}
  def upsert(entry), do: upsert(default_path(), entry)

  @doc "Atomically inserts or updates a host entry in `path` with mode `0600` without clobbering existing hosts."
  @spec upsert(String.t(), server_entry()) :: :ok | {:error, term()}
  def upsert(path, entry) when is_binary(path), do: update(path, entry, fn _ -> :ok end)

  @doc "Commits an upgrade only if its original endpoint and consent are still current under the writer fence."
  @spec replace(String.t() | nil, server_entry() | nil, server_entry(), (-> :ok | {:error, term()})) ::
          :ok | {:error, term()}
  def replace(path, expected, entry, consent) do
    update(path || default_path(), entry, fn entries ->
      if Enum.find(entries, &(&1.name == entry.name)) == expected,
        do: consent.(),
        else: {:error, :not_authorized}
    end)
  end

  defp update(path, entry, check) do
    with {:ok, normalized_entry} <- validate_single_entry(entry),
         false <- Minga.SafeMode.active?(),
         :ok <- File.mkdir_p(Path.dirname(path)) do
      with_registry_lock(path, fn _ -> upsert_locked(path, normalized_entry, check) end)
    else
      true -> {:error, :safe_mode}
      error -> error
    end
  end

  defp upsert_locked(path, normalized_entry, check) do
    with {:ok, existing} <- load(path),
         :ok <- check.(existing) do
      updated = upsert_entry(existing, normalized_entry)
      write_atomic_private(path, format_entries(updated))
    end
  end

  @doc """
  Orders final authorization against supported writes, including from other VMs.
  Only explicit workers and writers enter this fence. Ordinary reads never need
  write permission. The sibling is stable across rename and stores no host data.
  """
  @spec with_registry_lock(source(), (term() -> result)) :: result | {:error, :registry_busy}
        when result: var
  def with_registry_lock(:memory, action), do: action.(nil)
  def with_registry_lock(:default, action), do: with_registry_lock(default_path(), action)

  def with_registry_lock(path, action) when is_binary(path) do
    case Sqlite3.open(path <> ".lock") do
      {:ok, db} ->
        try do
          with :ok <- Sqlite3.set_busy_timeout(db, 3_000),
               :ok <- Sqlite3.execute(db, "BEGIN EXCLUSIVE") do
            action.(db)
          else
            _ -> {:error, :registry_busy}
          end
        after
          Sqlite3.close(db)
        end

      {:error, _} ->
        {:error, :registry_busy}
    end
  end

  @spec validate_single_entry(term()) :: {:ok, server_entry()} | {:error, term()}
  defp validate_single_entry(%{name: name, node: node, cookie: cookie} = entry)
       when is_atom(node) and is_atom(cookie) do
    if valid?(name, Atom.to_string(node), Atom.to_string(cookie)),
      do: {:ok, entry},
      else: {:error, :invalid_server_entry}
  end

  defp validate_single_entry(_), do: {:error, :invalid_server_entry}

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
    tmp = "#{path}.#{System.pid()}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.write(tmp, ""),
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

  @spec default_path() :: String.t()
  defp default_path, do: Path.join(Minga.UserPaths.config_dir!(), "servers.exs")
end
