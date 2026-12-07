defmodule MingaAgent.Tools.SandboxTemp do
  @moduledoc """
  The per-user temporary directory a sandboxed command may write, and the check that it is really ours.

  The sandbox makes this one directory writable and points `TMPDIR` at it. It sits in a shared location (`/tmp` unless `$XDG_RUNTIME_DIR` is set), so another user could create it first, or leave a symlink in its place, and have a command write into a directory they control. `ensure/2` therefore creates it with `mkdir` (never `mkdir -p`), looks at it without following symlinks, and accepts only a real directory owned by this user with mode 0700. Anything else is refused, not repaired.
  """

  alias MingaAgent.Tools.SandboxPolicy

  @doc "The temporary directory path for the user whose home directory is `home` (only used to find a user id when none can be read)."
  @spec path(String.t() | nil, String.t() | nil) :: String.t()
  def path(home, runtime_dir \\ System.get_env("XDG_RUNTIME_DIR")) do
    case runtime_dir do
      dir when is_binary(dir) and dir != "" ->
        if Path.type(dir) == :absolute and File.dir?(dir),
          do: Path.join(SandboxPolicy.canonical_path(dir), "minga-agent"),
          else: system_path(home)

      _unset ->
        system_path(home)
    end
  end

  @spec system_path(String.t() | nil) :: String.t()
  defp system_path(home) do
    Path.join(SandboxPolicy.canonical_path(System.tmp_dir!()), "minga-agent-#{uid(home) || 0}")
  end

  @doc "Creates every path in `paths` (when missing) and checks each one. Returns the first problem."
  @spec ensure_all([String.t()], String.t() | nil) ::
          :ok | {:error, {:temp_dir, String.t(), term()}}
  def ensure_all(paths, home \\ nil) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      case ensure(path, home) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:temp_dir, path, reason}}}
      end
    end)
  end

  @doc "Creates `path` with mode 0700 when it does not exist, and requires it to be a real directory, owned by this user, with mode 0700."
  @spec ensure(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def ensure(path, home \\ nil) do
    case File.mkdir(path) do
      :ok ->
        with :ok <- File.chmod(path, 0o700), do: verify(path, uid(home))

      {:error, :eexist} ->
        verify(path, uid(home))

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec verify(String.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  defp verify(path, uid) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, uid: owner, mode: mode}} ->
        cond do
          uid != nil and owner != uid -> {:error, {:not_owned_by_you, owner}}
          Bitwise.band(mode, 0o777) != 0o700 -> {:error, :mode_is_not_0700}
          true -> :ok
        end

      {:ok, %File.Stat{type: type}} ->
        {:error, {:not_a_directory, type}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The effective user id, read once: `id -u` is the portable way to ask.
  # If it cannot be read, the home directory's owner stands in,
  # and the ownership check is skipped when neither is known.
  @spec uid(String.t() | nil) :: non_neg_integer() | nil
  def uid(home \\ nil) do
    case :persistent_term.get({__MODULE__, :uid}, :unknown) do
      :unknown ->
        found = read_uid() || home_owner(home)
        if found, do: :persistent_term.put({__MODULE__, :uid}, found)
        found

      cached ->
        cached
    end
  end

  @spec read_uid() :: non_neg_integer() | nil
  defp read_uid do
    with exe when is_binary(exe) <- System.find_executable("id"),
         {output, 0} <- System.cmd(exe, ["-u"]),
         {uid, ""} <- output |> String.trim() |> Integer.parse() do
      uid
    else
      _unknown -> nil
    end
  end

  @spec home_owner(String.t() | nil) :: non_neg_integer() | nil
  defp home_owner(nil), do: nil

  defp home_owner(home) do
    case File.stat(home) do
      {:ok, %File.Stat{uid: uid}} -> uid
      {:error, _reason} -> nil
    end
  end
end
