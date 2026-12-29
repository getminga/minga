defmodule Minga.Remote.ControlEndpoint do
  @moduledoc false

  alias Exqlite.Sqlite3

  @default_dir "minga-control"
  @default_file "control.node"

  @doc "Returns the local control endpoint path used by detached CLI commands."
  @spec path() :: String.t()
  def path do
    Application.get_env(:minga, :local_control_endpoint_path, default_path())
  end

  @doc "Publishes the current distributed node as the local control endpoint."
  @spec publish_current_node() :: :ok | {:error, term()}
  def publish_current_node do
    if Node.alive?() do
      publish(path())
    else
      {:error, :distribution_not_started}
    end
  end

  defp publish(file) do
    with :ok <- ensure_endpoint_dir(Path.dirname(file)) do
      with_endpoint_lock(file, fn -> publish_locked(file) end)
    end
  end

  defp publish_locked(file) do
    publisher = :crypto.strong_rand_bytes(16) |> Base.encode16()
    record = "#{node()}\n#{publisher}\n"

    with :ok <- write_endpoint_file(file, record) do
      :persistent_term.put(__MODULE__, {file, record})
    end
  end

  @doc "Reads the published local control endpoint node, if any."
  @spec read_node() :: {:ok, node()} | {:error, :not_found | term()}
  def read_node do
    with :ok <- validate_regular_user_file(path()),
         {:ok, contents} <- File.read(path()) do
      case String.split(String.trim(contents), "\n") do
        [name, publisher] when byte_size(publisher) == 32 -> parse_node(name)
        [name] -> parse_node(name)
        _ -> {:error, :invalid_node_name}
      end
    else
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Deletes the endpoint only when this VM published it."
  @spec clear_current_node() :: :ok
  def clear_current_node do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        :ok

      {file, owner} ->
        :persistent_term.erase(__MODULE__)

        _ = with_endpoint_lock(file, fn -> clear_locked(file, owner) end)
        :ok
    end
  end

  defp clear_locked(file, owner) do
    if file == path() and File.read(file) == {:ok, owner}, do: File.rm(file)
  end

  # SQLite's OS file lock is released even if a publisher dies. Never unlink the
  # lock file: concurrent VMs must contend on the same inode through rename/rm.
  defp with_endpoint_lock(file, action) do
    with {:ok, db} <- Sqlite3.open(file <> ".lock") do
      try do
        with :ok <- Sqlite3.set_busy_timeout(db, 5_000),
             :ok <- Sqlite3.execute(db, "BEGIN EXCLUSIVE") do
          action.()
        end
      after
        Sqlite3.close(db)
      end
    end
  end

  @spec ensure_endpoint_dir(String.t()) :: :ok | {:error, term()}
  defp ensure_endpoint_dir(dir) do
    case File.mkdir_p(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, reason} -> {:error, reason}
    end
  end

  @spec write_endpoint_file(String.t(), String.t()) :: :ok | {:error, term()}
  defp write_endpoint_file(file, contents) do
    tmp = "#{file}.#{System.pid()}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.write(tmp, contents),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      {:error, _reason} = error ->
        File.rm(tmp)
        error
    end
  end

  @spec validate_regular_user_file(String.t()) :: :ok | {:error, term()}
  defp validate_regular_user_file(file) do
    case File.lstat(file) do
      {:ok, %{type: :regular, uid: uid}} -> validate_file_owner(uid, current_uid())
      {:ok, %{type: type}} -> {:error, {:invalid_endpoint_file_type, type}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec validate_file_owner(non_neg_integer(), non_neg_integer() | nil) :: :ok | {:error, term()}
  defp validate_file_owner(_uid, nil), do: :ok
  defp validate_file_owner(uid, uid), do: :ok
  defp validate_file_owner(uid, expected), do: {:error, {:invalid_endpoint_owner, uid, expected}}

  @spec current_uid() :: non_neg_integer() | nil
  defp current_uid do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> uid |> String.trim() |> String.to_integer()
      _other -> nil
    end
  rescue
    _error -> nil
  end

  @spec parse_node(String.t()) :: {:ok, node()} | {:error, :invalid_node_name}
  defp parse_node(""), do: {:error, :invalid_node_name}

  defp parse_node(node_name) when is_binary(node_name) do
    if valid_node_name?(node_name) do
      {:ok, :erlang.binary_to_atom(node_name, :utf8)}
    else
      {:error, :invalid_node_name}
    end
  end

  @spec valid_node_name?(String.t()) :: boolean()
  defp valid_node_name?(node_name) when is_binary(node_name) do
    byte_size(node_name) <= 255 and Regex.match?(~r/^[A-Za-z0-9_.@-]+$/, node_name)
  end

  @spec default_path() :: String.t()
  defp default_path do
    base_dir =
      System.get_env("XDG_RUNTIME_DIR") ||
        Path.join(System.tmp_dir!(), "#{@default_dir}-#{endpoint_owner_suffix()}")

    Path.join(base_dir, @default_file)
  end

  @spec endpoint_owner_suffix() :: String.t()
  defp endpoint_owner_suffix do
    System.get_env("UID") || System.get_env("USER") || "unknown"
  end
end
