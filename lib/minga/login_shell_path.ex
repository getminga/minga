defmodule Minga.LoginShellPath do
  @moduledoc """
  Gives Minga the program search path of the user's login shell when it was not started from a terminal.

  An app started from the Dock, Finder or a desktop menu inherits the bare path the session manager gives every app, so programs the user installed under their home folder are not found. VS Code and Zed solve this the same way, and Minga follows them: when no terminal started it, Minga starts the user's login shell once, asks it for `PATH`, and searches the shell's folders ahead of the system folders it was started with. The runtime's own folders stay first, so Minga's tools (such as the bundled `erl` that compiles extensions) are never replaced by the user's. A launch from a terminal keeps the terminal's path untouched.

  The launcher decides which kind of launch this is, because only it can see whether a terminal is attached; the BEAM in the macOS app talks to the app through pipes either way. A launcher that was not started from a terminal sets `MINGA_READ_LOGIN_SHELL_PATH=1`. Without it nothing changes, so tests, `mix` and terminal launches never start a shell.

  Only `PATH` is read: the shell prints it between two random markers through `/bin/sh`, which keeps the command the same in POSIX shells, fish, csh and nushell and lets anything the shell's startup files print be ignored. A shell that is missing, fails, prints no path, or takes longer than the timeout is stopped, the path Minga started with is kept, and the caller is told why so it can say so. The path itself is never logged.
  """

  alias Minga.ExternalCommand

  @marker_variable "MINGA_READ_LOGIN_SHELL_PATH"
  @default_timeout_ms 10_000
  @output_limit 1_048_576

  @typedoc "Why the login shell's path could not be read."
  @type failure ::
          :no_shell
          | :timeout
          | :no_path
          | :too_much_output
          | {:exit_status, non_neg_integer()}
          | {:start_failed, term()}

  @typedoc "What `resolve/2` decided: keep the path, use a new one, or keep it because the shell failed."
  @type outcome :: :unchanged | {:ok, String.t()} | {:error, failure(), shell :: String.t()}

  @typedoc """
  Options for `resolve/2`.

  `:timeout_ms` bounds the whole read, `:command_backend` replaces the Port backend in tests, `:marker` fixes the otherwise random marker, and `:runtime_root` replaces `:code.root_dir/0` as the folder whose subfolders stay first.
  """
  @type option ::
          {:timeout_ms, pos_integer()}
          | {:runtime_root, String.t()}
          | {:command_backend, ExternalCommand.backend() | module()}
          | {:marker, String.t()}

  @doc "The environment variable a launcher sets when no terminal started Minga."
  @spec marker_variable() :: String.t()
  def marker_variable, do: @marker_variable

  @doc """
  Puts the login shell's path into this process's environment when the launcher asked for it, and returns what happened.

  The launcher's marker is removed either way, so programs Minga starts do not inherit it.
  """
  @spec apply_to_environment([option()]) :: outcome()
  def apply_to_environment(opts \\ []) when is_list(opts) do
    outcome = resolve(System.get_env(), opts)
    System.delete_env(@marker_variable)

    case outcome do
      {:ok, path} -> System.put_env("PATH", path)
      _other -> :ok
    end

    outcome
  end

  @doc """
  Decides the path for an environment without changing any process state.

  Returns `:unchanged` when the launcher did not ask for the login shell, `{:ok, path}` with the merged path when the shell answered, and `{:error, reason, shell}` when it did not.
  """
  @spec resolve(%{optional(String.t()) => String.t()}, [option()]) :: outcome()
  def resolve(env, opts \\ []) when is_map(env) and is_list(opts) do
    case Map.get(env, @marker_variable) do
      "1" -> read(env, opts)
      _other -> :unchanged
    end
  end

  @doc "Explains a failure in a sentence for the user, without the path or any other environment value."
  @spec explain(failure(), String.t()) :: String.t()
  def explain(reason, shell) when is_binary(shell) do
    "Minga could not read the program search path (PATH) from your login shell (#{shell}): #{reason_text(reason)}. " <>
      "Programs installed in folders your shell adds may show as not found. Check your shell's startup files, then restart Minga."
  end

  @doc """
  Merges two `PATH` values: the folders Minga started with that lie inside `runtime_root`, then the shell's folders in their order, then the other folders Minga started with that the shell does not list.

  The release start script puts the runtime's own `bin` folders first, and they stay first, so a program Minga runs from its own runtime (`erl` for extension builds) is the bundled one, not one the user installed. Empty entries are dropped, since an empty entry would search the current directory.
  """
  @spec merge(String.t(), String.t(), String.t()) :: String.t()
  def merge(shell_path, started_path, runtime_root)
      when is_binary(shell_path) and is_binary(started_path) and is_binary(runtime_root) do
    {runtime, others} = started_path |> entries() |> Enum.split_with(&inside?(&1, runtime_root))

    (runtime ++ entries(shell_path) ++ others)
    |> Enum.uniq()
    |> Enum.join(":")
  end

  @spec entries(String.t()) :: [String.t()]
  defp entries(path), do: path |> String.split(":") |> Enum.reject(&(&1 == ""))

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(folder, root) do
    root = String.trim_trailing(root, "/")
    root != "" and (folder == root or String.starts_with?(folder, root <> "/"))
  end

  @doc """
  The arguments that start `shell` as a login shell running `command`, following VS Code.

  csh and tcsh cannot combine `-l` with other flags, so they run as interactive shells, which still read their startup files. PowerShell spells the flags out.
  """
  @spec shell_args(String.t(), String.t()) :: [String.t()]
  def shell_args(shell, command) when is_binary(shell) and is_binary(command) do
    case Path.basename(shell) do
      name when name in ["csh", "tcsh"] -> ["-ic", command]
      name when name in ["pwsh", "pwsh-preview"] -> ["-Login", "-Command", command]
      _name -> ["-i", "-l", "-c", command]
    end
  end

  @doc """
  The command the shell runs: `/bin/sh` prints `PATH` between two copies of `marker`.

  The marker is passed in two halves that only `printf` joins, so a shell that echoes the commands it runs (`set -x` in a startup file) never prints the whole marker anywhere but around the path.
  """
  @spec print_command(String.t()) :: String.t()
  def print_command(marker) when is_binary(marker) and byte_size(marker) >= 2 do
    {first, second} = String.split_at(marker, div(String.length(marker), 2))
    ~s(/bin/sh -c 'printf "%s%s%s%s%s" "$1" "$2" "$PATH" "$1" "$2"' sh #{first} #{second})
  end

  @spec read(%{optional(String.t()) => String.t()}, [option()]) :: outcome()
  defp read(env, opts) do
    shell = login_shell(env)
    started_path = Map.get(env, "PATH", "")

    case read_shell_path(shell, opts) do
      {:ok, shell_path} -> {:ok, merge(shell_path, started_path, runtime_root(opts))}
      {:error, reason} -> {:error, reason, shell}
    end
  end

  @spec runtime_root([option()]) :: String.t()
  defp runtime_root(opts),
    do: Keyword.get_lazy(opts, :runtime_root, fn -> List.to_string(:code.root_dir()) end)

  # launchd and desktop sessions set SHELL for every app; /bin/sh, which reads ~/.profile as a login shell, covers a
  # session that does not.
  @spec login_shell(%{optional(String.t()) => String.t()}) :: String.t()
  defp login_shell(env) do
    case Map.get(env, "SHELL") do
      "/" <> _rest = shell -> shell
      _other -> "/bin/sh"
    end
  end

  @spec read_shell_path(String.t(), [option()]) :: {:ok, String.t()} | {:error, failure()}
  defp read_shell_path(shell, opts) do
    if File.regular?(shell) do
      marker = Keyword.get_lazy(opts, :marker, &random_marker/0)
      backend = ExternalCommand.backend(opts, ExternalCommand.Port)
      timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
      args = shell_args(shell, print_command(marker))

      # Shell startup files can tell this run apart from an interactive one, as they can with VS Code's variable.
      # The launcher's request is Minga's, not the shell's, so the shell does not inherit it.
      env = [
        {~c"MINGA_RESOLVING_ENVIRONMENT", ~c"1"},
        {String.to_charlist(@marker_variable), false}
      ]

      start_opts = [stderr_to_stdout: true, env: env]

      case ExternalCommand.start(backend, shell, args, start_opts) do
        {:ok, handle} ->
          deadline = System.monotonic_time(:millisecond) + timeout_ms
          collect(backend, handle, marker, deadline, "")

        {:error, reason} ->
          {:error, {:start_failed, reason}}
      end
    else
      {:error, :no_shell}
    end
  end

  @spec collect(
          ExternalCommand.backend(),
          ExternalCommand.handle(),
          String.t(),
          integer(),
          binary()
        ) ::
          {:ok, String.t()} | {:error, failure()}
  defp collect({module, _opts} = backend, handle, marker, deadline, output) do
    wait_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    case module.next(handle, wait_ms) do
      {:data, data, handle} ->
        output = output <> data

        case extract(output, marker) do
          {:ok, path} ->
            await_exit(backend, handle, deadline)
            {:ok, path}

          :incomplete when byte_size(output) > @output_limit ->
            module.stop(handle)
            {:error, :too_much_output}

          :incomplete ->
            collect(backend, handle, marker, deadline, output)
        end

      {:exit_status, status, _handle} ->
        exit_result(extract(output, marker), status)

      {:timeout, handle} ->
        if System.monotonic_time(:millisecond) >= deadline do
          module.stop(handle)
          {:error, :timeout}
        else
          collect(backend, handle, marker, deadline, output)
        end

      {:error, reason, handle} ->
        module.stop(handle)
        {:error, {:start_failed, reason}}
    end
  end

  # The shell answered, but it still runs its logout files and writes its history on the way out, so it gets the rest
  # of the deadline to exit. It is stopped only if it is still running then (a startup file that left a job behind).
  @spec await_exit(ExternalCommand.backend(), ExternalCommand.handle(), integer()) :: :ok
  defp await_exit({module, _opts} = backend, handle, deadline) do
    wait_ms = max(deadline - System.monotonic_time(:millisecond), 0)

    case module.next(handle, wait_ms) do
      {:exit_status, _status, _handle} ->
        :ok

      {:data, _data, handle} ->
        await_exit(backend, handle, deadline)

      {:timeout, handle} ->
        if System.monotonic_time(:millisecond) >= deadline,
          do: module.stop(handle),
          else: await_exit(backend, handle, deadline)

      {:error, _reason, handle} ->
        module.stop(handle)
    end
  end

  @spec exit_result({:ok, String.t()} | :incomplete, non_neg_integer()) ::
          {:ok, String.t()} | {:error, failure()}
  defp exit_result({:ok, path}, _status), do: {:ok, path}
  defp exit_result(:incomplete, 0), do: {:error, :no_path}
  defp exit_result(:incomplete, status), do: {:error, {:exit_status, status}}

  @spec extract(binary(), String.t()) :: {:ok, String.t()} | :incomplete
  defp extract(output, marker) do
    case String.split(output, marker, parts: 3) do
      [_before, path, _after] when path != "" -> {:ok, path}
      _other -> :incomplete
    end
  end

  @spec random_marker() :: String.t()
  defp random_marker,
    do: "MINGA_PATH_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

  @spec reason_text(failure()) :: String.t()
  defp reason_text(:no_shell), do: "the shell program does not exist"

  defp reason_text(:timeout),
    do: "it did not finish within #{div(@default_timeout_ms, 1000)} seconds"

  defp reason_text(:no_path), do: "it printed no path"
  defp reason_text(:too_much_output), do: "it printed more than a megabyte without a path"
  defp reason_text({:exit_status, status}), do: "it exited with status #{status}"
  defp reason_text({:start_failed, _reason}), do: "it could not be started"
end
