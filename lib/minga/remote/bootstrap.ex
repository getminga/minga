defmodule Minga.Remote.Bootstrap do
  @moduledoc "Bootstraps, upgrades, inspects, and controls remote headless Minga hosts over SSH plus the RemoteAPI broker."

  alias Minga.Distribution.Config
  alias Minga.Distribution.ConnectionManager
  alias Minga.Remote.ReleaseResolver
  alias Minga.Remote.Script
  alias Minga.Remote.SessionURL
  alias Minga.Remote.Target
  alias MingaAgent.RemoteAPI.SessionInfo

  @enforce_keys [:server_name, :remote_node, :session_id, :pid, :token, :workdir]
  defstruct [:server_name, :remote_node, :session_id, :pid, :token, :workdir]

  @type attach_result :: %__MODULE__{
          server_name: String.t(),
          remote_node: node(),
          session_id: String.t(),
          pid: pid(),
          token: String.t(),
          workdir: String.t()
        }

  @type session_row ::
          %{
            session_id: String.t(),
            workdir: String.t() | nil,
            status: atom(),
            recent: String.t() | nil
          }
          | %{
              session_id: String.t(),
              availability: :unavailable,
              reason: MingaAgent.SessionListing.unavailable_reason()
            }

  @type ssh_exec_fun :: ([String.t()], String.t(), String.t() | nil -> {String.t(), integer()})

  @type host_status :: %{
          required(:name) => String.t(),
          required(:node) => node(),
          required(:status) => :connected | :disconnected | :upgrade_required,
          required(:local_version) => String.t(),
          optional(:remote_version) => String.t(),
          optional(:remote_api_version) => pos_integer(),
          optional(:compatible?) => boolean(),
          optional(:active_tasks) => non_neg_integer(),
          optional(:session_count) => non_neg_integer(),
          optional(:draining?) => boolean(),
          optional(:uptime_seconds) => non_neg_integer(),
          optional(:reason) => term()
        }

  @default_drain_wait_timeout_ms 35_000

  @doc "Creates or reuses the session for an SSH URL's server-side working directory."
  @spec attach(SessionURL.t()) :: {:ok, attach_result()} | {:error, term()}
  def attach(%SessionURL{} = url) do
    with :ok <- ensure_daemon(url),
         {:ok, remote_node} <- connect_remote_node(url),
         {:ok, info} <-
           erpc(remote_node, MingaAgent.RemoteAPI, :start_or_get_for_workdir, [url.path]) do
      {:ok,
       %__MODULE__{
         server_name: SessionURL.server_name(url),
         remote_node: remote_node,
         session_id: info.session_id,
         pid: info.pid,
         token: info.token,
         workdir: url.path
       }}
    end
  end

  @doc "Lists remote sessions for a host URL."
  @spec sessions(SessionURL.t()) :: {:ok, [session_row()]} | {:error, term()}
  def sessions(%SessionURL{} = url) do
    with :ok <- ensure_daemon(url),
         {:ok, remote_node} <- connect_remote_node(url),
         {:ok, sessions} <- erpc(remote_node, MingaAgent.RemoteAPI, :list_sessions, []) do
      session_rows(sessions)
    end
  end

  @doc false
  @spec session_rows(term()) :: {:ok, [session_row()]} | {:error, :unsupported_session_listing}
  def session_rows(sessions) do
    with {:ok, normalized} <- SessionInfo.normalize_all(sessions) do
      {:ok, Enum.map(normalized, &session_row/1)}
    end
  end

  @doc "Stops the stable session for an SSH URL's server-side working directory."
  @spec kill_session(SessionURL.t()) :: :ok | {:error, term()}
  def kill_session(%SessionURL{} = url) do
    with :ok <- ensure_daemon(url),
         {:ok, remote_node} <- connect_remote_node(url) do
      erpc_result(remote_node, MingaAgent.RemoteAPI, :stop_workdir_session, [url.path])
    end
  end

  @doc """
  Bootstraps and starts a headless Minga daemon on a remote host over SSH and registers it in `servers.exs`.
  """
  @spec setup(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def setup(target_input, opts \\ []) when is_binary(target_input) and is_list(opts) do
    config_path = Keyword.get(opts, :config_path)

    with {:ok, target} <- Target.resolve(target_input, config_path),
         {:ok, probe} <- probe_host(target, opts),
         :ok <- validate_setup_ownership(probe),
         {:ok, private_ip} <- resolve_private_ip(probe, opts),
         {:ok, release} <- ReleaseResolver.resolve(probe, opts),
         {:ok, handshake} <- run_bootstrap(target, probe, release, private_ip, :setup, opts),
         server_name = Keyword.get(opts, :name) || target.server_name,
         entry = %{name: server_name, node: handshake.node, cookie: handshake.cookie},
         :ok <- upsert_server_entry(config_path, entry) do
      {:ok,
       %{
         server_name: server_name,
         node: handshake.node,
         version: handshake.version,
         remote_api_version: handshake.remote_api_version,
         private_ip: private_ip,
         os: probe.os
       }}
    end
  end

  @doc """
  Inspects connection, version compatibility, active agent tasks, and uptime for one or all configured hosts.
  """
  @spec status(String.t() | nil, keyword()) :: {:ok, [host_status()]} | {:error, term()}
  def status(host_input \\ nil, opts \\ []) when is_list(opts) do
    config_path = Keyword.get(opts, :config_path)

    case host_input do
      nil ->
        with {:ok, entries} <- load_config_entries(config_path) do
          {:ok, Enum.map(entries, &inspect_server_entry(&1, opts))}
        end

      host when is_binary(host) ->
        status_for_host(host, config_path, opts)
    end
  end

  @spec status_for_host(String.t(), String.t() | nil, keyword()) ::
          {:ok, [host_status()]} | {:error, term()}
  defp status_for_host(host, config_path, opts) do
    with {:ok, target} <- Target.resolve(host, config_path) do
      case target.server_entry do
        nil -> {:error, {:host_not_configured, target.server_name}}
        entry -> {:ok, [inspect_server_entry(entry, opts)]}
      end
    end
  end

  @doc """
  Stages a new release on a remote host, flips `current`, drains active turns, and restarts the daemon cleanly.
  """
  @spec upgrade(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def upgrade(target_input, opts \\ []) when is_binary(target_input) and is_list(opts) do
    config_path = Keyword.get(opts, :config_path)

    with {:ok, target} <- Target.resolve(target_input, config_path),
         :ok <- check_destination(target, opts),
         {:ok, probe} <- probe_host(target, opts),
         :ok <- validate_upgrade_ownership(probe, target.server_entry),
         {:ok, grant} <- upgrade_grant(target, opts),
         :ok <- check_destination(target, opts),
         {:ok, private_ip} <- resolve_upgrade_ip(target, probe, opts),
         {:ok, release} <- ReleaseResolver.resolve(probe, opts),
         :ok <- validate_grant(grant, target, opts),
         {:ok, handshake} <-
           run_bootstrap(
             target,
             probe,
             release,
             private_ip,
             :upgrade,
             Keyword.put(opts, :upgrade_grant, grant)
           ),
         :ok <- validate_grant(grant, target, opts),
         {:ok, drained?} <- drain_before_restart(target, handshake, opts),
         :ok <- check_entry(target, opts),
         :ok <- upgrade_consent(grant),
         :ok <- start_upgrade(target, probe.os, grant, opts),
         server_name =
           if(target.server_entry, do: target.server_entry.name, else: target.server_name),
         entry = %{name: server_name, node: handshake.node, cookie: handshake.cookie},
         :ok <-
           Config.replace(config_path, target.server_entry, entry, fn ->
             upgrade_consent(grant)
           end) do
      {:ok,
       %{
         server_name: server_name,
         node: handshake.node,
         version: handshake.version,
         remote_api_version: handshake.remote_api_version,
         drained?: drained?
       }}
    end
  end

  @doc "Restarts the remote headless daemon over SSH."
  @spec restart(String.t(), keyword()) :: :ok | {:error, term()}
  def restart(target_input, opts \\ []) when is_binary(target_input) and is_list(opts) do
    config_path = Keyword.get(opts, :config_path)

    with {:ok, target} <- Target.resolve(target_input, config_path) do
      run_ssh_script_ok(target, Script.restart_script(), opts)
    end
  end

  @doc "Stops the remote headless daemon over SSH."
  @spec stop(String.t(), keyword()) :: :ok | {:error, term()}
  def stop(target_input, opts \\ []) when is_binary(target_input) and is_list(opts) do
    config_path = Keyword.get(opts, :config_path)

    with {:ok, target} <- Target.resolve(target_input, config_path) do
      run_ssh_script_ok(target, Script.stop_script(), opts)
    end
  end

  @doc "Streams remote daemon logs over SSH."
  @spec logs(String.t(), keyword()) :: :ok | {:error, term()}
  def logs(target_input, opts \\ []) when is_binary(target_input) and is_list(opts) do
    config_path = Keyword.get(opts, :config_path)
    stream_fun = Keyword.get(opts, :stream_ssh_fun, &default_stream_ssh/2)

    with {:ok, target} <- Target.resolve(target_input, config_path) do
      script = Script.logs_script(opts)
      args = append_remote_cmd(Target.ssh_args(target), script)

      case stream_fun.(args, opts) do
        0 -> :ok
        status -> {:error, {:ssh_command_failed, status, "remote logs exited with #{status}"}}
      end
    end
  end

  @doc "Ensures the user daemon is running through SSH."
  @spec ensure_daemon(SessionURL.t()) :: :ok | {:error, term()}
  def ensure_daemon(%SessionURL{} = url) do
    if Application.get_env(:minga, :remote_skip_ssh_bootstrap, false) do
      :ok
    else
      command =
        "systemctl --user start minga-headless.service || { launchctl print \"gui/$(id -u)/com.minga.headless\" >/dev/null 2>&1 || launchctl bootstrap \"gui/$(id -u)\" \"$HOME/Library/LaunchAgents/com.minga.headless.plist\" 2>/dev/null || true; launchctl kickstart \"gui/$(id -u)/com.minga.headless\"; }"

      args = Enum.concat(ssh_args(url), [command])

      case System.cmd("ssh", args, stderr_to_stdout: true) do
        {_output, 0} -> :ok
        {output, status} -> {:error, {:ssh_bootstrap_failed, status, String.trim(output)}}
      end
    end
  end

  @doc "Connects to the conventional or configured distributed node for a remote host."
  @spec connect_remote_node(SessionURL.t()) :: {:ok, node()} | {:error, term()}
  def connect_remote_node(%SessionURL{host: host} = url) do
    with {:ok, target} <- Target.from_session_url(url) do
      connect_target(target, host)
    end
  end

  @spec connect_target(Target.t(), String.t()) :: {:ok, node()} | {:error, term()}
  defp connect_target(target, host) do
    case Application.get_env(:minga, :remote_node_name) do
      name when is_binary(name) ->
        with {:ok, remote_node} <- distribution_atom(name) do
          connect_remote_node(
            remote_node,
            node_connect_attempts(),
            node_connect_retry_interval_ms()
          )
        end

      nil ->
        connect_configured_or_conventional(target, host)
    end
  end

  @spec connect_configured_or_conventional(Target.t(), String.t()) ::
          {:ok, node()} | {:error, term()}
  defp connect_configured_or_conventional(
         %Target{server_entry: %{node: remote_node, cookie: cookie}},
         _host
       ) do
    Node.set_cookie(remote_node, cookie)
    connect_remote_node(remote_node, node_connect_attempts(), node_connect_retry_interval_ms())
  end

  defp connect_configured_or_conventional(_target, host) do
    with {:ok, remote_node} <- distribution_atom("minga_server@#{host}") do
      connect_remote_node(remote_node, node_connect_attempts(), node_connect_retry_interval_ms())
    end
  end

  # ── Private: bootstrap & upgrade helpers ────────────────────────────────────

  @doc "Formats a fail-closed error for a host whose Minga install is managed by an OS package manager."
  @spec format_package_managed_error(map()) :: String.t()
  def format_package_managed_error(%{command: ""}) do
    "Upgrade Minga with the host's package manager and restart the headless service."
  end

  def format_package_managed_error(%{package: :desktop, command: command}) do
    "this remote host has the desktop Minga package installed; keep managing it with your package manager instead of a remote tarball. Upgrade with: #{command}"
  end

  def format_package_managed_error(%{
        package: :headless,
        operation: :setup,
        remove_command: remove_command,
        command: command
      })
      when is_binary(remove_command) and remove_command != "" do
    "a package-managed minga-headless install is already present on this host. Keep managing it with your package manager (#{command}), or run `#{remove_command}` first if you want `minga remote setup` to manage the daemon"
  end

  def format_package_managed_error(%{package: :headless, operation: :setup, command: command}) do
    "a package-managed minga-headless install is already present on this host. Keep managing it with your package manager (#{command}), or remove the package first if you want `minga remote setup` to manage the daemon"
  end

  def format_package_managed_error(%{
        package: :headless,
        remove_command: remove_command,
        command: command
      })
      when is_binary(remove_command) and remove_command != "" do
    "this remote host is managed by an OS package manager; upgrade it with: #{command}. To switch to managed remote upgrades later, run `#{remove_command}` on the host and then `minga remote setup <host>`"
  end

  def format_package_managed_error(%{command: command}) do
    "this remote host is managed by an OS package manager; upgrade it with: #{command}"
  end

  @spec validate_setup_ownership(Script.probe_info()) :: :ok | {:error, term()}
  defp validate_setup_ownership(probe) do
    if Map.get(probe, :package_installed?, false) or
         Map.get(probe, :service_target, :none) == :package_manager do
      info = probe |> Script.package_manager_info() |> Map.put(:operation, :setup)
      {:error, {:package_managed_host, info}}
    else
      :ok
    end
  end

  @spec validate_upgrade_ownership(Script.probe_info(), Config.server_entry() | nil) ::
          :ok | {:error, term()}
  defp validate_upgrade_ownership(probe, entry) do
    case Script.install_ownership(probe) do
      :tarball ->
        :ok

      {:package_manager, info} ->
        info = if entry, do: Map.put(info, :node, entry.node), else: info
        {:error, {:package_managed_host, Map.put(info, :operation, :upgrade)}}

      {:custom_service, exec} ->
        {:error, {:custom_service_host, exec}}

      :unknown ->
        {:error, :unmanaged_remote_host}
    end
  end

  @spec probe_host(Target.t(), keyword()) :: {:ok, Script.probe_info()} | {:error, term()}
  defp probe_host(target, opts) do
    with {:ok, output} <- run_ssh_script(target, Script.probe_script(), nil, opts) do
      Script.parse_probe_output(output)
    end
  end

  @spec resolve_private_ip(Script.probe_info(), keyword()) :: {:ok, String.t()} | {:error, term()}
  defp resolve_private_ip(probe, opts) do
    ip = Keyword.get(opts, :ip) || probe.private_ip

    case ip do
      value when is_binary(value) and value != "" ->
        with {:ok, _tuple} <- Script.format_inet_dist_interface(value) do
          {:ok, String.trim(value)}
        end

      _missing ->
        {:error, :no_private_ip_detected}
    end
  end

  @spec resolve_upgrade_ip(Target.t(), Script.probe_info(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp resolve_upgrade_ip(target, probe, opts) do
    configured_ip =
      case target.server_entry do
        %{node: node} ->
          node |> Atom.to_string() |> String.split("@", parts: 2) |> List.last()

        nil ->
          nil
      end

    # Upgrade replaces the release, not the service's configured bind address.
    resolve_private_ip(%{probe | private_ip: configured_ip || probe.private_ip}, opts)
  end

  @spec run_bootstrap(
          Target.t(),
          Script.probe_info(),
          ReleaseResolver.resolved_release(),
          String.t(),
          :setup | :upgrade,
          keyword()
        ) :: {:ok, Script.handshake()} | {:error, term()}
  defp run_bootstrap(
         target,
         probe,
         %{archive_path: archive_path} = release,
         private_ip,
         mode,
         opts
       )
       when is_binary(archive_path) do
    run_streamed_bootstrap(target, probe, release, archive_path, private_ip, mode, opts)
  end

  defp run_bootstrap(target, probe, release, private_ip, mode, opts) do
    params = bootstrap_params(probe, release, private_ip, mode, :download)

    with {:ok, script} <- Script.bootstrap_script(params) do
      case exec_ssh(target, script, nil, opts) do
        {output, 0} ->
          Script.parse_handshake(output)

        {_output, exit_code} ->
          handle_bootstrap_failure(exit_code, target, probe, release, private_ip, mode, opts)
      end
    end
  end

  @spec handle_bootstrap_failure(
          integer(),
          Target.t(),
          Script.probe_info(),
          ReleaseResolver.resolved_release(),
          String.t(),
          :setup | :upgrade,
          keyword()
        ) :: {:ok, Script.handshake()} | {:error, term()}
  defp handle_bootstrap_failure(exit_code, target, probe, release, private_ip, mode, opts) do
    if exit_code == Script.download_failed_exit_code() do
      fallback_to_local_stream(target, probe, release, private_ip, mode, opts)
    else
      {:error, {:ssh_bootstrap_failed, exit_code, "remote bootstrap failed"}}
    end
  end

  @spec fallback_to_local_stream(
          Target.t(),
          Script.probe_info(),
          ReleaseResolver.resolved_release(),
          String.t(),
          :setup | :upgrade,
          keyword()
        ) :: {:ok, Script.handshake()} | {:error, term()}
  defp fallback_to_local_stream(target, probe, release, private_ip, mode, opts) do
    with {:ok, archive_path} <- ReleaseResolver.download_local(release.url, release.sha256, opts) do
      try do
        with :ok <- validate_grant(opts[:upgrade_grant], target, opts) do
          run_streamed_bootstrap(target, probe, release, archive_path, private_ip, mode, opts)
        end
      after
        File.rm(archive_path)
      end
    end
  end

  @spec run_streamed_bootstrap(
          Target.t(),
          Script.probe_info(),
          ReleaseResolver.resolved_release(),
          String.t(),
          String.t(),
          :setup | :upgrade,
          keyword()
        ) :: {:ok, Script.handshake()} | {:error, term()}
  defp run_streamed_bootstrap(target, probe, release, archive_path, private_ip, mode, opts) do
    params = bootstrap_params(probe, release, private_ip, mode, :stdin)

    with {:ok, script} <- Script.bootstrap_script(params),
         {:ok, output} <- run_ssh_script(target, script, archive_path, opts) do
      Script.parse_handshake(output)
    end
  end

  @spec bootstrap_params(
          Script.probe_info(),
          ReleaseResolver.resolved_release(),
          String.t(),
          :setup | :upgrade,
          :download | :stdin
        ) :: map()
  defp bootstrap_params(probe, release, private_ip, mode, source_mode) do
    %{
      mode: mode,
      os: probe.os,
      version: release.version,
      sha256: release.sha256,
      source_mode: source_mode,
      download_url: release.url,
      private_ip: private_ip,
      home: probe.home,
      data_dir: probe.data_dir,
      config_dir: probe.config_dir,
      state_dir: probe.state_dir
    }
  end

  @spec run_ssh_script_ok(Target.t(), String.t(), keyword()) :: :ok | {:error, term()}
  defp run_ssh_script_ok(target, script, opts) do
    case run_ssh_script(target, script, nil, opts) do
      {:ok, _output} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @spec run_ssh_script(Target.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp run_ssh_script(target, script, stdin_file, opts) do
    case exec_ssh(target, script, stdin_file, opts) do
      {output, 0} -> {:ok, output}
      {output, status} -> {:error, {:ssh_command_failed, status, String.trim(output)}}
    end
  end

  @spec exec_ssh(Target.t(), String.t(), String.t() | nil, keyword()) :: {String.t(), integer()}
  defp exec_ssh(target, script, stdin_file, opts) do
    ssh_args = Target.ssh_args(target)

    case Keyword.get(opts, :ssh_fun) do
      nil ->
        cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)
        default_ssh_exec(ssh_args, script, stdin_file, cmd_fun)

      ssh_fun ->
        ssh_fun.(ssh_args, script, stdin_file)
    end
  end

  @spec default_ssh_exec(
          [String.t()],
          String.t(),
          String.t() | nil,
          (String.t(), [String.t()], keyword() -> {Collectable.t(), non_neg_integer()})
        ) :: {String.t(), integer()}
  defp default_ssh_exec(ssh_args, script, nil, cmd_fun) do
    cmd_fun.("ssh", append_remote_cmd(ssh_args, script), stderr_to_stdout: true)
  end

  defp default_ssh_exec(ssh_args, script, stdin_file, cmd_fun) when is_binary(stdin_file) do
    # OpenSSH joins remote argv with spaces before passing it to $SHELL -c, so send one escaped `sh -c '...'` command.
    escaped_args = Enum.map_join(append_remote_cmd(ssh_args, script), " ", &shell_escape/1)
    cmd = "exec ssh #{escaped_args} < #{shell_escape(stdin_file)}"
    cmd_fun.("sh", ["-c", cmd], stderr_to_stdout: true)
  end

  @spec append_remote_cmd([String.t()], String.t()) :: [String.t()]
  defp append_remote_cmd(ssh_args, script) do
    remote_cmd = "sh -c " <> shell_escape(script)
    Enum.reverse([remote_cmd | Enum.reverse(ssh_args)])
  end

  @spec default_stream_ssh([String.t()], keyword()) :: integer()
  defp default_stream_ssh(args, opts) do
    cmd_fun = Keyword.get(opts, :cmd_fun, &System.cmd/3)

    {_stream, status} =
      cmd_fun.("ssh", args, into: IO.stream(:stdio, :line), stderr_to_stdout: true)

    status
  end

  @spec shell_escape(String.t()) :: String.t()
  defp shell_escape(value), do: "'" <> String.replace(value, "'", "'\"'\"'") <> "'"

  # A nodedown after a drain acknowledgement might just be this client
  # disconnecting. Never interrupt live work to complete a GUI upgrade.
  defp start_upgrade(target, os, :terminal, opts),
    do: run_ssh_script_ok(target, Script.start_after_upgrade_script(os), opts)

  defp start_upgrade(target, os, _grant, opts),
    do: run_ssh_script_ok(target, Script.start_if_stopped_script(os), opts)

  @spec drain_before_restart(Target.t(), Script.handshake(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  defp drain_before_restart(target, handshake, opts) do
    node =
      case target.server_entry do
        %{node: existing_node} -> existing_node
        nil -> handshake.node
      end

    cookie =
      case target.server_entry do
        %{cookie: existing_cookie} -> existing_cookie
        nil -> handshake.cookie
      end

    monitor_fun = Keyword.get(opts, :monitor_fun, &Node.monitor/2)
    drain_fun = Keyword.get(opts, :drain_fun, &default_drain_call/2)
    wait_timeout = Keyword.get(opts, :drain_wait_timeout_ms, @default_drain_wait_timeout_ms)
    now? = Keyword.get(opts, :now?, false)
    name = target.server_name

    if authorized_connection?(name, node, cookie, opts) do
      monitor_fun.(node, true)

      with {:ok, _reply} <- drain_fun.(node, now?: now?),
           :ok <- await_node_down(node, wait_timeout, opts) do
        {:ok, true}
      end
    else
      if terminal?(opts), do: {:ok, false}, else: {:error, :not_authorized}
    end
  end

  @spec default_drain_call(node(), keyword()) :: {:ok, term()} | {:error, term()}
  defp default_drain_call(node, drain_opts) do
    case :erpc.call(node, MingaAgent.RemoteAPI, :drain, [drain_opts], 10_000) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
      other -> {:ok, other}
    end
  rescue
    UndefinedFunctionError ->
      # An older daemon without RemoteAPI.drain/1 will be stopped by systemd/launchd restart.
      {:ok, :legacy_node}

    error in ErlangError ->
      case error.original do
        {:exception, :undef, _stack} -> {:ok, :legacy_node}
        reason -> {:error, reason}
      end
  catch
    :exit, reason -> {:error, reason}
  end

  @spec await_node_down(node(), non_neg_integer(), keyword()) :: :ok | {:error, term()}
  defp await_node_down(node, timeout_ms, opts) do
    if Keyword.get(opts, :skip_nodedown_wait, false) do
      :ok
    else
      receive do
        {:nodedown, ^node} -> :ok
        {:nodedown, ^node, _reason} -> :ok
      after
        timeout_ms -> {:error, {:drain_timeout, node}}
      end
    end
  end

  defp terminal?(opts), do: opts[:terminal] == true or Keyword.has_key?(opts, :connect_fun)

  defp check_destination(target, opts) do
    case Keyword.fetch(opts, :destination) do
      :error ->
        :ok

      {:ok, row} when is_map(row) and is_map(target.server_entry) ->
        ConnectionManager.verify(row, target.server_entry)

      _ ->
        {:error, :not_authorized}
    end
  end

  defp upgrade_grant(target, opts) do
    cond do
      terminal?(opts) -> {:ok, :terminal}
      target.server_entry == nil -> {:error, :not_authorized}
      true -> ConnectionManager.grant(target.server_entry)
    end
  end

  defp upgrade_consent(:terminal), do: :ok
  defp upgrade_consent(grant), do: ConnectionManager.upgrade_consent(grant)

  defp check_entry(%Target{server_entry: expected, server_name: name}, opts) do
    case Target.resolve(name, opts[:config_path]) do
      {:ok, %Target{server_entry: ^expected}} -> :ok
      _ -> {:error, :not_authorized}
    end
  end

  # Setup has no upgrade grant. The fallback may have spent minutes downloading
  # locally; authorize the upload separately from the first staging attempt.
  defp validate_grant(nil, _, _), do: :ok
  defp validate_grant(:terminal, target, opts), do: check_entry(target, opts)

  defp validate_grant(grant, target, opts) do
    with :ok <- check_entry(target, opts),
         {:ok, ^grant} <- ConnectionManager.grant(target.server_entry) do
      if grant.node in Node.list(:connected), do: :ok, else: {:error, :not_authorized}
    else
      _ -> {:error, :not_authorized}
    end
  end

  defp authorized_connection?(name, node, cookie, opts) do
    cond do
      Minga.SafeMode.active?() ->
        false

      terminal?(opts) ->
        Keyword.get(opts, :set_cookie_fun, &Node.set_cookie/2).(node, cookie)
        Keyword.get(opts, :connect_fun, &Node.connect/1).(node) == true

      true ->
        entry = %{name: name, node: node, cookie: cookie}
        match?({:ok, _}, ConnectionManager.grant(entry)) and node in Node.list(:connected)
    end
  end

  @spec inspect_server_entry(Config.server_entry(), keyword()) :: host_status()
  defp inspect_server_entry(%{name: name, node: node, cookie: cookie}, opts) do
    version_check_fun =
      Keyword.get(opts, :version_check_fun, &ConnectionManager.check_remote_api_version/1)

    status_fun = Keyword.get(opts, :remote_status_fun, &default_remote_status/1)
    local_version = Minga.version()

    case authorized_connection?(name, node, cookie, opts) do
      true ->
        inspect_connected_entry(name, node, local_version, version_check_fun, status_fun)

      _other ->
        %{name: name, node: node, status: :disconnected, local_version: local_version}
    end
  end

  @spec inspect_connected_entry(
          String.t(),
          node(),
          String.t(),
          (node() -> ConnectionManager.version_check_result()),
          (node() -> {:ok, map()} | {:error, term()})
        ) :: host_status()
  defp inspect_connected_entry(name, node, local_version, version_check_fun, status_fun) do
    case version_check_fun.(node) do
      :ok ->
        case status_fun.(node) do
          {:ok, remote} ->
            %{
              name: name,
              node: node,
              status: :connected,
              local_version: local_version,
              remote_version: Map.get(remote, :version, "unknown"),
              remote_api_version:
                Map.get(remote, :remote_api_version, MingaAgent.RemoteAPI.remote_api_version()),
              compatible?: true,
              active_tasks: Map.get(remote, :active_tasks, 0),
              session_count: Map.get(remote, :session_count, 0),
              draining?: Map.get(remote, :draining?, false),
              uptime_seconds: Map.get(remote, :uptime_seconds, 0)
            }

          {:error, reason} ->
            %{
              name: name,
              node: node,
              status: :disconnected,
              local_version: local_version,
              reason: reason
            }
        end

      {:upgrade_required, reason} ->
        %{
          name: name,
          node: node,
          status: :upgrade_required,
          local_version: local_version,
          compatible?: false,
          reason: reason
        }

      {:error, reason} ->
        %{
          name: name,
          node: node,
          status: :disconnected,
          local_version: local_version,
          reason: reason
        }
    end
  end

  @spec default_remote_status(node()) :: {:ok, map()} | {:error, term()}
  defp default_remote_status(node) do
    {:ok, :erpc.call(node, MingaAgent.RemoteAPI, :status, [], 5_000)}
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  @spec load_config_entries(String.t() | nil) ::
          {:ok, [Config.server_entry()]} | {:error, Config.error()}
  defp load_config_entries(nil), do: Config.load()
  defp load_config_entries(path), do: Config.load(path)

  @spec upsert_server_entry(String.t() | nil, Config.server_entry()) :: :ok | {:error, term()}
  defp upsert_server_entry(nil, entry), do: Config.upsert(entry)
  defp upsert_server_entry(path, entry), do: Config.upsert(path, entry)

  @spec connect_remote_node(node(), pos_integer(), non_neg_integer()) ::
          {:ok, node()} | {:error, term()}
  defp connect_remote_node(remote_node, attempts_left, interval_ms) do
    case Node.connect(remote_node) do
      true ->
        {:ok, remote_node}

      false when attempts_left > 1 ->
        wait_for_retry(interval_ms)
        connect_remote_node(remote_node, attempts_left - 1, interval_ms)

      false ->
        {:error, {:node_connect_failed, remote_node}}

      :ignored ->
        {:error, :distribution_not_started}
    end
  end

  @spec wait_for_retry(non_neg_integer()) :: :ok
  defp wait_for_retry(0), do: :ok

  defp wait_for_retry(interval_ms) do
    receive do
    after
      interval_ms -> :ok
    end
  end

  @spec node_connect_attempts() :: pos_integer()
  defp node_connect_attempts do
    :minga
    |> Application.get_env(:remote_node_connect_attempts, 20)
    |> positive_integer_or_default(20)
  end

  @spec node_connect_retry_interval_ms() :: non_neg_integer()
  defp node_connect_retry_interval_ms do
    :minga
    |> Application.get_env(:remote_node_connect_retry_interval_ms, 100)
    |> non_negative_integer_or_default(100)
  end

  @spec positive_integer_or_default(term(), pos_integer()) :: pos_integer()
  defp positive_integer_or_default(value, _default) when is_integer(value) and value > 0,
    do: value

  defp positive_integer_or_default(_value, default), do: default

  @spec non_negative_integer_or_default(term(), non_neg_integer()) :: non_neg_integer()
  defp non_negative_integer_or_default(value, _default) when is_integer(value) and value >= 0,
    do: value

  defp non_negative_integer_or_default(_value, default), do: default

  @spec erpc(node(), module(), atom(), [term()]) :: {:ok, term()} | {:error, term()}
  defp erpc(remote_node, module, function, args) do
    remote_node
    |> :erpc.call(module, function, args, 10_000)
    |> normalize_erpc_result()
  catch
    :exit, reason -> {:error, reason}
  end

  @spec normalize_erpc_result(term()) :: {:ok, term()} | {:error, term()}
  defp normalize_erpc_result({:ok, value}), do: {:ok, value}
  defp normalize_erpc_result({:error, reason}), do: {:error, reason}
  defp normalize_erpc_result(value), do: {:ok, value}

  @spec erpc_result(node(), module(), atom(), [term()]) :: :ok | {:error, term()}
  defp erpc_result(remote_node, module, function, args) do
    case erpc(remote_node, module, function, args) do
      {:ok, :ok} -> :ok
      {:ok, other} -> {:error, {:unexpected_result, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec ssh_args(SessionURL.t()) :: [String.t()]
  defp ssh_args(%SessionURL{port: nil} = url), do: ssh_destination_args(url)

  defp ssh_args(%SessionURL{port: port} = url) do
    ["-p", Integer.to_string(port)] ++ ssh_destination_args(url)
  end

  @spec ssh_destination_args(SessionURL.t()) :: [String.t()]
  defp ssh_destination_args(%SessionURL{user: nil, host: host}), do: ["--", host]
  defp ssh_destination_args(%SessionURL{user: user, host: host}), do: ["-l", user, "--", host]

  @spec session_row(MingaAgent.RemoteAPI.session_info()) :: session_row()
  defp session_row(%{session_id: session_id, details: {:available, meta}}) do
    %{
      session_id: session_id,
      workdir: Map.fetch!(meta, :workdir),
      status: Map.fetch!(meta, :status),
      recent: Map.fetch!(meta, :first_prompt)
    }
  end

  defp session_row(%{session_id: session_id, details: {:unavailable, reason}}) do
    %{session_id: session_id, availability: :unavailable, reason: reason}
  end

  @spec distribution_atom(String.t()) :: {:ok, node()} | {:error, :invalid_node_name}
  defp distribution_atom(node_name) when is_binary(node_name) do
    if valid_node_name?(node_name) do
      {:ok, :erlang.binary_to_atom(node_name, :utf8)}
    else
      {:error, :invalid_node_name}
    end
  end

  @spec valid_node_name?(String.t()) :: boolean()
  defp valid_node_name?(node_name) do
    byte_size(node_name) <= 255 and Regex.match?(~r/^[A-Za-z0-9_.@-]+$/, node_name)
  end
end
