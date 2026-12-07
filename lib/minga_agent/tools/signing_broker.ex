defmodule MingaAgent.Tools.SigningBroker do
  @moduledoc """
  Signs a Git commit for a sandboxed `git` without ever letting the sandbox read the signing key.

  A repository's hooks run inside the agent sandbox, so the private key must not be readable there. Instead Git is pointed at `priv/minga-sign-shim` (through `GIT_CONFIG_*` environment variables, which outrank every config file) and this module runs the user's real signing program outside the sandbox on its behalf.

  ## The channel

  `open/1` makes a private directory with two FIFOs (`req`, `resp`) and binds only that directory into the one sandbox that runs the git command. The shim drops the request (its arguments and the payload) into the directory and pokes `req`; the broker task validates it, runs the real program, writes `sig`, `out` and `err`, and answers on `resp`. `close/1` cancels the task and deletes the directory when the git call ends. The directory has a random name, mode 0700, and exists in no other sandbox's mount namespace, so other agent commands cannot reach it. A plain FIFO channel needs no new native binary and no listening socket, and works the same on Linux and macOS and inside a release.

  ## What it will sign

  Only a signing request that matches what Git itself would send, for the format the user configured:

    * `ssh`: exactly `-Y sign -n git -f KEY [-U] BUFFER`, where `KEY` is the configured `user.signingkey`.
    * `openpgp` and `x509`: exactly `--status-fd=2 -bsau KEYID`, with the payload on stdin.

  The payload must be a Git commit or tag object, and one signature is produced per call. Everything else (another `ssh-keygen -Y` subcommand, a different key, another namespace, a non-Git payload, a second request) is refused with exit status 1 and a message on stderr. The real program comes from the user's global config (`gpg.ssh.program`, `gpg.program`, `gpg.x509.program`), never from repository config.

  A hook that runs before Git signs can still ask for a signature on a commit-shaped payload of its own, and it will get one, because a hook is indistinguishable from Git inside the sandbox. The one-request limit means the commit that follows then fails visibly rather than being signed twice.

  `SSH_AUTH_SOCK` and `GNUPGHOME` are never passed into the sandbox. The real program runs in Minga's own environment, so an agent socket the user forwards is used by the broker and not exposed.
  """

  @type format :: :ssh | :openpgp | :x509
  @type expectation :: %{format: format(), signing_key: String.t() | nil, program: String.t()}
  @type request :: %{
          cwd: String.t(),
          argv: [String.t()],
          payload: binary(),
          keyfile: binary() | nil
        }
  @type t :: %__MODULE__{
          dir: String.t(),
          task: Task.t(),
          cancel: String.t(),
          shim: String.t()
        }

  @enforce_keys [:dir, :task, :cancel, :shim]
  defstruct [:dir, :task, :cancel, :shim]

  @max_payload_bytes 1_048_576
  @sign_timeout_ms 60_000
  @program_keys ~w(gpg.ssh.program gpg.program gpg.x509.program)

  @doc """
  Opens a one-call channel for `expectation`. The caller must `close/1` it.

  `home` is the user's home directory (used for `~` in configured paths) and `env` the environment the real program runs in.
  """
  @spec open(expectation(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, t()} | {:error, String.t()}
  def open(expectation, home, env) do
    shim = shim_path()

    dir =
      Path.join(
        System.tmp_dir!(),
        "minga-sign-#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
      )

    with :ok <- File.mkdir(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- make_fifos(dir),
         true <- File.regular?(shim) || {:error, "signing shim is missing: #{shim}"},
         {:ok, task} <-
           start_server(dir, %{expectation: expectation, home: home, env: env, used?: false}) do
      {:ok, %__MODULE__{dir: dir, task: task, cancel: Path.join(dir, "req"), shim: shim}}
    else
      {:error, reason} ->
        File.rm_rf(dir)
        {:error, "Command not run: could not open the signing channel (#{inspect(reason)})"}
    end
  end

  # A raw file handle belongs to the process that opened it, so the task opens both FIFOs itself and reports back before the git call starts. Opening them read-write never blocks, and keeps the FIFOs open so `close/1` can always wake the reader.
  @spec start_server(String.t(), map()) :: {:ok, Task.t()} | {:error, term()}
  defp start_server(dir, state) do
    parent = self()
    ref = make_ref()

    task =
      Task.async(fn ->
        with {:ok, req} <- :file.open(Path.join(dir, "req"), [:read, :write, :raw, :binary]),
             {:ok, resp} <- :file.open(Path.join(dir, "resp"), [:read, :write, :raw, :binary]) do
          send(parent, {ref, :ready})
          serve(req, resp, dir, state)
        else
          {:error, reason} -> send(parent, {ref, {:error, reason}})
        end
      end)

    receive do
      {^ref, :ready} -> {:ok, task}
      {^ref, {:error, reason}} -> {:error, reason}
    after
      5_000 -> {:error, :timeout}
    end
  end

  @doc "What the sandbox needs to run git with this channel: environment, and the paths to bind."
  @spec sandbox_additions(t()) :: %{
          env: [{String.t(), String.t()}],
          rw_binds: [{String.t(), String.t()}],
          ro_binds: [{String.t(), String.t()}]
        }
  def sandbox_additions(%__MODULE__{dir: dir, shim: shim}) do
    config =
      @program_keys
      |> Enum.with_index()
      |> Enum.flat_map(fn {key, index} ->
        [{"GIT_CONFIG_KEY_#{index}", key}, {"GIT_CONFIG_VALUE_#{index}", shim}]
      end)

    %{
      env: [
        {"GIT_CONFIG_COUNT", Integer.to_string(length(@program_keys))},
        {"MINGA_SIGN_CHANNEL", dir} | config
      ],
      rw_binds: [{dir, dir}],
      ro_binds: [{shim, shim}]
    }
  end

  @doc "Ends the channel: cancels the broker task and removes the directory."
  @spec close(t()) :: :ok
  def close(%__MODULE__{dir: dir, task: task, cancel: cancel}) do
    case :file.open(cancel, [:write, :raw]) do
      {:ok, handle} ->
        :file.write(handle, "cancel\n")
        :file.close(handle)

      {:error, _reason} ->
        :ok
    end

    Task.shutdown(task, @sign_timeout_ms + 5_000)
    File.rm_rf(dir)
    :ok
  end

  @doc """
  Decides whether a request is a signing request Git itself would make.

  Pure. Returns the arguments to run the real program with, or the reason for the refusal.
  """
  @spec validate(request(), expectation(), String.t()) ::
          {:ok, {:ssh, [String.t()]} | {:gpg, [String.t()]}} | {:error, String.t()}
  def validate(request, %{format: format} = expectation, home) do
    with :ok <- validate_payload(request.payload) do
      validate_argv(format, request, expectation, home)
    end
  end

  @spec validate_argv(format(), request(), expectation(), String.t()) ::
          {:ok, {:ssh, [String.t()]} | {:gpg, [String.t()]}} | {:error, String.t()}
  defp validate_argv(
         :ssh,
         %{argv: ["-Y", "sign", "-n", "git", "-f", key | rest]} = request,
         expectation,
         home
       ) do
    case {rest, expectation.signing_key} do
      {[_buffer], nil} ->
        {:error, "no user.signingkey is configured"}

      {[_buffer], expected} ->
        if literal_key?(expected) do
          {:error, "the configured signing key is a literal key; the request named a key file"}
        else
          check_key_file(key, expected, home)
        end

      {["-U", _buffer], nil} ->
        {:error, "no user.signingkey is configured"}

      {["-U", _buffer], expected} ->
        check_literal_key(request.keyfile, expected)

      _other ->
        {:error, "unexpected ssh-keygen arguments"}
    end
  end

  defp validate_argv(format, %{argv: ["--status-fd=2", "-bsau", key_id]}, expectation, _home)
       when format in [:openpgp, :x509] do
    cond do
      key_id == "" or String.starts_with?(key_id, "-") ->
        {:error, "invalid key id"}

      expectation.signing_key not in [nil, key_id] ->
        {:error, "the request names a different key"}

      true ->
        {:ok, {:gpg, ["--status-fd=2", "-bsau", key_id]}}
    end
  end

  defp validate_argv(_format, _request, _expectation, _home),
    do: {:error, "this is not a signing request Git makes for the configured format"}

  @spec check_key_file(String.t(), String.t(), String.t()) ::
          {:ok, {:ssh, [String.t()]}} | {:error, String.t()}
  defp check_key_file(requested, expected, home) do
    if canonical(requested, home) == canonical(expected, home) do
      {:ok, {:ssh, ["-f", canonical(expected, home)]}}
    else
      {:error, "the request names a key other than the configured user.signingkey"}
    end
  end

  @spec check_literal_key(binary() | nil, String.t()) ::
          {:ok, {:ssh, [String.t()]}} | {:error, String.t()}
  defp check_literal_key(nil, _expected), do: {:error, "the literal signing key was not provided"}

  defp check_literal_key(keyfile, expected) do
    if literal_key?(expected) and String.trim(keyfile) == literal_value(expected) do
      {:ok, {:ssh, ["-U", "-f", :literal]}}
    else
      {:error, "the request names a key other than the configured user.signingkey"}
    end
  end

  @spec validate_payload(binary()) :: :ok | {:error, String.t()}
  defp validate_payload(payload) when byte_size(payload) > @max_payload_bytes,
    do: {:error, "payload is too large"}

  defp validate_payload(payload) do
    commit? =
      String.starts_with?(payload, "tree ") and String.contains?(payload, "\nauthor ") and
        String.contains?(payload, "\ncommitter ")

    tag? =
      String.starts_with?(payload, "object ") and String.contains?(payload, "\ntype ") and
        String.contains?(payload, "\ntag ") and String.contains?(payload, "\ntagger ")

    if commit? or tag?, do: :ok, else: {:error, "the payload is not a Git commit or tag object"}
  end

  @spec literal_key?(String.t()) :: boolean()
  defp literal_key?(key), do: String.starts_with?(key, ["key::", "ssh-"])

  @spec literal_value(String.t()) :: String.t()
  defp literal_value("key::" <> key), do: String.trim(key)
  defp literal_value(key), do: String.trim(key)

  @spec canonical(String.t(), String.t()) :: String.t()
  defp canonical("~/" <> rest, home), do: canonical(Path.join(home, rest), home)
  defp canonical(path, _home), do: MingaAgent.Tools.SandboxPolicy.canonical_path(path)

  # ── Serving ──────────────────────────────────────────────────────────────

  @spec make_fifos(String.t()) :: :ok | {:error, term()}
  defp make_fifos(dir) do
    case System.cmd("mkfifo", [Path.join(dir, "req"), Path.join(dir, "resp")],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:mkfifo, status, String.trim(output)}}
    end
  end

  @spec serve(:file.fd(), :file.fd(), String.t(), map()) :: :ok
  defp serve(req, resp, dir, state) do
    case read_line(req, "") do
      {:ok, "go"} ->
        {status, signed?} = answer(dir, state)
        :file.write(resp, Integer.to_string(status) <> "\n")
        serve(req, resp, dir, %{state | used?: state.used? or signed?})

      _cancel_or_error ->
        :file.close(req)
        :file.close(resp)
        :ok
    end
  end

  # A raw read of a FIFO waits for the full byte count, so a line is read one byte at a time.
  @spec read_line(:file.fd(), binary()) :: {:ok, binary()} | :error
  defp read_line(fd, acc) when byte_size(acc) < 16 do
    case :file.read(fd, 1) do
      {:ok, "\n"} -> {:ok, acc}
      {:ok, byte} -> read_line(fd, acc <> byte)
      _eof_or_error -> :error
    end
  end

  defp read_line(_fd, _acc), do: :error

  # Only a request that was actually signed uses up the channel, so a refused probe does not stop the real signature that follows.
  @spec answer(String.t(), map()) :: {non_neg_integer(), boolean()}
  defp answer(dir, %{used?: true}) do
    File.write(
      Path.join(dir, "err"),
      "minga signing broker refused: this call was already signed once\n"
    )

    {1, false}
  end

  defp answer(dir, %{expectation: expectation, home: home, env: env}) do
    result = attempt(dir, expectation, home, env)

    case result do
      {:ok, status} ->
        {status, status == 0}

      {:error, message} ->
        File.write(Path.join(dir, "err"), "minga signing broker refused: #{message}\n")
        {1, false}
    end
  end

  # Whatever goes wrong, the waiting shim is answered, so a failure ends the commit instead of hanging it.
  @spec attempt(String.t(), expectation(), String.t(), [{String.t(), String.t()}]) ::
          {:ok, non_neg_integer()} | {:error, String.t()}
  defp attempt(dir, expectation, home, env) do
    result =
      with {:ok, request} <- read_request(dir),
           {:ok, plan} <- validate(request, expectation, home) do
        run(plan, request, expectation, dir, env)
      end

    result
  rescue
    error -> {:error, "internal error: #{Exception.message(error)}"}
  end

  @spec read_request(String.t()) :: {:ok, request()} | {:error, String.t()}
  defp read_request(dir) do
    with {:ok, args} <- read_regular(Path.join(dir, "args")),
         {:ok, payload} <- read_regular(Path.join(dir, "payload")),
         [cwd | argv] <- String.split(args, <<0>>, trim: true) do
      keyfile =
        case read_regular(Path.join(dir, "keyfile")) do
          {:ok, content} -> content
          {:error, _reason} -> nil
        end

      {:ok, %{cwd: cwd, argv: argv, payload: payload, keyfile: keyfile}}
    else
      _other -> {:error, "malformed request"}
    end
  end

  # Files in the channel directory were written from inside the sandbox, so only plain regular files are read, never a symlink that points at a host file.
  @spec read_regular(String.t()) :: {:ok, binary()} | {:error, term()}
  defp read_regular(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_payload_bytes ->
        File.read(path)

      _other ->
        {:error, :not_regular}
    end
  end

  @spec run(
          {:ssh | :gpg, [String.t()]},
          request(),
          expectation(),
          String.t(),
          [{String.t(), String.t()}]
        ) :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp run(plan, request, expectation, dir, env) do
    with {:ok, program} <- resolve_program(expectation.program, env) do
      work = Path.join(System.tmp_dir!(), "minga-sign-work-#{System.unique_integer([:positive])}")
      File.mkdir_p!(work)
      File.chmod!(work, 0o700)

      try do
        execute(plan, request, program, work, dir, env)
      after
        File.rm_rf(work)
      end
    end
  end

  @spec execute(
          {:ssh | :gpg, [String.t()]},
          request(),
          String.t(),
          String.t(),
          String.t(),
          keyword()
        ) ::
          {:ok, non_neg_integer()}
  defp execute({:ssh, key_args}, request, program, work, dir, env) do
    buffer = Path.join(work, "buffer")
    File.write!(buffer, request.payload)
    key_args = ssh_key_args(key_args, request, work)

    {output, status} =
      with_timeout(fn ->
        System.cmd(program, ["-Y", "sign", "-n", "git"] ++ key_args ++ [buffer],
          cd: work,
          env: env,
          stderr_to_stdout: true
        )
      end)

    File.write(Path.join(dir, "err"), output)

    case status do
      0 -> File.write(Path.join(dir, "sig"), File.read!(buffer <> ".sig"))
      _failed -> :ok
    end

    {:ok, status}
  end

  defp execute({:gpg, args}, request, program, work, dir, env) do
    payload = Path.join(work, "payload")
    err = Path.join(work, "err")
    File.write!(payload, request.payload)

    {output, status} =
      with_timeout(fn ->
        System.cmd(
          "/bin/sh",
          ["-c", ~s(exec "$@" < "#{payload}" 2> "#{err}"), "sh", program | args],
          cd: work,
          env: env
        )
      end)

    File.write(Path.join(dir, "out"), output)
    File.write(Path.join(dir, "err"), File.read(err) |> elem(1))
    {:ok, status}
  end

  @spec ssh_key_args([String.t() | :literal], request(), String.t()) :: [String.t()]
  defp ssh_key_args(["-U", "-f", :literal], request, work) do
    key = Path.join(work, "key.pub")
    File.write!(key, request.keyfile)
    ["-U", "-f", key]
  end

  defp ssh_key_args(args, _request, _work), do: args

  @spec with_timeout((-> {String.t(), non_neg_integer()})) :: {String.t(), non_neg_integer()}
  defp with_timeout(fun) do
    task = Task.async(fun)

    case Task.yield(task, @sign_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _timeout -> {"signing program timed out after #{div(@sign_timeout_ms, 1000)}s\n", 124}
    end
  end

  @spec resolve_program(String.t(), [{String.t(), String.t()}]) ::
          {:ok, String.t()} | {:error, String.t()}
  defp resolve_program(program, env) do
    home = List.keyfind(env, "HOME", 0, {"HOME", System.user_home!()}) |> elem(1)

    resolved =
      cond do
        String.starts_with?(program, "~/") ->
          Path.join(home, binary_part(program, 2, byte_size(program) - 2))

        String.contains?(program, "/") ->
          program

        true ->
          System.find_executable(program)
      end

    if is_binary(resolved) and File.regular?(resolved),
      do: {:ok, resolved},
      else: {:error, "the configured signing program #{inspect(program)} was not found"}
  end

  @spec shim_path() :: String.t()
  defp shim_path do
    :minga
    |> :code.priv_dir()
    |> Path.join("minga-sign-shim")
    |> MingaAgent.Tools.SandboxPolicy.canonical_path()
  end
end
