defmodule Minga.Remote.CLI do
  @moduledoc "CLI handlers for remote agent session and remote daemon management subcommands."

  alias Minga.Remote.Bootstrap
  alias Minga.Remote.ControlEndpoint
  alias Minga.Remote.ReleaseResolver
  alias Minga.Remote.SessionURL

  @type attach_result :: Bootstrap.attach_result()

  @type remote_action ::
          {:setup, String.t(), keyword()}
          | {:status, String.t() | nil, keyword()}
          | {:upgrade, String.t(), keyword()}
          | {:restart, String.t(), keyword()}
          | {:stop, String.t(), keyword()}
          | {:logs, String.t(), keyword()}

  @doc "Executes a `minga remote <subcommand>` action."
  @spec remote(remote_action()) :: :ok | {:error, String.t()}
  def remote({:setup, target, opts}) do
    case bootstrap().setup(target, opts) do
      {:ok, info} ->
        IO.puts(
          "Configured #{info.server_name} (#{info.node}, version #{info.version}, remote_api_version #{info.remote_api_version})"
        )

        :ok

      {:error, reason} ->
        {:error, format_error(reason)}
    end
  end

  def remote({:status, host, opts}) do
    case bootstrap().status(host, Keyword.put(opts, :terminal, true)) do
      {:ok, rows} -> print_host_statuses(rows)
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  def remote({:upgrade, target, opts}) do
    case bootstrap().upgrade(target, Keyword.put(opts, :terminal, true)) do
      {:ok, info} ->
        drain_note = if info.drained?, do: "drained and ", else: ""

        IO.puts(
          "Upgraded #{info.server_name} (#{drain_note}started #{info.node} on version #{info.version}, remote_api_version #{info.remote_api_version})"
        )

        :ok

      {:error, reason} ->
        {:error, format_error(reason)}
    end
  end

  def remote({:restart, target, opts}) do
    case bootstrap().restart(target, opts) do
      :ok ->
        IO.puts("Restarted remote daemon on #{target}")
        :ok

      {:error, reason} ->
        {:error, format_error(reason)}
    end
  end

  def remote({:stop, target, opts}) do
    case bootstrap().stop(target, opts) do
      :ok ->
        IO.puts("Stopped remote daemon on #{target}")
        :ok

      {:error, reason} ->
        {:error, format_error(reason)}
    end
  end

  def remote({:logs, target, opts}) do
    case bootstrap().logs(target, opts) do
      :ok -> :ok
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  @doc "Bootstraps a remote session and stores it for editor startup attach."
  @spec attach(String.t()) :: {:ok, attach_result()} | {:error, String.t()}
  def attach(url) when is_binary(url) do
    with {:ok, parsed} <- parse_session_url(url),
         {:ok, result} <- bootstrap().attach(parsed) do
      Application.put_env(:minga, :pending_remote_attach, result)
      {:ok, result}
    else
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  @doc "Prints sessions for a remote host URL."
  @spec sessions(String.t()) :: :ok | {:error, String.t()}
  def sessions(url) when is_binary(url) do
    with {:ok, parsed} <- parse_host_url(url),
         {:ok, rows} <- bootstrap().sessions(parsed) do
      print_sessions(rows)
    else
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  @doc "Stops the session for a remote working-directory URL."
  @spec kill_session(String.t()) :: :ok | {:error, String.t()}
  def kill_session(url) when is_binary(url) do
    with {:ok, parsed} <- parse_session_url(url),
         :ok <- bootstrap().kill_session(parsed) do
      IO.puts("Stopped remote session for #{parsed.path}")
      :ok
    else
      {:error, reason} -> {:error, format_error(reason)}
    end
  end

  @doc "Detaches the local frontend from the current remote session."
  @spec detach((node() -> :ok | {:error, String.t()})) :: :ok | {:error, String.t()}
  def detach(start_control \\ fn _ -> :ok end) do
    case detach_running_editor(Process.whereis(MingaEditor), start_control) do
      :ok ->
        Application.delete_env(:minga, :pending_remote_attach)
        IO.puts("Detached local frontend; remote session keeps running.")
        :ok

      {:error, :not_attached} ->
        {:error, "No attached remote session"}

      {:error, :not_found} ->
        {:error,
         "no local frontend control endpoint available; remote sessions keep running on the server"}

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, _} ->
        {:error, "Failed to detach the remote session"}
    end
  catch
    :error, {:erpc, _} -> {:error, "Could not reach the local frontend"}
    :exit, _reason -> {:error, "Could not confirm detach with the local frontend"}
  end

  defp detach_running_editor(nil, start_control) do
    with {:ok, node} <- ControlEndpoint.read_node(),
         :ok <- start_control.(node),
         :ok <- connect_control_node(node) do
      :erpc.call(node, Minga.API, :detach_remote_session, [], 10_000)
    end
  end

  defp detach_running_editor(editor, _start_control), do: Minga.API.detach_remote_session(editor)

  @doc "Connects the running editor to a pending remote attach, if one exists."
  @spec connect_pending_editor_attach() :: :ok | {:error, term()} | :none
  def connect_pending_editor_attach do
    case Application.get_env(:minga, :pending_remote_attach) do
      %Bootstrap{} = result ->
        case connect_editor(result) do
          :ok ->
            Application.delete_env(:minga, :pending_remote_attach)
            :ok

          {:error, _} = error ->
            error
        end

      _other ->
        :none
    end
  end

  @spec parse_session_url(String.t()) :: {:ok, SessionURL.t()} | {:error, term()}
  def parse_session_url(url), do: SessionURL.parse(url, require_path?: true)

  @spec parse_host_url(String.t()) :: {:ok, SessionURL.t()} | {:error, term()}
  def parse_host_url(url), do: SessionURL.parse(url, require_path?: false)

  @spec bootstrap() :: module()
  defp bootstrap do
    Application.get_env(:minga, :remote_bootstrap, Bootstrap)
  end

  @spec connect_editor(Bootstrap.attach_result()) :: :ok | {:error, term()}
  defp connect_editor(result) do
    case wait_for_editor(50, 40) do
      :ok ->
        command =
          {:terminal_attach, {result.session_id, result.server_name}, result.pid, result.token}

        case GenServer.call(MingaEditor, command, 30_000) do
          :ok -> :ok
          {:error, _} -> {:error, "Could not acquire the requested remote conversation"}
        end

      :timeout ->
        {:error, "editor did not start for remote attach"}
    end
  catch
    :exit, _ -> {:error, "Could not confirm the requested remote conversation"}
  end

  @spec connect_control_node(node()) :: :ok | {:error, term()}
  defp connect_control_node(node) when is_atom(node) do
    case Node.connect(node) do
      true -> :ok
      false -> {:error, {:node_connect_failed, node}}
      :ignored -> {:error, :distribution_not_started}
    end
  end

  @spec wait_for_editor(non_neg_integer(), non_neg_integer()) :: :ok | :timeout
  defp wait_for_editor(_interval, 0), do: :timeout

  defp wait_for_editor(interval, retries) do
    case Process.whereis(MingaEditor) do
      nil ->
        receive do
        after
          interval -> wait_for_editor(interval, retries - 1)
        end

      _pid ->
        :ok
    end
  end

  @spec print_sessions([Bootstrap.session_row()]) :: :ok
  defp print_sessions([]) do
    IO.puts("No remote sessions.")
    :ok
  end

  defp print_sessions(rows) do
    Enum.each(rows, &print_session/1)
    :ok
  end

  @spec print_session(Bootstrap.session_row()) :: :ok
  defp print_session(%{availability: :unavailable} = row) do
    IO.puts("#{row.session_id}\tunavailable (#{row.reason})\t-\t")
  end

  defp print_session(row) do
    IO.puts("#{row.session_id}\t#{row.status}\t#{row.workdir || "-"}\t#{row.recent || ""}")
  end

  @spec print_host_statuses([Bootstrap.host_status()]) :: :ok
  defp print_host_statuses([]) do
    IO.puts("No remote hosts configured. Run: minga remote setup <ssh-target>")
    :ok
  end

  defp print_host_statuses(rows) do
    Enum.each(rows, &print_host_status/1)
    :ok
  end

  @spec print_host_status(Bootstrap.host_status()) :: :ok
  defp print_host_status(%{status: :connected} = row) do
    draining = if Map.get(row, :draining?, false), do: ", draining", else: ""
    uptime = format_uptime(Map.get(row, :uptime_seconds, 0))
    local_api = MingaAgent.RemoteAPI.remote_api_version()

    IO.puts(
      "#{row.name}\tconnected#{draining}\tnode=#{row.node}\tversion=#{row.remote_version} (local=#{row.local_version})\tapi=compatible(v#{row.remote_api_version}/v#{local_api})\tactive_tasks=#{row.active_tasks}\tuptime=#{uptime}"
    )
  end

  defp print_host_status(%{status: :upgrade_required} = row) do
    IO.puts(
      "#{row.name}\tupgrade_required\tnode=#{row.node}\tlocal=#{row.local_version}\tapi=incompatible (#{format_upgrade_reason(Map.get(row, :reason))})"
    )
  end

  defp print_host_status(%{status: :disconnected} = row) do
    IO.puts("#{row.name}\tdisconnected\tnode=#{row.node}\tlocal=#{row.local_version}")
  end

  @spec format_upgrade_reason(term()) :: String.t()
  defp format_upgrade_reason({:version_mismatch, remote_v, local_v}),
    do: "remote v#{remote_v}, local v#{local_v}"

  defp format_upgrade_reason(:missing_remote_api_version), do: "remote missing remote_api_version"
  defp format_upgrade_reason(other), do: inspect(other)

  @spec format_uptime(non_neg_integer()) :: String.t()
  defp format_uptime(seconds) when is_integer(seconds) and seconds >= 0 do
    days = div(seconds, 86_400)
    hours = div(rem(seconds, 86_400), 3_600)
    minutes = div(rem(seconds, 3_600), 60)
    secs = rem(seconds, 60)

    [
      if(days > 0, do: "#{days}d"),
      if(hours > 0, do: "#{hours}h"),
      if(minutes > 0, do: "#{minutes}m"),
      "#{secs}s"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @spec format_error(term()) :: String.t()
  defp format_error({kind, _} = reason) when kind in [:malformed_config, :unreadable_config],
    do: Minga.Distribution.Config.message(reason)

  defp format_error(:registry_busy),
    do: "Cannot lock servers.exs. Check directory permissions and retry."

  defp format_error(:safe_mode), do: Minga.Distribution.Config.message(:safe_mode)
  defp format_error(:invalid_url), do: "expected ssh://[user@]host[:port][/path]"
  defp format_error(:missing_path), do: "remote session URL requires a server-side path"

  defp format_error({:unsupported_platform, platform}),
    do: ReleaseResolver.format_unsupported_platform(platform)

  defp format_error(:no_private_ip_detected),
    do:
      "could not detect a private network IP (Tailscale or LAN) on the remote host; pass --ip <address>"

  defp format_error(:wildcard_ip_forbidden),
    do:
      "refusing wildcard address 0.0.0.0 or ::; Erlang distribution must bind to a private network IP"

  defp format_error({:host_not_configured, host}),
    do: "remote host #{host} is not configured in servers.exs; run: minga remote setup #{host}"

  defp format_error({:ssh_command_failed, status, output}),
    do: "SSH command failed (exit #{status}): #{output}"

  defp format_error({:ssh_bootstrap_failed, status, output}),
    do: "remote bootstrap failed (exit #{status}): #{output}"

  defp format_error({:sha256_mismatch, %{expected: expected, actual: actual}}),
    do: "SHA256 verification failed: expected #{expected}, got #{actual}"

  defp format_error({:package_managed_host, info}),
    do: Bootstrap.format_package_managed_error(info)

  defp format_error({:custom_service_host, exec}),
    do:
      "refusing tarball upgrade because minga-headless.service executes custom path #{exec}; update that installation directly and restart the service"

  defp format_error(:unmanaged_remote_host),
    do:
      "refusing tarball upgrade because no Minga-managed user service was found on this host; run `minga remote setup <host>` or upgrade the manually started daemon directly"

  defp format_error({:drain_timeout, node}),
    do: "timed out waiting for #{node} to drain active work"

  defp format_error(reason), do: inspect(reason)
end
