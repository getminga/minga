defmodule Minga.CLI do
  @moduledoc """
  Command-line interface for Minga.

  Serves as the entry point for both `mix minga <filename>` and the installed launcher.

  ## Where Minga starts

  Minga starts in the editor, at a project:

  - `minga` and `minga <dir>` open the project: its saved session, or the project home. A subdirectory resolves to the nearest project marker above it and opens the file finder filtered to that subdirectory; a folder without markers is its own root.
  - `minga <file>` opens the file in its project.
  - `--headless` starts only the services and agent runtime, plus the JSON-RPC Gateway.

  `--editor` and `--no-context` steered between the editor and a separate agent view that no longer exists. They are accepted and ignored for one release, and say so in `*Messages*`.
  """

  alias Minga.Distribution.Cookie
  alias Minga.Remote.CLI
  alias Minga.Remote.ControlEndpoint

  @typedoc "Parsed CLI result."
  @type parsed ::
          {:open, file :: String.t() | nil, flags()}
          | {:attach, url :: String.t(), flags()}
          | {:sessions, url :: String.t(), flags()}
          | {:detach, flags()}
          | {:kill_session, url :: String.t(), flags()}
          | {:login, flags()}
          | {:mcp, [String.t()]}
          | {:remote, CLI.remote_action(), flags()}
          | {:error, String.t()}

  @typedoc "Opt-in BEAM MCP server mode."
  @type mcp_server_mode :: :off | :read_only | :sessions

  @typedoc "CLI flags that override config options."
  @type flags :: %{
          no_context: boolean(),
          deprecated_flags: [String.t()],
          config_file: String.t() | nil,
          debug_log: String.t() | nil,
          headless: boolean(),
          minimal: boolean(),
          safe_mode: boolean(),
          node_name: String.t() | nil,
          short_name: boolean(),
          cookie_file: String.t() | nil,
          gateway_port: pos_integer() | nil,
          gateway_host: String.t() | nil,
          mcp_server: mcp_server_mode() | nil
        }

  @default_flags %{
    no_context: false,
    deprecated_flags: [],
    config_file: nil,
    debug_log: nil,
    headless: false,
    minimal: false,
    safe_mode: false,
    node_name: nil,
    short_name: false,
    cookie_file: nil,
    gateway_port: nil,
    gateway_host: nil,
    mcp_server: nil
  }

  @default_gateway_port 4820

  @doc "Main entry point for the CLI."
  @spec main([String.t()]) :: :ok
  def main(args) do
    case parse_args(args) do
      {:open, path, flags} ->
        target = startup_target_for_main(path, flags)
        store_startup_flags(flags, target)

        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_distribution(flags) do
          launch(flags, target)
        else
          {:error, message} -> abort_startup(message)
        end

      {:attach, url, flags} ->
        target = startup_target_for_main(nil, flags)
        store_startup_flags(flags, target)

        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_remote_distribution(flags),
             {:ok, _result} <- CLI.attach(url) do
          launch(flags, target)
          finish_remote_attach()
        else
          {:error, message} -> abort_startup(message)
        end

      {:sessions, url, flags} ->
        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_terminal_distribution(flags),
             :ok <- CLI.sessions(url) do
          System.stop(0)
        else
          {:error, message} -> abort_startup(message)
        end

      {:detach, flags} ->
        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_terminal_distribution(flags),
             :ok <- CLI.detach() do
          System.stop(0)
        else
          {:error, message} -> abort_startup(message)
        end

      {:kill_session, url, flags} ->
        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_terminal_distribution(flags),
             :ok <- CLI.kill_session(url) do
          System.stop(0)
        else
          {:error, message} -> abort_startup(message)
        end

      {:login, flags} ->
        with :ok <- maybe_start_debug_log(flags),
             :ok <- MingaAgent.OAuth.ManualCLI.run() do
          System.stop(0)
          :ok
        else
          {:error, message} -> abort_startup(message)
        end

      {:mcp, mcp_args} ->
        run_mcp_bridge(mcp_args)

      {:remote, action, flags} ->
        with :ok <- maybe_start_debug_log(flags),
             :ok <- maybe_start_remote_action_distribution(action, flags),
             :ok <- CLI.remote(action) do
          System.stop(0)
        else
          {:error, message} -> abort_startup(message)
        end

      {:error, message} ->
        IO.puts(:stderr, message)
        System.stop(1)
    end

    :ok
  end

  @doc "Returns CLI arguments from the release launcher or the current VM."
  @spec argv() :: [String.t()]
  def argv do
    case System.get_env("MINGA_CLI_ARGS_B64") do
      nil -> System.argv()
      encoded -> decode_transported_args(encoded)
    end
  end

  @doc "Entry point used by the OTP application in standalone releases."
  @spec start_from_cli() :: :ok
  def start_from_cli do
    main(argv())
  end

  @typedoc """
  How the editor was started.

  A terminal command carries the directory it was run in: `minga` typed inside a project opens that project. A start by the app itself (Finder, the Dock, a service) has no such directory.
  """
  @type launch :: {:terminal, directory :: String.t()} | :app

  @doc """
  The launch of a terminal command.

  A source launcher has to start Mix in the source tree, and the VM stays there. So the launcher records the caller's directory in `MINGA_LAUNCH_DIR` first. Without that variable the command runs in the caller's directory, as a release does. This is the one place that directory is read; everything after it gets the launch as data, and relative arguments are resolved against it.
  """
  @spec terminal_launch() :: launch()
  @spec terminal_launch(%{optional(String.t()) => String.t()}) :: launch()
  def terminal_launch(env \\ System.get_env()) when is_map(env) do
    case Map.get(env, "MINGA_LAUNCH_DIR") do
      "/" <> _rest = directory -> {:terminal, directory}
      _unset_or_relative -> {:terminal, File.cwd!()}
    end
  end

  @doc """
  Stores CLI startup flags before the supervision tree starts.

  `launch` says how the editor was started. It decides what a start without a file or folder argument opens: the project of the terminal's directory, or nothing.
  """
  @spec prepare_startup([String.t()], launch()) :: :ok
  def prepare_startup(args, launch) do
    Application.put_env(:minga, :cli_launch, launch)
    Application.delete_env(:minga, :cli_restart_override)

    case parse_args(args) do
      {:open, path, flags} ->
        target = resolve_startup_target(path, flags)
        store_startup_flags(flags, target)

      {:attach, _url, flags} ->
        target = resolve_startup_target(nil, flags)
        store_startup_flags(flags, target)

      {:sessions, _url, flags} ->
        store_startup_flags(flags, nil)

      {:detach, flags} ->
        store_startup_flags(flags, nil)

      {:kill_session, _url, flags} ->
        store_startup_flags(flags, nil)

      {:login, flags} ->
        store_startup_flags(flags, nil)

      {:mcp, _mcp_args} ->
        :ok

      {:remote, _action, flags} ->
        store_startup_flags(flags, nil)

      {:error, _message} ->
        :ok
    end
  end

  @spec resolve_startup_target(String.t() | nil, flags()) :: startup_target()
  defp resolve_startup_target(path, %{headless: true}), do: classify_target(path)

  defp resolve_startup_target(path, _flags) do
    case Minga.Session.RestartTarget.take() do
      {:ok, root} when is_binary(root) ->
        override = {:directory, root}
        Application.put_env(:minga, :cli_restart_override, {:override, override})
        override

      {:ok, nil} ->
        Application.put_env(:minga, :cli_restart_override, {:override, nil})
        nil

      :none ->
        Application.put_env(:minga, :cli_restart_override, :none)
        classify_target(path)
    end
  end

  @spec startup_target_for_main(String.t() | nil, flags()) :: startup_target()
  defp startup_target_for_main(path, flags) do
    case Application.fetch_env(:minga, :cli_restart_override) do
      {:ok, {:override, override}} -> override
      {:ok, :none} -> classify_target(path)
      :error -> resolve_startup_target(path, flags)
    end
  end

  @doc "Parses CLI arguments into an action."
  @spec parse_args([String.t()]) :: parsed()
  def parse_args(args) do
    parse_args(args, nil, @default_flags)
  end

  @doc "Returns true when args request headless mode."
  @spec headless_args?([String.t()]) :: boolean()
  def headless_args?(args) do
    Enum.member?(args, "--headless")
  end

  @doc "Returns true when args request minimal mode (for GIT_EDITOR use)."
  @spec minimal_args?([String.t()]) :: boolean()
  def minimal_args?(args) do
    Enum.member?(args, "--minimal")
  end

  @doc "Returns true when args request safe mode."
  @spec safe_args?([String.t()]) :: boolean()
  def safe_args?(args) do
    Enum.member?(args, "--safe") or Enum.member?(args, "-Q")
  end

  @doc "Returns true when args request a terminal-only remote command."
  @spec terminal_command?([String.t()]) :: boolean()
  def terminal_command?(args) do
    args
    |> first_command_token()
    |> terminal_command_token?()
  end

  @doc "Returns true when args request a terminal-only remote command after parsing flags."
  @spec terminal_command_args?([String.t()]) :: boolean()
  def terminal_command_args?(args) do
    terminal_command?(args)
  end

  @spec decode_transported_args(String.t()) :: [String.t()]
  defp decode_transported_args(""), do: []

  defp decode_transported_args(encoded) do
    encoded
    |> String.split(",", trim: false)
    |> Enum.reduce_while({:ok, []}, fn part, {:ok, args} ->
      case Base.url_decode64(part, padding: false) do
        {:ok, arg} -> {:cont, {:ok, [arg | args]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, args} -> Enum.reverse(args)
      :error -> System.argv()
    end
  end

  @spec first_command_token([String.t()]) :: String.t() | nil
  defp first_command_token([]), do: nil

  defp first_command_token([flag, _value | rest])
       when flag in [
              "--config",
              "--debug-log",
              "-D",
              "--name",
              "--sname",
              "--cookie-file",
              "--host",
              "--port",
              "--mcp-server"
            ],
       do: first_command_token(rest)

  defp first_command_token(["--mcp-server=" <> _value | rest]), do: first_command_token(rest)

  defp first_command_token([flag | rest])
       when flag in ["--editor", "--no-context", "--headless", "--minimal", "--safe", "-Q"],
       do: first_command_token(rest)

  defp first_command_token([token | _rest]), do: token

  @spec terminal_command_token?(String.t() | nil) :: boolean()
  defp terminal_command_token?("mcp"), do: true
  defp terminal_command_token?("sessions"), do: true
  defp terminal_command_token?("detach"), do: true
  defp terminal_command_token?("kill-session"), do: true
  defp terminal_command_token?("login"), do: true
  defp terminal_command_token?("remote"), do: true
  defp terminal_command_token?(_token), do: false

  @doc """
  Returns the output for info-only flags (`--version`/`-v`, `--help`/`-h`).

  These flags should print and exit without booting the supervision tree,
  so the application start path can short-circuit before doing any work.
  Returns `:none` when the args don't request info-only output.
  """
  @spec info_flag_output([String.t()]) :: {:ok, String.t()} | :none
  def info_flag_output(args) when is_list(args) do
    cond do
      "--version" in args or "-v" in args -> {:ok, "minga #{Minga.version()}"}
      "--help" in args or "-h" in args -> {:ok, usage()}
      true -> :none
    end
  end

  @source_profile_roots [
    {"XDG_CONFIG_HOME", "config"},
    {"XDG_DATA_HOME", "data"},
    {"XDG_CACHE_HOME", "cache"},
    {"XDG_STATE_HOME", "state"},
    {"TMPDIR", "tmp"}
  ]

  @doc """
  Returns whether `env` is the environment a source launcher (`bin/minga`, `bin/minga-mac`) prepared.

  Minga's XDG roots and `TMPDIR` must be the private directories of the `MINGA_DEV_PROFILE` profile. `HOME` must be the profile home, unless `MINGA_DEV_REAL_HOME=1` opts into the user's real `HOME` so child processes such as Claude Code can reach the login keychain.
  """
  @spec source_profile_env?(%{optional(String.t()) => String.t()}) :: boolean()
  def source_profile_env?(%{"MINGA_DEV_PROFILE" => "/" <> _ = profile} = env) do
    Enum.all?(@source_profile_roots, fn {key, directory} ->
      Map.get(env, key) == Path.join(profile, directory)
    end) and source_profile_home?(env, profile)
  end

  def source_profile_env?(env) when is_map(env), do: false

  @spec source_profile_home?(%{optional(String.t()) => String.t()}, String.t()) :: boolean()
  defp source_profile_home?(%{"MINGA_DEV_REAL_HOME" => "1", "HOME" => "/" <> _}, _profile),
    do: true

  defp source_profile_home?(env, profile), do: Map.get(env, "HOME") == Path.join(profile, "home")

  @doc "Returns the startup flags stored by the CLI, or defaults if none were set."
  @spec startup_flags() :: flags()
  def startup_flags do
    stored = Application.get_env(:minga, :cli_startup_flags, %{})
    Map.merge(@default_flags, stored)
  end

  @doc "Returns the effective MCP server mode (`:off`, `:read_only`, or `:sessions`). Always `:off` in `--minimal` mode."
  @spec effective_mcp_server() :: mcp_server_mode()
  @spec effective_mcp_server(Minga.Config.Options.server()) :: mcp_server_mode()
  def effective_mcp_server(options_server \\ Minga.Config.Options.default_server()) do
    resolve_effective_mcp_server(
      minimal_launch?(),
      startup_flags().mcp_server,
      argv(),
      options_server
    )
  end

  @doc """
  Returns the MCP server mode to apply when `:mcp_server` changes while Minga runs, from Settings or a config reload.

  It is the configured option, except in `--minimal` mode, where it is always `:off` because a reload loads the config even there. A `--mcp-server` launch flag sets only the startup mode; once the option changes, the option decides.
  """
  @spec runtime_mcp_server() :: mcp_server_mode()
  @spec runtime_mcp_server(Minga.Config.Options.server()) :: mcp_server_mode()
  def runtime_mcp_server(options_server \\ Minga.Config.Options.default_server()) do
    if minimal_launch?(), do: :off, else: configured_mcp_server_option(options_server)
  end

  @spec minimal_launch?() :: boolean()
  defp minimal_launch? do
    startup_flags().minimal or Application.get_env(:minga, :minimal_mode, false) or
      minimal_args?(argv())
  end

  @doc "Evaluates the effective MCP server mode for explicit `minimal?` and `args` values."
  @spec effective_mcp_server(boolean(), [String.t()], Minga.Config.Options.server()) ::
          mcp_server_mode()
  def effective_mcp_server(
        minimal?,
        args,
        options_server \\ Minga.Config.Options.default_server()
      )
      when is_boolean(minimal?) and is_list(args) do
    flags = startup_flags()

    resolve_effective_mcp_server(
      minimal? or minimal_args?(args),
      flags.mcp_server,
      args,
      options_server
    )
  end

  @spec resolve_effective_mcp_server(
          boolean(),
          mcp_server_mode() | nil,
          [String.t()],
          Minga.Config.Options.server()
        ) :: mcp_server_mode()
  defp resolve_effective_mcp_server(true, _flag_mode, _args, _options_server), do: :off

  defp resolve_effective_mcp_server(false, flag_mode, _args, _options_server)
       when flag_mode in [:off, :read_only, :sessions],
       do: flag_mode

  defp resolve_effective_mcp_server(false, nil, args, options_server) do
    case argv_mcp_server(args) do
      mode when mode in [:off, :read_only, :sessions] -> mode
      nil -> configured_mcp_server_option(options_server)
    end
  end

  @spec argv_mcp_server([String.t()]) :: mcp_server_mode() | nil
  defp argv_mcp_server(args) do
    case parse_args(args) do
      {:open, _target, %{mcp_server: mode}} -> mode
      {:attach, _url, %{mcp_server: mode}} -> mode
      _other -> nil
    end
  rescue
    _ -> nil
  end

  @spec configured_mcp_server_option(Minga.Config.Options.server()) :: mcp_server_mode()
  defp configured_mcp_server_option(options_server) do
    case Minga.Config.Options.get(options_server, :mcp_server) do
      mode when mode in [:off, :read_only, :sessions] -> mode
      _other -> :off
    end
  rescue
    ArgumentError -> :off
  catch
    :exit, _reason -> :off
  end

  @doc """
  The regular file given on the command line, or nil for a directory or no argument.

  Every launcher stores it with `prepare_startup/2` before the editor starts: releases in `Minga.Application`, source launchers in the `mix minga` alias.
  """
  @spec startup_file() :: String.t() | nil
  def startup_file, do: Application.get_env(:minga, :cli_startup_file)

  @doc "Returns the expanded directory argument of this start, if the argument was a directory."
  @spec startup_directory() :: String.t() | nil
  def startup_directory, do: Application.get_env(:minga, :cli_startup_directory)

  @doc "Returns the project root inferred from the stored startup CLI target, if any."
  @spec startup_project_root() :: String.t() | nil
  def startup_project_root do
    Application.get_env(:minga, :cli_startup_project_root)
  end

  @doc "Returns the project root inferred from the current CLI argv before startup flags are stored."
  @spec argv_startup_project_root() :: String.t() | nil
  def argv_startup_project_root do
    case Application.fetch_env(:minga, :cli_restart_override) do
      {:ok, {:override, _override}} -> startup_project_root()
      _other -> argv_startup_project_root(&argv/0)
    end
  end

  @spec argv_startup_project_root((-> [String.t()])) :: String.t() | nil
  def argv_startup_project_root(fetch_argv) when is_function(fetch_argv, 0) do
    fetch_argv.()
    |> startup_project_root_from_args()
  rescue
    error ->
      log_argv_startup_project_root_failure({error, __STACKTRACE__})
      nil
  catch
    kind, reason ->
      log_argv_startup_project_root_failure({kind, reason})
      nil
  end

  @doc """
  The launch recorded by `prepare_startup/2`.

  A start that never recorded one came through `main/1` alone, which is a terminal command.
  """
  @spec launch() :: launch()
  def launch do
    case Application.get_env(:minga, :cli_launch) do
      nil -> terminal_launch()
      launch -> launch
    end
  end

  # A relative argument means what the person typed where they typed it: it is resolved against the launch
  # directory, never against the directory the VM happens to run in.
  @spec expand_argument(String.t()) :: String.t()
  defp expand_argument(path), do: Path.expand(path, launch_directory(launch()))

  @typep startup_target :: {:file | :directory, String.t()} | nil

  @spec classify_target(String.t() | nil) :: startup_target()
  defp classify_target(nil), do: nil

  defp classify_target(path) do
    path = expand_argument(path)
    if File.dir?(path), do: {:directory, path}, else: {:file, path}
  end

  # A start by the app passes absolute paths. A relative one can only mean the VM's own directory.
  @spec launch_directory(launch()) :: String.t()
  defp launch_directory({:terminal, directory}), do: directory
  defp launch_directory(:app), do: File.cwd!()

  @doc "Returns the marked project root at or above `directory`, if any."
  @spec directory_startup_project_root(String.t()) :: String.t() | nil
  def directory_startup_project_root(directory) when is_binary(directory) do
    case Minga.Project.Detector.detect_from_directory(directory) do
      {:ok, root, _type} -> root
      :none -> nil
    end
  end

  # A start without a file or folder argument opens the project of the terminal's directory.
  # A start by the app has no directory, so it opens no project.
  @spec launch_startup_project_root(launch()) :: String.t() | nil
  defp launch_startup_project_root({:terminal, directory}) do
    directory_startup_project_root(directory)
  rescue
    error ->
      log_launch_startup_project_root_failure({error, __STACKTRACE__})
      nil
  catch
    kind, reason ->
      log_launch_startup_project_root_failure({kind, reason})
      nil
  end

  defp launch_startup_project_root(:app), do: nil

  @doc "Returns the project root inferred from raw CLI args, if they name a project or file inside a project."
  @spec startup_project_root_from_args([String.t()]) :: String.t() | nil
  def startup_project_root_from_args(args) when is_list(args) do
    case parse_args(args) do
      {:open, path, _flags} -> path |> classify_target() |> detect_startup_project_root()
      {:error, _message} -> nil
    end
  end

  # ── Argument parsing ────────────────────────────────────────────────────────

  @spec parse_args([String.t()], String.t() | nil, flags()) :: parsed()
  defp parse_args([], file, flags), do: {:open, file, flags}

  defp parse_args(["attach", url | rest], nil, flags) when is_binary(url) do
    parse_remote_subcommand(rest, {:attach, url, flags})
  end

  defp parse_args(["attach" | _rest], _file, _flags) do
    {:error, "attach requires an ssh://host/path URL\n\n#{usage()}"}
  end

  defp parse_args(["sessions", url | rest], nil, flags) when is_binary(url) do
    parse_remote_subcommand(rest, {:sessions, url, flags})
  end

  defp parse_args(["sessions" | _rest], _file, _flags) do
    {:error, "sessions requires an ssh://host URL\n\n#{usage()}"}
  end

  defp parse_args(["detach" | rest], nil, flags) do
    parse_remote_subcommand(rest, {:detach, flags})
  end

  defp parse_args(["kill-session", url | rest], nil, flags) when is_binary(url) do
    parse_remote_subcommand(rest, {:kill_session, url, flags})
  end

  defp parse_args(["kill-session" | _rest], _file, _flags) do
    {:error, "kill-session requires an ssh://host/path URL\n\n#{usage()}"}
  end

  defp parse_args(["login", "--manual" | rest], nil, flags) do
    parse_remote_subcommand(rest, {:login, flags})
  end

  defp parse_args(["login" | _rest], _file, _flags) do
    {:error, "login currently requires --manual outside the editor\n\n#{usage()}"}
  end

  defp parse_args(["mcp" | rest], nil, _flags) do
    {:mcp, rest}
  end

  defp parse_args(["remote" | rest], nil, flags) do
    parse_remote_action(rest, flags)
  end

  defp parse_args(["--help" | _], _file, _flags), do: {:error, usage()}
  defp parse_args(["-h" | _], _file, _flags), do: {:error, usage()}
  defp parse_args(["--version" | _], _file, _flags), do: {:error, "minga #{Minga.version()}"}
  defp parse_args(["-v" | _], _file, _flags), do: {:error, "minga #{Minga.version()}"}

  # Accepted and ignored for one release: Minga always starts in the editor (#4057).
  defp parse_args([flag | rest], file, flags) when flag in ["--editor", "--no-context"] do
    deprecated = Enum.reverse([flag | Enum.reverse(flags.deprecated_flags)])
    parse_args(rest, file, %{flags | deprecated_flags: deprecated})
  end

  defp parse_args(["--headless" | rest], file, flags) do
    parse_args(rest, file, %{flags | headless: true})
  end

  defp parse_args(["--sname", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--sname requires a node name argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--sname", name | rest], file, flags) when is_binary(name) and name != "" do
    parse_args(rest, file, %{flags | node_name: name, short_name: true})
  end

  defp parse_args(["--sname"], _file, _flags) do
    {:error, "--sname requires a node name argument\n\n#{usage()}"}
  end

  defp parse_args(["--name", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--name requires a node name argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--name", name | rest], file, flags) when is_binary(name) and name != "" do
    parse_args(rest, file, %{flags | node_name: name, short_name: false})
  end

  defp parse_args(["--name"], _file, _flags) do
    {:error, "--name requires a node name argument\n\n#{usage()}"}
  end

  defp parse_args(["--cookie" | _rest], _file, _flags) do
    {:error,
     "--cookie is unsafe because command-line arguments can leak through shell history and process listings. Use --cookie-file <path> or MINGA_COOKIE instead.\n\n#{usage()}"}
  end

  defp parse_args(["--cookie-file", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--cookie-file requires a path argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--cookie-file", path | rest], file, flags)
       when is_binary(path) and path != "" do
    parse_args(rest, file, %{flags | cookie_file: expand_argument(path)})
  end

  defp parse_args(["--cookie-file"], _file, _flags) do
    {:error, "--cookie-file requires a path argument\n\n#{usage()}"}
  end

  defp parse_args(["--host", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--host requires an IP address argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--host", host | rest], file, flags) when is_binary(host) and host != "" do
    case parse_gateway_ip(host) do
      {:ok, _ip} -> parse_args(rest, file, %{flags | gateway_host: host})
      {:error, _reason} -> {:error, "--host requires a valid IP address\n\n#{usage()}"}
    end
  end

  defp parse_args(["--host"], _file, _flags) do
    {:error, "--host requires an IP address argument\n\n#{usage()}"}
  end

  defp parse_args(["--port", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--port requires a numeric argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--port", value | rest], file, flags) when is_binary(value) do
    case parse_port(value) do
      {:ok, port} -> parse_args(rest, file, %{flags | gateway_port: port})
      :error -> {:error, "--port requires a TCP port between 1 and 65535\n\n#{usage()}"}
    end
  end

  defp parse_args(["--port"], _file, _flags) do
    {:error, "--port requires a numeric argument\n\n#{usage()}"}
  end

  defp parse_args(["--config", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--config requires a path argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--config", "" | _], _file, _flags) do
    {:error, "--config requires a non-empty path argument\n\n#{usage()}"}
  end

  defp parse_args(["--config", path | rest], file, flags) when is_binary(path) do
    parse_args(rest, file, %{flags | config_file: expand_argument(path)})
  end

  defp parse_args(["--config"], _file, _flags) do
    {:error, "--config requires a path argument\n\n#{usage()}"}
  end

  defp parse_args(["--debug-log", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--debug-log requires a path argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["--debug-log", "" | _], _file, _flags) do
    {:error, "--debug-log requires a non-empty path argument\n\n#{usage()}"}
  end

  defp parse_args(["--debug-log", path | rest], file, flags) when is_binary(path) do
    parse_args(rest, file, %{flags | debug_log: expand_argument(path)})
  end

  defp parse_args(["--debug-log"], _file, _flags) do
    {:error, "--debug-log requires a path argument\n\n#{usage()}"}
  end

  defp parse_args(["-D", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "-D requires a path argument, not a flag\n\n#{usage()}"}
  end

  defp parse_args(["-D", "" | _], _file, _flags) do
    {:error, "-D requires a non-empty path argument\n\n#{usage()}"}
  end

  defp parse_args(["-D", path | rest], file, flags) when is_binary(path) do
    parse_args(rest, file, %{flags | debug_log: expand_argument(path)})
  end

  defp parse_args(["-D"], _file, _flags) do
    {:error, "-D requires a path argument\n\n#{usage()}"}
  end

  defp parse_args(["--minimal" | rest], file, flags) do
    parse_args(rest, file, %{flags | minimal: true})
  end

  defp parse_args(["--mcp-server=" <> value | rest], file, flags) do
    parse_mcp_server_flag(value, rest, file, flags)
  end

  defp parse_args(["--mcp-server", <<"--", _::binary>> | _], _file, _flags) do
    {:error, "--mcp-server requires one of: off, read_only, sessions\n\n#{usage()}"}
  end

  defp parse_args(["--mcp-server", value | rest], file, flags) when is_binary(value) do
    parse_mcp_server_flag(value, rest, file, flags)
  end

  defp parse_args(["--mcp-server"], _file, _flags) do
    {:error, "--mcp-server requires one of: off, read_only, sessions\n\n#{usage()}"}
  end

  defp parse_args(["--safe" | rest], file, flags) do
    parse_args(rest, file, %{flags | safe_mode: true})
  end

  defp parse_args(["-Q" | rest], file, flags) do
    parse_args(rest, file, %{flags | safe_mode: true})
  end

  defp parse_args([<<"--", _::binary>> = flag | _], _file, _flags) do
    {:error, "unknown flag: #{flag}\n\n#{usage()}"}
  end

  defp parse_args([file_path | rest], _file, flags) do
    parse_args(rest, file_path, flags)
  end

  @spec parse_remote_subcommand([String.t()], parsed()) :: parsed()
  defp parse_remote_subcommand([], action), do: action

  defp parse_remote_subcommand([flag | _rest], _action),
    do: {:error, "unexpected argument for remote subcommand: #{flag}\n\n#{usage()}"}

  @spec parse_mcp_server_flag(String.t(), [String.t()], String.t() | nil, flags()) :: parsed()
  defp parse_mcp_server_flag("off", rest, file, flags),
    do: parse_args(rest, file, %{flags | mcp_server: :off})

  defp parse_mcp_server_flag("read_only", rest, file, flags),
    do: parse_args(rest, file, %{flags | mcp_server: :read_only})

  defp parse_mcp_server_flag("sessions", rest, file, flags),
    do: parse_args(rest, file, %{flags | mcp_server: :sessions})

  defp parse_mcp_server_flag(value, _rest, _file, _flags) do
    {:error,
     "invalid --mcp-server mode #{inspect(value)}: expected off, read_only, or sessions\n\n#{usage()}"}
  end

  @spec parse_remote_action([String.t()], flags()) :: parsed()
  defp parse_remote_action(["setup", target | rest], flags) when is_binary(target) do
    case parse_remote_setup_opts(rest, []) do
      {:ok, opts} -> {:remote, {:setup, target, opts}, flags}
      {:error, message} -> {:error, "#{message}\n\n#{usage()}"}
    end
  end

  defp parse_remote_action(["setup" | _rest], _flags) do
    {:error, "remote setup requires an ssh target (e.g. user@host)\n\n#{usage()}"}
  end

  defp parse_remote_action(["status"], flags) do
    {:remote, {:status, nil, []}, flags}
  end

  defp parse_remote_action(["status", host], flags) when is_binary(host) do
    if String.starts_with?(host, "-") do
      {:error, "unknown option for remote status: #{host}\n\n#{usage()}"}
    else
      {:remote, {:status, host, []}, flags}
    end
  end

  defp parse_remote_action(["status", _host, extra | _rest], _flags) do
    {:error, "unexpected argument for remote status: #{extra}\n\n#{usage()}"}
  end

  defp parse_remote_action(["upgrade", target | rest], flags) when is_binary(target) do
    case parse_remote_upgrade_opts(rest, []) do
      {:ok, opts} -> {:remote, {:upgrade, target, opts}, flags}
      {:error, message} -> {:error, "#{message}\n\n#{usage()}"}
    end
  end

  defp parse_remote_action(["upgrade" | _rest], _flags) do
    {:error, "remote upgrade requires a host or ssh target\n\n#{usage()}"}
  end

  defp parse_remote_action(["restart", target], flags) when is_binary(target) do
    {:remote, {:restart, target, []}, flags}
  end

  defp parse_remote_action(["restart" | _rest], _flags) do
    {:error, "remote restart requires a host or ssh target\n\n#{usage()}"}
  end

  defp parse_remote_action(["stop", target], flags) when is_binary(target) do
    {:remote, {:stop, target, []}, flags}
  end

  defp parse_remote_action(["stop" | _rest], _flags) do
    {:error, "remote stop requires a host or ssh target\n\n#{usage()}"}
  end

  defp parse_remote_action(["logs", target | rest], flags) when is_binary(target) do
    case parse_remote_logs_opts(rest, []) do
      {:ok, opts} -> {:remote, {:logs, target, opts}, flags}
      {:error, message} -> {:error, "#{message}\n\n#{usage()}"}
    end
  end

  defp parse_remote_action(["logs" | _rest], _flags) do
    {:error, "remote logs requires a host or ssh target\n\n#{usage()}"}
  end

  defp parse_remote_action([unknown | _rest], _flags) do
    {:error,
     "unknown remote subcommand: #{unknown} (expected setup, status, upgrade, restart, stop, or logs)\n\n#{usage()}"}
  end

  defp parse_remote_action([], _flags) do
    {:error,
     "remote requires a subcommand (setup, status, upgrade, restart, stop, or logs)\n\n#{usage()}"}
  end

  @spec parse_remote_setup_opts([String.t()], keyword()) ::
          {:ok, keyword()} | {:error, String.t()}
  defp parse_remote_setup_opts([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_remote_setup_opts(["--version", value | rest], acc) when value != "" do
    parse_remote_setup_opts(rest, [{:version, value} | acc])
  end

  defp parse_remote_setup_opts(["--archive", value | rest], acc) when value != "" do
    parse_remote_setup_opts(rest, [{:archive, expand_argument(value)} | acc])
  end

  defp parse_remote_setup_opts(["--sha256", value | rest], acc) when value != "" do
    parse_remote_setup_opts(rest, [{:sha256, value} | acc])
  end

  defp parse_remote_setup_opts(["--ip", value | rest], acc) when value != "" do
    parse_remote_setup_opts(rest, [{:ip, value} | acc])
  end

  defp parse_remote_setup_opts(["--name", value | rest], acc) when value != "" do
    parse_remote_setup_opts(rest, [{:name, value} | acc])
  end

  defp parse_remote_setup_opts([flag | _rest], _acc) do
    {:error, "invalid or incomplete option for remote setup: #{flag}"}
  end

  @spec parse_remote_upgrade_opts([String.t()], keyword()) ::
          {:ok, keyword()} | {:error, String.t()}
  defp parse_remote_upgrade_opts([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_remote_upgrade_opts(["--now" | rest], acc) do
    parse_remote_upgrade_opts(rest, [{:now?, true} | acc])
  end

  defp parse_remote_upgrade_opts(["--version", value | rest], acc) when value != "" do
    parse_remote_upgrade_opts(rest, [{:version, value} | acc])
  end

  defp parse_remote_upgrade_opts(["--archive", value | rest], acc) when value != "" do
    parse_remote_upgrade_opts(rest, [{:archive, expand_argument(value)} | acc])
  end

  defp parse_remote_upgrade_opts(["--sha256", value | rest], acc) when value != "" do
    parse_remote_upgrade_opts(rest, [{:sha256, value} | acc])
  end

  defp parse_remote_upgrade_opts([flag | _rest], _acc) do
    {:error, "invalid or incomplete option for remote upgrade: #{flag}"}
  end

  @spec parse_remote_logs_opts([String.t()], keyword()) ::
          {:ok, keyword()} | {:error, String.t()}
  defp parse_remote_logs_opts([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_remote_logs_opts(["-f" | rest], acc),
    do: parse_remote_logs_opts(rest, [{:follow?, true} | acc])

  defp parse_remote_logs_opts(["--follow" | rest], acc),
    do: parse_remote_logs_opts(rest, [{:follow?, true} | acc])

  defp parse_remote_logs_opts([flag, value | rest], acc) when flag in ["-n", "--lines"] do
    case Integer.parse(value) do
      {lines, ""} when lines > 0 ->
        parse_remote_logs_opts(rest, [{:lines, lines} | acc])

      _other ->
        {:error, "#{flag} requires a positive integer"}
    end
  end

  defp parse_remote_logs_opts([flag | _rest], _acc) do
    {:error, "invalid or incomplete option for remote logs: #{flag}"}
  end

  # ── Launch helpers ──────────────────────────────────────────────────────────

  @spec launch(flags(), startup_target()) :: :ok
  defp launch(%{headless: true} = flags, _target) do
    auth_token = gateway_auth_token()

    with {:ok, port} <- gateway_port(flags),
         {:ok, ip} <- gateway_ip(flags) do
      start_headless_gateway(port, ip, auth_token)
    else
      {:error, message} -> abort_startup(message)
    end
  end

  defp launch(%{headless: false}, target) do
    case publish_local_control_endpoint() do
      :ok ->
        log_startup(target)

      {:error, message} ->
        abort_startup(message)
    end
  end

  @spec log_startup(startup_target()) :: :ok
  defp log_startup(nil), do: Minga.Log.debug(:editor, "Starting with empty buffer")

  defp log_startup({:directory, path}), do: Minga.Log.debug(:editor, "Opening project: #{path}")
  defp log_startup({:file, path}), do: Minga.Log.debug(:editor, "Opening file: #{path}")

  @spec start_headless_gateway(pos_integer(), :inet.ip_address(), String.t() | nil) :: :ok
  defp start_headless_gateway(port, ip, auth_token) do
    case MingaAgent.Runtime.start_gateway(port: port, ip: ip, auth_token: auth_token) do
      {:ok, _pid} ->
        Minga.Log.info(:agent, "Headless Gateway listening on #{:inet.ntoa(ip)}:#{port}")
        MingaAgent.ModelDiscovery.preload()

      {:error, {:already_started, _pid}} ->
        Minga.Log.info(:agent, "Headless Gateway already running on #{:inet.ntoa(ip)}:#{port}")
        MingaAgent.ModelDiscovery.preload()

      {:error, reason} ->
        abort_startup("Failed to start Gateway: #{inspect(reason)}")
    end

    :ok
  end

  @spec maybe_start_debug_log(flags()) :: :ok | {:error, String.t()}
  defp maybe_start_debug_log(%{debug_log: nil}), do: :ok

  defp maybe_start_debug_log(%{debug_log: path}) when is_binary(path) do
    case Minga.DebugLog.start(path) do
      {:ok, _pid} ->
        :ok

      {:error, {:debug_log_unwritable, ^path, reason}} ->
        {:error, debug_log_error(path, reason)}

      {:error, {:debug_log_init_failed, ^path, reason}} ->
        {:error, debug_log_init_error(path, reason)}

      {:error, {:debug_log_init_failed, ^path, reason, {:close_failed, close_reason}}} ->
        {:error, debug_log_init_error(path, reason, close_reason)}

      {:error, {:debug_log_already_started, existing_path, ^path}} ->
        {:error, "Debug log is already writing to #{existing_path}, not #{path}"}

      {:error, reason} ->
        {:error, "Failed to start debug log #{path}: #{inspect(reason)}"}
    end
  end

  @spec debug_log_error(String.t(), term()) :: String.t()
  defp debug_log_error(path, reason) do
    "Debug log path is not writable: #{path} (#{inspect(reason)})"
  end

  @spec debug_log_init_error(String.t(), term(), term() | nil) :: String.t()
  defp debug_log_init_error(path, reason, close_reason \\ nil) do
    message = "Debug log could not initialize at #{path}: #{inspect(reason)}"

    if close_reason == nil do
      message
    else
      "#{message} (cleanup failed: #{inspect(close_reason)})"
    end
  end

  @spec maybe_start_distribution(flags()) :: :ok | {:error, String.t()}
  defp maybe_start_distribution(%{headless: true} = flags) do
    case ensure_distribution_started(:server, flags) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Failed to start Erlang distribution for headless mode: #{reason}"}
    end
  end

  defp maybe_start_distribution(flags) do
    case Minga.Distribution.Config.load() do
      [] -> :ok
      servers -> maybe_start_configured_distribution(:client, flags, servers)
    end
  end

  @spec maybe_start_remote_action_distribution(CLI.remote_action(), flags()) ::
          :ok | {:error, String.t()}
  defp maybe_start_remote_action_distribution({action, _target, _opts}, flags)
       when action in [:status, :upgrade] do
    case Minga.Distribution.Config.load() do
      [] ->
        case distribution_cookie(flags) do
          {:ok, _cookie} -> maybe_start_terminal_distribution(flags)
          {:error, _reason} -> :ok
        end

      servers ->
        maybe_start_configured_distribution(:control, flags, servers)
    end
  end

  defp maybe_start_remote_action_distribution(_action, _flags), do: :ok

  @spec maybe_start_configured_distribution(
          :client | :control,
          flags(),
          [Minga.Distribution.Config.server_entry()]
        ) :: :ok | {:error, String.t()}
  defp maybe_start_configured_distribution(role, flags, servers) do
    case distribution_cookie(flags) do
      {:ok, _cookie} ->
        ensure_distribution_started(role, flags)

      {:error, _reason} ->
        start_configured_distribution_fallback(role, flags, servers)
    end
  end

  @spec start_configured_distribution_fallback(
          :client | :control,
          flags(),
          [Minga.Distribution.Config.server_entry()]
        ) :: :ok | {:error, String.t()}
  defp start_configured_distribution_fallback(role, flags, servers) do
    name = distribution_node_name(role, flags)
    mode = if flags.short_name, do: :shortnames, else: :longnames

    cond do
      System.get_env("MINGA_RANDOM_RELEASE_COOKIE") == "1" and
          Cookie.valid?(System.get_env("RELEASE_COOKIE") || "") ->
        cookie = System.fetch_env!("RELEASE_COOKIE")
        start_configured_node(name, mode, cookie, true)

      :init.get_argument(:setcookie) == :error ->
        cookie = servers |> hd() |> Map.fetch!(:cookie) |> Atom.to_string()
        start_configured_node(name, mode, cookie, false)

      true ->
        {:error,
         "Erlang distribution requires an explicit strong MINGA_COOKIE, RELEASE_COOKIE, or --cookie-file"}
    end
  end

  @spec start_configured_node(atom(), :shortnames | :longnames, String.t(), boolean()) ::
          :ok | {:error, String.t()}
  defp start_configured_node(name, mode, cookie, preloaded?) do
    result =
      if preloaded? do
        start_node_with_cookie(name, mode, cookie)
      else
        case start_node_if_needed(name, mode) do
          :ok -> :ok
          {:ok, _pid} = ok -> ok
          error -> error
        end
      end

    case result do
      :ok ->
        :ok

      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        {:error, "Failed to start Erlang distribution node #{name}: #{inspect(reason)}"}
    end
  end

  @spec maybe_start_remote_distribution(flags()) :: :ok | {:error, String.t()}
  defp maybe_start_remote_distribution(flags) do
    case ensure_distribution_started(:client, flags) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Failed to start Erlang distribution for remote attach: #{reason}"}
    end
  end

  @spec maybe_start_terminal_distribution(flags()) :: :ok | {:error, String.t()}
  defp maybe_start_terminal_distribution(flags) do
    case ensure_distribution_started(:control, flags) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Failed to start Erlang distribution for terminal command: #{reason}"}
    end
  end

  @spec ensure_distribution_started(:server | :client | :control, flags()) ::
          :ok | {:error, String.t()}
  defp ensure_distribution_started(role, flags) do
    name = distribution_node_name(role, flags)
    mode = if flags.short_name, do: :shortnames, else: :longnames

    with :ok <- maybe_pin_dist_interface(role),
         {:ok, cookie} <- distribution_cookie(flags) do
      case start_node_with_cookie(name, mode, cookie) do
        :ok ->
          log_distribution_result(:ok, name)
          :ok

        {:ok, _pid} = result ->
          log_distribution_result(result, name)
          :ok

        {:error, reason} = result ->
          log_distribution_result(result, name)
          {:error, inspect(reason)}
      end
    end
  end

  @doc "Starts Erlang distribution after verifying that the strong cookie was installed before VM startup."
  @spec start_node_with_cookie(atom(), :shortnames | :longnames, String.t()) ::
          :ok | {:ok, pid()} | {:error, term()}
  def start_node_with_cookie(name, mode, cookie) do
    start_node_with_cookie(name, mode, cookie, &start_node_if_needed/2)
  end

  @doc "Starts Erlang distribution with an injected node starter after verifying the preloaded cookie."
  @spec start_node_with_cookie(
          atom(),
          :shortnames | :longnames,
          String.t(),
          (atom(), :shortnames | :longnames -> :ok | {:ok, pid()} | {:error, term()})
        ) :: :ok | {:ok, pid()} | {:error, term()}
  def start_node_with_cookie(name, mode, cookie, starter) do
    start_node_with_cookie(name, mode, cookie, starter, &distribution_cookie_preloaded/1)
  end

  @doc "Starts Erlang distribution with injected node-start and cookie-preflight functions."
  @spec start_node_with_cookie(
          atom(),
          :shortnames | :longnames,
          String.t(),
          (atom(), :shortnames | :longnames -> :ok | {:ok, pid()} | {:error, term()}),
          (atom() -> :ok | {:error, String.t()})
        ) :: :ok | {:ok, pid()} | {:error, term()}
  def start_node_with_cookie(name, mode, cookie, starter, cookie_preflight) do
    with {:ok, cookie_atom} <- validate_distribution_cookie(cookie),
         :ok <- cookie_preflight.(cookie_atom) do
      starter.(name, mode)
    end
  end

  @spec distribution_cookie_preloaded(atom()) :: :ok | {:error, String.t()}
  defp distribution_cookie_preloaded(cookie) do
    if Node.alive?() do
      compare_distribution_cookie(Node.get_cookie(), cookie)
    else
      compare_distribution_cookie_argument(:init.get_argument(:setcookie), cookie)
    end
  end

  @spec compare_distribution_cookie_argument(term(), atom()) :: :ok | {:error, String.t()}
  defp compare_distribution_cookie_argument({:ok, [[value]]}, cookie) do
    compare_distribution_cookie(List.to_string(value), cookie)
  end

  defp compare_distribution_cookie_argument(_argument, _cookie) do
    {:error,
     "Erlang distribution cookie was not installed before VM startup; set RELEASE_COOKIE or start the VM with -setcookie"}
  end

  @spec compare_distribution_cookie(atom() | String.t(), atom()) :: :ok | {:error, String.t()}
  defp compare_distribution_cookie(actual, expected) when is_atom(actual) do
    compare_distribution_cookie(Atom.to_string(actual), expected)
  end

  defp compare_distribution_cookie(actual, expected) do
    if actual == Atom.to_string(expected) do
      :ok
    else
      {:error, "Erlang distribution cookie does not match the cookie installed at VM startup"}
    end
  end

  @spec maybe_pin_dist_interface(:server | :client | :control) :: :ok | {:error, String.t()}
  defp maybe_pin_dist_interface(:server) do
    case System.get_env("MINGA_DIST_INTERFACE") do
      nil -> :ok
      "" -> :ok
      ip -> pin_dist_interface_ip(ip)
    end
  end

  defp maybe_pin_dist_interface(_role), do: :ok

  @spec pin_dist_interface_ip(String.t()) :: :ok | {:error, String.t()}
  defp pin_dist_interface_ip(ip) do
    case :inet.parse_address(String.to_charlist(String.trim(ip))) do
      {:ok, {0, 0, 0, 0}} ->
        {:error, "MINGA_DIST_INTERFACE must be a private IP, not 0.0.0.0"}

      {:ok, {0, 0, 0, 0, 0, 0, 0, 0}} ->
        {:error, "MINGA_DIST_INTERFACE must be a private IP, not ::"}

      {:ok, tuple} ->
        :application.set_env(:kernel, :inet_dist_use_interface, tuple)
        :ok

      {:error, :einval} ->
        {:error, "MINGA_DIST_INTERFACE is not a valid IP address: #{ip}"}
    end
  end

  @spec start_node_if_needed(atom(), :shortnames | :longnames) ::
          :ok | {:ok, pid()} | {:error, term()}
  defp start_node_if_needed(name, mode) do
    if Node.alive?(), do: :ok, else: Node.start(name, name_domain: mode)
  end

  @spec distribution_node_name(:server | :client | :control, flags()) :: atom()
  defp distribution_node_name(_role, %{node_name: name}) when is_binary(name) do
    distribution_atom(name)
  end

  defp distribution_node_name(role, flags) do
    prefix =
      case role do
        :server -> "minga_server"
        :client -> "minga_client"
        :control -> "minga_control_#{:os.getpid()}"
      end

    hostname = hostname(flags.short_name)
    distribution_atom("#{prefix}@#{hostname}")
  end

  @spec hostname(boolean()) :: String.t()
  defp hostname(short_name?) do
    {:ok, name} = :inet.gethostname()
    format_hostname(name, short_name?)
  rescue
    error in MatchError ->
      abort_startup("Failed to resolve local hostname: #{inspect(error.term)}")
  end

  @spec format_hostname(charlist(), boolean()) :: String.t()
  defp format_hostname(name, true), do: name |> List.to_string() |> String.split(".") |> hd()
  defp format_hostname(name, false), do: List.to_string(name)

  @spec distribution_cookie(flags()) :: {:ok, String.t()} | {:error, String.t()}
  def distribution_cookie(%{cookie_file: path}) when is_binary(path), do: read_cookie_file(path)
  def distribution_cookie(%{cookie: cookie}) when is_binary(cookie), do: {:ok, cookie}

  def distribution_cookie(_flags) do
    case System.get_env("MINGA_COOKIE") do
      cookie when is_binary(cookie) and cookie != "" -> {:ok, cookie}
      _missing -> release_distribution_cookie()
    end
  end

  @spec release_distribution_cookie() :: {:ok, String.t()} | {:error, String.t()}
  defp release_distribution_cookie do
    if System.get_env("MINGA_RANDOM_RELEASE_COOKIE") == "1" do
      missing_distribution_cookie()
    else
      explicit_release_distribution_cookie()
    end
  end

  @spec explicit_release_distribution_cookie() :: {:ok, String.t()} | {:error, String.t()}
  defp explicit_release_distribution_cookie do
    case System.get_env("RELEASE_COOKIE") do
      cookie when is_binary(cookie) and cookie != "" -> {:ok, cookie}
      _missing -> missing_distribution_cookie()
    end
  end

  @spec missing_distribution_cookie() :: {:error, String.t()}
  defp missing_distribution_cookie do
    {:error,
     "Erlang distribution requires an explicit strong MINGA_COOKIE, RELEASE_COOKIE, or --cookie-file"}
  end

  @spec validate_distribution_cookie(String.t()) :: {:ok, atom()} | {:error, String.t()}
  defp validate_distribution_cookie(cookie) do
    case Cookie.to_atom(cookie) do
      {:ok, atom} ->
        {:ok, atom}

      {:error, :weak_or_invalid} ->
        {:error,
         "Erlang distribution cookie must be at least 32 bytes and contain only letters, numbers, dot, underscore, at, or hyphen"}
    end
  end

  @spec distribution_atom(String.t()) :: atom()
  defp distribution_atom(value) when is_binary(value) do
    if Regex.match?(~r/^[A-Za-z0-9_.@-]+$/, value) do
      :erlang.binary_to_atom(value, :utf8)
    else
      raise ArgumentError, "invalid Erlang distribution atom: #{inspect(value)}"
    end
  end

  @spec read_cookie_file(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp read_cookie_file(path) do
    case Cookie.read_file(path) do
      {:ok, cookie} ->
        {:ok, cookie}

      {:error, reason} ->
        {:error, "Failed to read Erlang cookie file #{path}: #{inspect(reason)}"}
    end
  end

  @spec log_distribution_result(:ok | {:ok, pid()} | {:error, term()}, atom()) :: :ok
  defp log_distribution_result(:ok, _name) do
    Minga.Log.debug(:distribution, "Distribution already running as #{Node.self()}")
  end

  defp log_distribution_result({:ok, _pid}, name) do
    Minga.Log.info(:distribution, "Started Erlang distribution node #{name}")
  end

  defp log_distribution_result({:error, reason}, name) do
    Minga.Log.warning(
      :distribution,
      "Failed to start Erlang distribution node #{name}: #{inspect(reason)}"
    )
  end

  @spec gateway_port(flags()) :: {:ok, pos_integer()} | {:error, String.t()}
  def gateway_port(%{gateway_port: port}) when is_integer(port), do: {:ok, port}

  def gateway_port(%{gateway_port_env: value}) when is_binary(value), do: env_gateway_port(value)

  def gateway_port(_flags) do
    case System.get_env("MINGA_GATEWAY_PORT") do
      nil -> {:ok, @default_gateway_port}
      value -> env_gateway_port(value)
    end
  end

  @spec gateway_ip(flags()) :: {:ok, :inet.ip_address()} | {:error, String.t()}
  defp gateway_ip(%{gateway_host: host}) when is_binary(host) do
    case parse_gateway_ip(host) do
      {:ok, ip} -> {:ok, ip}
      {:error, _reason} -> {:error, "--host requires a valid IP address"}
    end
  end

  defp gateway_ip(_flags) do
    case System.get_env("MINGA_GATEWAY_HOST") do
      nil -> {:ok, {127, 0, 0, 1}}
      host -> parse_gateway_env_ip(host)
    end
  end

  @spec parse_gateway_ip(String.t()) :: {:ok, :inet.ip_address()} | {:error, :einval}
  defp parse_gateway_ip(host), do: :inet.parse_address(String.to_charlist(host))

  @spec parse_gateway_env_ip(String.t()) :: {:ok, :inet.ip_address()} | {:error, String.t()}
  defp parse_gateway_env_ip(host) do
    case parse_gateway_ip(host) do
      {:ok, ip} -> {:ok, ip}
      {:error, _reason} -> {:error, "MINGA_GATEWAY_HOST must be a valid IP address"}
    end
  end

  @spec gateway_auth_token() :: String.t() | nil
  defp gateway_auth_token, do: System.get_env("MINGA_GATEWAY_TOKEN")

  @spec env_gateway_port(String.t()) :: {:ok, pos_integer()} | {:error, String.t()}
  defp env_gateway_port(value) do
    case parse_port(value) do
      {:ok, port} -> {:ok, port}
      :error -> {:error, "MINGA_GATEWAY_PORT must be a TCP port between 1 and 65535"}
    end
  end

  @spec parse_port(String.t()) :: {:ok, pos_integer()} | :error
  defp parse_port(value) do
    case Integer.parse(value) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> :error
    end
  end

  @spec publish_local_control_endpoint() :: :ok | {:error, String.t()}
  defp publish_local_control_endpoint do
    case ControlEndpoint.publish_current_node() do
      :ok ->
        :ok

      {:error, reason} ->
        {:error, "Failed to publish local control endpoint: #{inspect(reason)}"}
    end
  end

  @spec finish_remote_attach() :: :ok | no_return()
  defp finish_remote_attach do
    case CLI.connect_pending_editor_attach() do
      :ok -> :ok
      :none -> :ok
      {:error, message} -> abort_startup(message)
    end
  end

  @spec abort_startup(String.t()) :: no_return()
  defp abort_startup(message) do
    Minga.Log.error(:editor, message)
    Logger.flush()
    flush_debug_log()
    IO.puts(:stderr, message)
    System.stop(1)
    exit({:shutdown, 1})
  end

  @spec flush_debug_log() :: :ok
  defp flush_debug_log do
    case Minga.DebugLog.stop() do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, "Failed to stop debug log before shutdown: #{inspect(reason)}")
    end
  end

  @spec store_startup_flags(flags(), startup_target()) :: :ok
  defp store_startup_flags(flags, target) do
    Application.put_env(:minga, :cli_startup_flags, flags)
    store_startup_project_root(target)
    store_startup_target(target)
    store_debug_log_path(flags.debug_log)
    Minga.SafeMode.put(flags.safe_mode)
    if flags.minimal, do: Application.put_env(:minga, :minimal_mode, true)
    :ok
  end

  @spec store_startup_target(startup_target()) :: :ok
  defp store_startup_target({:directory, path}) do
    Application.delete_env(:minga, :cli_startup_file)
    Application.put_env(:minga, :cli_startup_directory, path)
  end

  defp store_startup_target({:file, path}) do
    Application.put_env(:minga, :cli_startup_file, path)
    Application.delete_env(:minga, :cli_startup_directory)
  end

  defp store_startup_target(nil) do
    Application.delete_env(:minga, :cli_startup_file)
    Application.delete_env(:minga, :cli_startup_directory)
    :ok
  end

  @spec store_startup_project_root(startup_target()) :: :ok
  defp store_startup_project_root(target) do
    root =
      case {target, Application.fetch_env(:minga, :cli_restart_override)} do
        {nil, {:ok, {:override, nil}}} -> nil
        {{:directory, path}, {:ok, {:override, {:directory, path}}}} -> path
        {nil, _other} -> launch_startup_project_root(launch())
        {explicit, _other} -> detect_startup_project_root(explicit)
      end

    case root do
      root when is_binary(root) -> Application.put_env(:minga, :cli_startup_project_root, root)
      nil -> Application.delete_env(:minga, :cli_startup_project_root)
    end
  end

  @spec detect_startup_project_root(startup_target()) :: String.t() | nil
  defp detect_startup_project_root(nil), do: nil

  defp detect_startup_project_root({:directory, path}),
    do: directory_startup_project_root(path) || path

  defp detect_startup_project_root({:file, path}), do: detect_file_project_root(path)

  @spec detect_file_project_root(String.t()) :: String.t() | nil
  defp detect_file_project_root(path) do
    case Minga.Project.Detector.detect(path) do
      {:ok, root, _type} -> root
      :none -> nil
    end
  end

  @spec log_argv_startup_project_root_failure(term()) :: :ok
  defp log_argv_startup_project_root_failure(reason) do
    Minga.Log.warning(
      :editor,
      "Could not infer startup project root from argv: #{inspect(reason)}"
    )
  end

  @spec log_launch_startup_project_root_failure(term()) :: :ok
  defp log_launch_startup_project_root_failure(reason) do
    Minga.Log.warning(
      :editor,
      "Could not infer startup project root from the launch directory: #{inspect(reason)}"
    )
  end

  @spec store_debug_log_path(String.t() | nil) :: :ok
  defp store_debug_log_path(nil) do
    Application.delete_env(:minga, :debug_log_path)
    :ok
  end

  defp store_debug_log_path(path) when is_binary(path) do
    Application.put_env(:minga, :debug_log_path, path)
    :ok
  end

  @spec run_mcp_bridge([String.t()]) :: :ok
  defp run_mcp_bridge(mcp_args) do
    case find_mcp_bridge_executable() do
      {:ok, executable} ->
        {output, status} = System.cmd(executable, mcp_args, into: IO.stream(:stdio, :line))
        if is_binary(output) and output != "", do: IO.write(output)
        System.stop(status)
        :ok

      :error ->
        abort_startup("minga-mcp binary not found; run `make native.mcp` or reinstall Minga")
    end
  end

  @doc "Locates the `minga-mcp` executable in priv, bundled Resources/bin, or PATH."
  @spec find_mcp_bridge_executable() :: {:ok, String.t()} | :error
  def find_mcp_bridge_executable do
    priv_dir = Application.app_dir(:minga, "priv")
    priv_candidate = Path.join(priv_dir, "minga-mcp")

    # When running inside Minga.app release (`.../Contents/Resources/release/lib/minga-<ver>/priv`),
    # `Contents/Resources/bin/minga-mcp` also exists as a sibling to `minga`.
    bundle_bin_candidate =
      priv_dir
      |> Path.join("../../../../bin/minga-mcp")
      |> Path.expand()

    cond do
      File.regular?(priv_candidate) ->
        {:ok, priv_candidate}

      File.regular?(bundle_bin_candidate) ->
        {:ok, bundle_bin_candidate}

      exe = System.find_executable("minga-mcp") ->
        {:ok, exe}

      true ->
        :error
    end
  end

  @spec usage() :: String.t()
  defp usage do
    """
    minga #{Minga.version()} -- BEAM-powered modal text editor

    Usage: minga [options] [filename]
           minga mcp [options]
           minga mcp setup [harnesses...] [options]
           minga mcp doctor [options]
           minga attach ssh://[user@]host[:port]/path
           minga sessions ssh://[user@]host[:port]
           minga detach
           minga kill-session ssh://[user@]host[:port]/path
           minga remote <setup|status|upgrade|restart|stop|logs> ...
           minga login --manual

    Options:
      -h, --help             Show this help message
      -v, --version          Show version
      +gui                   Require the platform's native GUI (pass first)
      --config <path>        Use a custom config file instead of the default
      -D, --debug-log <path> Append *Messages* and *Warnings* entries to a crash-safe log
      --minimal              Minimal mode: editor-only, no services/agent (for GIT_EDITOR use)
      -Q, --safe             Safe mode: skip user config, user modules, after hooks, and extensions
      --headless             Start services and agent runtime without a GUI frontend
      --mcp-server <mode>    Enable BEAM MCP server (off, read_only, sessions)
      --name <name@host>     Distributed Erlang long node name
      --sname <name>         Distributed Erlang short node name
      --cookie-file <path>   Read distributed Erlang cookie from a 0600 file
      --host <ip>            Gateway bind IP for headless mode (default: 127.0.0.1)
      --port <port>          Gateway port for headless mode (default: 4820)

    Examples:
      minga                              Open the project in this directory
      minga README.md                    Open file for editing
      minga .                            Open the project: pick up where you left off
      minga lib/                         Open the project above lib/, finding files in lib/
      minga attach ssh://devbox/work/app  Attach to a remote server-side checkout
      minga sessions ssh://devbox         List remote sessions without launching the editor
      minga kill-session ssh://devbox/work/app  Stop the remote session for that checkout
      minga remote setup user@devbox      Install, configure, and start a remote headless daemon
      minga remote status [host]          Show connection, version, API compatibility, and uptime
      minga remote upgrade host [--now]   Drain active turns and upgrade the remote daemon
      minga remote restart|stop|logs host Manage and inspect the remote daemon over SSH
      minga login --manual             Sign in on a headless server by pasting the browser redirect
      RELEASE_COOKIE=$(openssl rand -base64 32 | tr -d '/+=') minga --headless   Start detachable agent server
      minga --config ~/minimal.exs       Use a custom config profile
      minga --safe                       Start with defaults and no user config
      minga -D /tmp/minga-debug.log      Persist messages and warnings for crash forensics
    """
  end
end
